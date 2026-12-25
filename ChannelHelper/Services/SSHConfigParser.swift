import Darwin
import Foundation

public enum SSHConfigParser {
    public static func loadDefaultConfig() -> [SSHHostConfig] {
        let defaultPath = (NSHomeDirectory() as NSString).appendingPathComponent(".ssh/config")
        return parseFile(at: defaultPath)
    }

    public static func parseFile(at path: String) -> [SSHHostConfig] {
        var visited = Set<String>()
        var builders: [HostBuilder] = []
        var buildersByAlias: [String: Int] = [:]
        parseRecursive(
            path: expandTilde(path),
            visited: &visited,
            builders: &builders,
            buildersByAlias: &buildersByAlias
        )
        return builders.map { $0.build() }
    }

    public static func parse(content: String, sourceFile: String = "~/.ssh/config") -> [SSHHostConfig] {
        var visited = Set<String>()
        var builders: [HostBuilder] = []
        var buildersByAlias: [String: Int] = [:]
        parseLines(
            content: content,
            sourceFile: sourceFile,
            baseDir: (NSHomeDirectory() as NSString).appendingPathComponent(".ssh"),
            visited: &visited,
            builders: &builders,
            buildersByAlias: &buildersByAlias
        )
        return builders.map { $0.build() }
    }

    private struct HostBuilder {
        let alias: String
        let sourceFile: String
        var hostName: String?
        var user: String?
        var port: Int?
        var identityFile: String?
        var proxyJump: String?

        func build() -> SSHHostConfig {
            SSHHostConfig(
                alias: alias,
                hostName: hostName,
                user: user,
                port: port,
                identityFile: identityFile,
                proxyJump: proxyJump,
                sourceFile: sourceFile
            )
        }
    }

    private static func parseRecursive(
        path: String,
        visited: inout Set<String>,
        builders: inout [HostBuilder],
        buildersByAlias: inout [String: Int]
    ) {
        let standardized = (path as NSString).standardizingPath
        guard !visited.contains(standardized) else { return }
        visited.insert(standardized)

        guard let content = try? String(contentsOfFile: standardized, encoding: .utf8) else {
            return
        }
        let baseDir = (NSHomeDirectory() as NSString).appendingPathComponent(".ssh")
        parseLines(
            content: content,
            sourceFile: standardized,
            baseDir: baseDir,
            visited: &visited,
            builders: &builders,
            buildersByAlias: &buildersByAlias
        )
    }

    private static func parseLines(
        content: String,
        sourceFile: String,
        baseDir: String,
        visited: inout Set<String>,
        builders: inout [HostBuilder],
        buildersByAlias: inout [String: Int]
    ) {
        var activeIndices: [Int] = []
        var insideMatchBlock = false

        for rawLine in content.components(separatedBy: .newlines) {
            let line = stripComments(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            guard let (rawKey, rawValue) = splitDirective(line) else { continue }
            let key = rawKey.lowercased()
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { continue }

            switch key {
            case "include":
                let patterns = tokenizeArguments(value)
                for pattern in patterns {
                    for matchedPath in expandIncludePattern(pattern, baseDir: baseDir) {
                        parseRecursive(
                            path: matchedPath,
                            visited: &visited,
                            builders: &builders,
                            buildersByAlias: &buildersByAlias
                        )
                    }
                }
            case "match":
                insideMatchBlock = true
                activeIndices = []
            case "host":
                insideMatchBlock = false
                let tokens = tokenizeArguments(value)
                var indices: [Int] = []
                for token in tokens {
                    if isConcreteAlias(token) {
                        if let existing = buildersByAlias[token] {
                            indices.append(existing)
                        } else {
                            let newIndex = builders.count
                            builders.append(HostBuilder(alias: token, sourceFile: sourceFile))
                            buildersByAlias[token] = newIndex
                            indices.append(newIndex)
                        }
                    }
                }
                activeIndices = indices
            default:
                if insideMatchBlock || activeIndices.isEmpty { continue }
                let cleanValue = unquote(value)
                for idx in activeIndices {
                    switch key {
                    case "hostname":
                        if builders[idx].hostName == nil {
                            builders[idx].hostName = cleanValue
                        }
                    case "user":
                        if builders[idx].user == nil {
                            builders[idx].user = cleanValue
                        }
                    case "port":
                        if builders[idx].port == nil, let parsedPort = Int(cleanValue) {
                            builders[idx].port = parsedPort
                        }
                    case "identityfile":
                        if builders[idx].identityFile == nil {
                            builders[idx].identityFile = cleanValue
                        }
                    case "proxyjump":
                        if builders[idx].proxyJump == nil {
                            builders[idx].proxyJump = cleanValue
                        }
                    default:
                        break
                    }
                }
            }
        }
    }

    private static func isConcreteAlias(_ token: String) -> Bool {
        !token.isEmpty
            && !token.hasPrefix("!")
            && !token.contains("*")
            && !token.contains("?")
    }

    private static func stripComments(_ line: String) -> String {
        var inQuotes = false
        var result = ""
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
            }
            if ch == "#" && !inQuotes {
                break
            }
            result.append(ch)
        }
        return result
    }

    private static func splitDirective(_ line: String) -> (String, String)? {
        var index = line.startIndex
        while index < line.endIndex {
            let ch = line[index]
            if ch == "=" || ch.isWhitespace {
                let key = String(line[..<index])
                var valStart = line.index(after: index)
                while valStart < line.endIndex && (line[valStart].isWhitespace || line[valStart] == "=") {
                    valStart = line.index(after: valStart)
                }
                return (key, String(line[valStart...]))
            }
            index = line.index(after: index)
        }
        return nil
    }

    private static func tokenizeArguments(_ value: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in value {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func unquote(_ value: String) -> String {
        if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    private static func expandTilde(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    private static func expandIncludePattern(_ pattern: String, baseDir: String) -> [String] {
        let expanded: String
        if pattern.hasPrefix("~") {
            expanded = expandTilde(pattern)
        } else if pattern.hasPrefix("/") {
            expanded = pattern
        } else {
            expanded = (baseDir as NSString).appendingPathComponent(pattern)
        }

        var gt = glob_t()
        defer { globfree(&gt) }
        let flags = GLOB_TILDE | GLOB_BRACE
        guard glob(expanded, flags, nil, &gt) == 0 else {
            return []
        }

        var paths: [String] = []
        let count = Int(gt.gl_matchc)
        if let pathv = gt.gl_pathv {
            for i in 0..<count {
                if let cStr = pathv[i] {
                    paths.append(String(cString: cStr))
                }
            }
        }
        return paths.sorted()
    }
}
