import AppKit
import CryptoKit
import Darwin
import Foundation

let peers = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/PiClipboard/peers")

func sendAll(_ fd: Int32, _ data: Data) -> Bool {
    return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
        guard let base = bytes.baseAddress else { return false }
        var offset = 0
        while offset < bytes.count {
            let sent = Darwin.send(fd, base.advanced(by: offset), bytes.count - offset, 0)
            if sent <= 0 { return false }
            offset += sent
        }
        return true
    }
}

struct Peer: Hashable {
    let host: String
    let fingerprint: Data
}

// The serial accept loop owns these non-renewing, in-memory grants.
var approvedAt: [Peer: Date] = [:]

struct SharedImage {
    let peer: Peer
    let digest: Data
    let png: Data
}

// Keep only recently sent images, partitioned by the current pairing and grant.
var recent: [SharedImage] = []
var lastOpened = Date.distantPast

func remember(_ image: Data, for peer: Peer) {
    let digest = Data(SHA256.hash(data: image))
    recent.removeAll { $0.peer == peer && $0.digest == digest }
    recent.append(SharedImage(peer: peer, digest: digest, png: image))
    while recent.count > 16 || recent.reduce(0, { $0 + $1.png.count }) > 64 * 1024 * 1024 {
        recent.removeFirst()
    }
}

func openPreview(_ image: Data) -> Bool {
    guard Date().timeIntervalSince(lastOpened) >= 1 else { return false }
    lastOpened = Date()
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("PiPreview-" + UUID().uuidString)
    let file = dir.appendingPathComponent("Screenshot.png")
    do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    } catch { return false }
    do {
        try image.write(to: file, options: .withoutOverwriting)
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = ["-b", "com.apple.Preview", file.path]
        try opener.run()
        opener.waitUntilExit()
        if opener.terminationStatus == 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + 3600) {
                try? FileManager.default.removeItem(at: dir)
            }
            return true
        }
    } catch {}
    try? fm.removeItem(at: dir)
    return false
}

enum Request {
    case paste(Peer)
    case preview(Data)
}

func authenticate(_ fd: Int32) -> Request? {
    let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    guard sendAll(fd, nonce) else { return nil }
    var proof = [UInt8](repeating: 0, count: 32)
    let count = proof.withUnsafeMutableBytes { buf in
        Darwin.recv(fd, buf.baseAddress!, buf.count, MSG_WAITALL)
    }
    guard count == 32, let files = try? FileManager.default.contentsOfDirectory(at: peers, includingPropertiesForKeys: nil) else { return nil }
    let challenge = Data("pi-clipboard-v1:".utf8) + nonce
    let preview = Data("pi-preview-v1:".utf8) + nonce
    let now = Date()
    recent.removeAll { image in
        guard let start = approvedAt[image.peer] else { return true }
        return !(0..<3600).contains(now.timeIntervalSince(start))
    }
    for file in files where file.pathExtension == "key" {
        guard let key = try? Data(contentsOf: file), key.count == 32 else { continue }
        let peer = Peer(host: file.deletingPathExtension().lastPathComponent, fingerprint: Data(SHA256.hash(data: key)))
        let secret = SymmetricKey(data: key)
        if HMAC<SHA256>.isValidAuthenticationCode(Data(proof), authenticating: challenge, using: secret) {
            return .paste(peer)
        }
        // A preview proof identifies a single cached image without accepting paths or bytes.
        for image in recent where image.peer == peer {
            if HMAC<SHA256>.isValidAuthenticationCode(Data(proof), authenticating: preview + image.digest, using: secret) {
                return .preview(image.png)
            }
        }
    }
    return nil
}

func approve(_ peer: Peer) -> Bool {
    if let start = approvedAt[peer], (0..<3600).contains(Date().timeIntervalSince(start)) {
        return true
    }
    approvedAt.removeValue(forKey: peer)
    let dialog = Process()
    dialog.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    dialog.arguments = ["-e", """
    on run argv
        set prompt to "允许 " & (item 1 of argv) & " 在接下来的 60 分钟内读取剪贴板图片并打开已发送图片的预览吗？期间即使不按 Ctrl + V，该服务器也能发起请求。"
        set choice to display dialog prompt with title "Pi 截图粘贴" buttons {"拒绝", "允许 60 分钟"} default button "拒绝" cancel button "拒绝" giving up after 30
        if gave up of choice then error number -128
        if button returned of choice is not "允许 60 分钟" then error number -128
    end run
    """, peer.host]
    dialog.standardOutput = FileHandle.nullDevice
    dialog.standardError = FileHandle.nullDevice
    do { try dialog.run() } catch { return false }
    dialog.waitUntilExit()
    guard dialog.terminationStatus == 0 else { return false }
    approvedAt[peer] = Date()
    return true
}

func handle(_ fd: Int32) {
    defer { Darwin.close(fd) }
    var timeout = timeval(tv_sec: 4, tv_usec: 0)
    let length = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, length)
    timeout.tv_sec = 15
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, length)
    guard let request = authenticate(fd) else { return }
    let peer: Peer
    switch request {
    case .preview(let image):
        _ = sendAll(fd, Data((openPreview(image) ? "O" : "E").utf8))
        return
    case .paste(let source):
        peer = source
    }
    let board = NSPasteboard.general
    let version = board.changeCount
    guard board.availableType(from: [.png, .tiff]) != nil else {
        _ = sendAll(fd, Data("N".utf8)); return
    }
    guard approve(peer), board.changeCount == version else {
        _ = sendAll(fd, Data("D".utf8)); return
    }
    var png = board.data(forType: .png)
    if png == nil, let tiff = board.data(forType: .tiff), let bitmap = NSBitmapImageRep(data: tiff) {
        png = bitmap.representation(using: .png, properties: [:])
    }
    guard let image = png, image.count <= 32 * 1024 * 1024, board.changeCount == version else {
        _ = sendAll(fd, Data("E".utf8)); return
    }
    if sendAll(fd, Data("P".utf8)) && sendAll(fd, image) { remember(image, for: peer) }
}

signal(SIGPIPE, SIG_IGN)
let server = Darwin.socket(AF_INET, SOCK_STREAM, 0)
guard server >= 0 else { exit(1) }
var reuse: Int32 = 1
setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
var address = sockaddr_in()
address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
address.sin_family = sa_family_t(AF_INET)
address.sin_port = UInt16(18944).bigEndian
address.sin_addr.s_addr = inet_addr("127.0.0.1")
let result = withUnsafePointer(to: &address) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
}
guard result == 0, Darwin.listen(server, 4) == 0 else { exit(1) }
while true {
    let fd = Darwin.accept(server, nil, nil)
    if fd >= 0 { autoreleasepool { handle(fd) } }
    else if errno != EINTR { exit(1) }
}
