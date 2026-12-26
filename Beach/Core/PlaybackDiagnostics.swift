import Foundation

/// VLCKit reports track codecs as host-endian VLC four-character codes.
enum PlaybackDiagnostics {
    static func codec(_ fourCC: UInt32) -> String? {
        var bytes = fourCC.littleEndian
        let name = withUnsafeBytes(of: &bytes) { String(decoding: $0, as: UTF8.self) }
            .trimmingCharacters(in: .whitespaces)
        switch name.lowercased() {
        case "avc1", "avc3", "h264": return "H.264 / AVC"
        case "hevc", "hvc1", "hev1", "h265": return "H.265 / HEVC"
        case "av01": return "AV1"
        case "vp09", "vp9": return "VP9"
        case "vp08", "vp8": return "VP8"
        case "mp4v": return "MPEG-4"
        case "mp2v": return "MPEG-2"
        default:
            guard !name.isEmpty, name.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            return name.uppercased()
        }
    }

    static func host(_ url: URL) -> String? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host(percentEncoded: true), !host.isEmpty else { return nil }
        return host
    }

    static func bitrate(_ bits: Int?) -> String? {
        guard let bits, bits > 0 else { return nil }
        if bits < 1_000_000 { return String(format: "%.0f kbps", Double(bits) / 1_000) }
        return String(format: "%.2f Mbps", Double(bits) / 1_000_000)
    }
}

struct FirstPicture {
    private var started: TimeInterval?
    private(set) var milliseconds: Int?

    mutating func start(at time: TimeInterval) {
        started = time
        milliseconds = nil
    }

    mutating func sample(displayed: Int32, at time: TimeInterval) {
        guard displayed > 0, let started, time >= started, milliseconds == nil else { return }
        milliseconds = Int(((time - started) * 1_000).rounded())
    }
}
