import CoreServices
import Darwin
import Foundation

public final class LocalDirectoryWatcher: @unchecked Sendable {
    private let path: String
    private let standardizedRootPath: String
    private let excludePatterns: [String]
    private let debounceInterval: TimeInterval
    private let onChange: @Sendable () -> Void

    private let queue = DispatchQueue(label: "com.channelhelper.fsevents-watcher")
    private let lock = NSLock()
    private var streamRef: FSEventStreamRef?
    private var pendingWorkItem: DispatchWorkItem?
    private var suppressionDepth: Int = 0
    private var suppressedUntil: Date = .distantPast
    private var isStopped = false

    public init(
        path: String,
        excludePatterns: [String] = SyncTaskConfig.defaultExcludePatterns,
        debounceInterval: TimeInterval = 1.2,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.path = path
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        self.standardizedRootPath = standardized.hasSuffix("/") && standardized != "/"
            ? String(standardized.dropLast())
            : standardized
        self.excludePatterns = excludePatterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.debounceInterval = debounceInterval
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    /// Returns true if `fullPath` under `rootPath` should be ignored according to rsync-style exclude patterns.
    public static func isPathExcluded(
        _ fullPath: String,
        rootPath: String,
        excludePatterns: [String]
    ) -> Bool {
        guard !excludePatterns.isEmpty else { return false }

        let normalizedRoot = rootPath.hasSuffix("/") && rootPath != "/"
            ? String(rootPath.dropLast())
            : rootPath
        let normalizedFull = URL(fileURLWithPath: fullPath).standardizedFileURL.path

        let relativePath: String
        if normalizedFull == normalizedRoot {
            return false
        } else if normalizedFull.hasPrefix(normalizedRoot + "/") {
            relativePath = String(normalizedFull.dropFirst(normalizedRoot.count + 1))
        } else {
            relativePath = URL(fileURLWithPath: normalizedFull).lastPathComponent
        }

        let components = relativePath.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return false }

        for rawPattern in excludePatterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let anchored = trimmed.hasPrefix("/")
            var pattern = anchored ? String(trimmed.dropFirst()) : trimmed
            if pattern.hasSuffix("/") {
                pattern = String(pattern.dropLast())
            }
            guard !pattern.isEmpty else { continue }

            if anchored || pattern.contains("/") {
                if matchesPattern(pattern, target: relativePath) {
                    return true
                }
                // Also match if `pattern` matches a prefix directory of `relativePath` (e.g. `build` matching `build/a.o`).
                var prefix = ""
                for component in components {
                    prefix = prefix.isEmpty ? component : "\(prefix)/\(component)"
                    if matchesPattern(pattern, target: prefix) {
                        return true
                    }
                }
            } else {
                // Unanchored single-segment pattern (e.g. `.git`, `node_modules`, `*.log`, `.DS_Store`):
                // matches any path component along the relative path.
                if components.contains(where: { matchesPattern(pattern, target: $0) }) {
                    return true
                }
            }
        }

        return false
    }

    private static func matchesPattern(_ pattern: String, target: String) -> Bool {
        pattern.withCString { pStr in
            target.withCString { tStr in
                fnmatch(pStr, tStr, 0) == 0
            }
        }
    }

    @discardableResult
    public func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard streamRef == nil, !isStopped else { return streamRef != nil }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<LocalDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            watcher.handleRawEvents(count: numEvents, paths: paths)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.3,
            flags
        ) else {
            return false
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }

        streamRef = stream
        return true
    }

    public func stop() {
        lock.lock()
        isStopped = true
        let stream = streamRef
        streamRef = nil
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        lock.unlock()

        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// Suppresses change notifications while an incoming sync writes into this directory.
    public func beginSuppression() {
        lock.lock()
        suppressionDepth += 1
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        lock.unlock()
    }

    public func endSuppression(cooldown: TimeInterval = 1.5) {
        lock.lock()
        suppressionDepth = max(0, suppressionDepth - 1)
        let cooldownDate = Date().addingTimeInterval(cooldown)
        if cooldownDate > suppressedUntil {
            suppressedUntil = cooldownDate
        }
        lock.unlock()
    }

    private func handleRawEvents(count: Int, paths: [String]) {
        guard count > 0 else { return }

        let hasRelevantPath = paths.isEmpty || paths.contains { rawPath in
            !Self.isPathExcluded(
                rawPath,
                rootPath: standardizedRootPath,
                excludePatterns: excludePatterns
            )
        }
        guard hasRelevantPath else { return }

        lock.lock()
        if isStopped || suppressionDepth > 0 || Date() < suppressedUntil {
            lock.unlock()
            return
        }

        pendingWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldFire = !self.isStopped && self.suppressionDepth == 0 && Date() >= self.suppressedUntil
            self.pendingWorkItem = nil
            self.lock.unlock()
            if shouldFire {
                self.onChange()
            }
        }
        pendingWorkItem = workItem
        lock.unlock()

        queue.asyncAfter(deadline: .now() + debounceInterval, execute: workItem)
    }
}
