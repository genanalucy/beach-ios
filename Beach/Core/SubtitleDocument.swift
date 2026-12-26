import CoreFoundation
import Foundation

/// Text subtitles in media time. The player applies the user's delay before lookup.
struct SubtitleDocument: Sendable {
    static let maxBytes = 5 * 1024 * 1024

    enum Failure: LocalizedError {
        case tooLarge, invalid

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "字幕文件超过 5 MB"
            case .invalid: return "未找到有效字幕，请使用 SRT、VTT、ASS 或 SSA 文本文件"
            }
        }
    }

    private struct Cue: Sendable {
        let start: Double
        let end: Double
        let text: String
        var latestEnd: Double = 0
    }
    private let cues: [Cue]

    init(data: Data) throws {
        guard data.count <= Self.maxBytes else { throw Failure.tooLarge }
        guard let source = Self.decode(data), !source.utf8.contains(0) else { throw Failure.invalid }
        var cues = Self.parse(source)
        guard !cues.isEmpty else { throw Failure.invalid }
        cues.sort { $0.start < $1.start }
        // A long line can still be on screen after several later lines have ended.
        var latest = 0.0
        for i in cues.indices {
            latest = max(latest, cues[i].end)
            cues[i].latestEnd = latest
        }
        self.cues = cues
    }

    func text(at seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= seconds { low = mid + 1 } else { high = mid }
        }
        var active: [String] = []
        while low > 0, cues[low - 1].latestEnd > seconds, active.count < 8 {
            low -= 1
            if cues[low].end > seconds { active.append(cues[low].text) }
        }
        return active.isEmpty ? nil : active.reversed().joined(separator: "\n")
    }

    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            return String(data: data, encoding: .utf16)
        }
        if data.starts(with: [0xef, 0xbb, 0xbf]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }

        // Both legacy encodings can accept the same bytes. Prefer common dialogue characters.
        let common = Set("的了我你是他她在有不就都好和中这這来來为為说說到也会會人那要去吗嗎么麼文字幕，。！？")
        func score(_ text: String) -> Int { text.prefix(8192).filter { common.contains($0) }.count }
        let encodings: [CFStringEncodings] = [.GB_18030_2000, .big5]
        return encodings.compactMap { encoding -> String? in
            data.withUnsafeBytes { bytes in
                guard let raw = CFStringCreateWithBytes(nil, bytes.bindMemory(to: UInt8.self).baseAddress,
                                                        bytes.count, CFStringEncoding(encoding.rawValue), false)
                else { return nil }
                var chars = [UniChar](repeating: 0, count: CFStringGetLength(raw))
                CFStringGetCharacters(raw, CFRange(location: 0, length: chars.count), &chars)
                return String(decoding: chars, as: UTF16.self)
            }
        }.max { score($0) < score($1) }
    }

    private static func parse(_ source: String) -> [Cue] {
        var result: [Cue] = []
        var timing: (start: Double, end: Double)?
        var lines: [String] = []
        var events = false
        var format = (start: 1, end: 2, text: 9)

        func append(_ start: Double, _ end: Double, _ raw: String) {
            guard end > start, raw.utf8.count <= 8192 else { return }
            let text = plainText(raw)
            if !text.isEmpty { result.append(Cue(start: start, end: end, text: text)) }
        }
        func flush() {
            if let timing { append(timing.start, timing.end, lines.joined(separator: "\n")) }
            timing = nil
            lines.removeAll(keepingCapacity: true)
        }
        source.enumerateLines { raw, _ in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("["), timing == nil {
                events = line.lowercased() == "[events]"
            } else if events, line.lowercased().hasPrefix("format:") {
                let columns = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let start = columns.firstIndex(of: "start"), let end = columns.firstIndex(of: "end"),
                   let text = columns.firstIndex(of: "text"), start < text, end < text {
                    format = (start, end, text)
                }
            } else if timing == nil, line.prefix(9).lowercased() == "dialogue:" {
                let fields = line.dropFirst(9).split(separator: ",", maxSplits: format.text, omittingEmptySubsequences: false)
                if fields.count > format.text, let start = time(fields[format.start]), let end = time(fields[format.end]) {
                    append(start, end, String(fields[format.text]))
                }
            } else if let arrow = line.range(of: "-->") {
                flush()
                if let start = time(line[..<arrow.lowerBound]),
                   let endField = line[arrow.upperBound...].split(whereSeparator: \.isWhitespace).first,
                   let end = time(endField) {
                    timing = (start, end)
                }
            } else if timing != nil {
                lines.append(line)
            }
        }
        flush()
        return result
    }

    private static func time(_ field: Substring) -> Double? {
        let value = field.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 58 || $0 == 46 }),
              let hours = parts.count == 3 ? Int(parts[0]) : 0, hours < 1000,
              let minutes = Int(parts[parts.count - 2]), minutes < 60,
              let seconds = Double(parts[parts.count - 1]), seconds < 60 else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    private static let markup = try! NSRegularExpression(pattern: #"\{\\[^{}]*\}|</?[A-Za-z0-9][^<>]*>"#)

    private static func plainText(_ raw: String) -> String {
        if raw.range(of: #"\{[^{}]*\\p[1-9]"#, options: .regularExpression) != nil { return "" }
        return markup.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
            .replacingOccurrences(of: #"\N"#, with: "\n")
            .replacingOccurrences(of: #"\n"#, with: "\n")
            .replacingOccurrences(of: #"\h"#, with: " ")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
