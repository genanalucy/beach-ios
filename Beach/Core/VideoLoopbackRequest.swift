import Foundation

/// The loopback accepts only bodyless requests for one opaque media path.
struct VideoLoopbackRequest {
    enum Failure: String, Error {
        case malformed = "400 Bad Request"
        case notFound = "404 Not Found"
        case invalidRange = "416 Range Not Satisfiable"
    }

    struct Buffer {
        private var bytes = Data()
        private var eof = false
        var finished: Bool { eof && bytes.isEmpty }

        mutating func append(_ data: Data, complete: Bool) {
            bytes.append(data)
            eof = complete
        }

        mutating func next(path: String, total: Int64) throws -> VideoLoopbackRequest? {
            guard let boundary = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if bytes.count >= 16384 || (eof && !bytes.isEmpty) { throw Failure.malformed }
                return nil
            }
            guard boundary.upperBound - bytes.startIndex <= 16384,
                  let header = String(data: bytes[..<boundary.lowerBound], encoding: .utf8)
            else { throw Failure.malformed }
            bytes.removeSubrange(..<boundary.upperBound)
            return try VideoLoopbackRequest(header, path: path, total: total)
        }
    }

    let head: Bool
    let partial: Bool
    let span: Range<Int64>
    let keepAlive: Bool

    private init(_ header: String, path: String, total: Int64) throws {
        let lines = header.components(separatedBy: "\r\n")
        let fields = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[2] == "HTTP/1.1" || fields[2] == "HTTP/1.0",
              fields[0] == "GET" || fields[0] == "HEAD" else { throw Failure.malformed }
        var range: String?
        var duplicateRange = false
        var connection = Set<String>()
        var hasLength = false
        var hasHost = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].utf8.allSatisfy(Self.isTokenByte),
                  line.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { throw Failure.malformed }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            switch line[..<colon].lowercased() {
            case "host":
                guard !hasHost, Self.validHost(value) else { throw Failure.malformed }
                hasHost = true
            case "range":
                if range != nil { duplicateRange = true }
                range = value
            case "connection":
                for token in value.lowercased().split(separator: ",") {
                    connection.insert(token.trimmingCharacters(in: .whitespaces))
                }
            case "content-length":
                guard !hasLength, value == "0" else { throw Failure.malformed }
                hasLength = true
            case "transfer-encoding": throw Failure.malformed
            default: break
            }
        }
        guard fields[2] == "HTTP/1.0" || hasHost else { throw Failure.malformed }
        guard fields[1] == path else { throw Failure.notFound }
        guard !duplicateRange, let span = Self.byteRange(range, total: total) else { throw Failure.invalidRange }
        self.span = span
        partial = range != nil
        head = fields[0] == "HEAD"
        keepAlive = !connection.contains("close") && (fields[2] == "HTTP/1.1" || connection.contains("keep-alive"))
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122: return true
        default: return "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }

    private static func validHost(_ value: String) -> Bool {
        let suffix: Substring
        if value.hasPrefix("["), let end = value.firstIndex(of: "]") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(value[..<end].dropFirst()), &address) == 1 else { return false }
            suffix = value[value.index(after: end)...]
        } else {
            let host = value.prefix { $0 != ":" }
            guard !host.isEmpty, host.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || "-._~".utf8.contains($0)
            }) else { return false }
            suffix = value[host.endIndex...]
        }
        guard !suffix.isEmpty else { return true }
        let port = suffix.dropFirst()
        return suffix.first == ":" && port.utf8.allSatisfy { (48...57).contains($0) } && UInt16(port) != nil
    }

    static func byteRange(_ value: String?, total: Int64) -> Range<Int64>? {
        guard total > 0 else { return nil }
        guard let value else { return 0..<total }
        guard value.lowercased().hasPrefix("bytes=") else { return nil }
        let ends = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, ends.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if ends[0].isEmpty {
            guard let suffix = Int64(ends[1]), suffix > 0 else { return nil }
            return max(0, total - suffix)..<total
        }
        guard let start = Int64(ends[0]), start >= 0, start < total else { return nil }
        if ends[1].isEmpty { return start..<total }
        guard let last = Int64(ends[1]), last >= start else { return nil }
        return start..<(min(last, total - 1) + 1)
    }
}
