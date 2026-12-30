import Foundation

final class DiagnosticLog {
    enum Level: String { case info, warn, error }
    enum Module: String { case emby, sync, player, feedback, app }
    struct Entry { let line: String; let level: Level }
    static let shared = DiagnosticLog()
    private let lock = NSLock()
    private let file: URL
    private let limit = 512 * 1024

    init(directory: URL? = nil) {
        let base = directory ?? (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? FileManager.default.temporaryDirectory
        file = base.appendingPathComponent("Feedback", isDirectory: true).appendingPathComponent("diagnostics.log")
    }

    func record(_ level: Level = .info, module: Module, message: String) {
        let date = ISO8601DateFormatter().string(from: Date())
        let line = "\(date) [\(level.rawValue)] [\(module.rawValue)] \(Self.sanitize(message))\n"
        lock.lock(); defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = (try? Data(contentsOf: file)) ?? Data()
            data.append(Data(line.utf8))
            if data.count > limit { data = data.suffix(limit / 2) }
            try data.write(to: file, options: .atomic)
        } catch { }
    }

    func entries(onlyErrors: Bool = false) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        let text = String(data: (try? Data(contentsOf: file)) ?? Data(), encoding: .utf8) ?? ""
        return text.split(separator: "\n").compactMap { raw in
            let level: Level = raw.contains("[error]") ? .error : raw.contains("[warn]") ? .warn : .info
            return onlyErrors && level != .error ? nil : Entry(line: String(raw), level: level)
        }
    }
    func exportText() -> String { entries().map(\.line).joined(separator: "\n") + (entries().isEmpty ? "" : "\n") }
    func exportData() -> Data { Data(exportText().utf8) }
    func clear() { lock.lock(); defer { lock.unlock() }; try? FileManager.default.removeItem(at: file) }

    static func sanitize(_ text: String) -> String {
        var value = text
        if let regex = try? NSRegularExpression(pattern: #"(?i)https?://[^\s]+"#) {
            let ns = value as NSString
            let matches = regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let raw = ns.substring(with: match.range)
                let replacement: String
                if var parts = URLComponents(string: raw), let scheme = parts.scheme, let host = parts.host, !host.isEmpty {
                    parts.user = nil
                    parts.password = nil
                    parts.query = nil
                    parts.fragment = nil
                    replacement = parts.url?.absoluteString ?? "\(scheme)://\(host)"
                } else {
                    replacement = "[URL]"
                }
                if let range = Range(match.range, in: value) {
                    value.replaceSubrange(range, with: replacement)
                }
            }
        }
        let patterns = [
            #"(?i)Bearer\s+[A-Za-z0-9._~+/=-]+"#,
            #"(?i)(X-Emby-Token|api_key|token|password|secret)\s*[:=]\s*[^\s,;&]+"#,
            #"\b[0-9a-fA-F]{64}\b"#
        ]
        for pattern in patterns { value = value.replacingOccurrences(of: pattern, with: "[REDACTED]", options: .regularExpression) }
        return value
    }
}
