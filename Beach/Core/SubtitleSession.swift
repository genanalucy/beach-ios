import Foundation
import Observation

/// Lives for one playback. A manual choice always takes precedence over a late match.
@MainActor @Observable
final class SubtitleSession {
    static let enabledKey = "beach.subtitle.autoMatch"

    enum Choice: Equatable {
        case off, embedded(Int32), online(String), imported
    }

    enum Request: Equatable {
        case online(XunleiSubtitle)
        case file(URL)
    }

    let onlineEnabled: Bool
    private(set) var matching: Bool
    private(set) var matches: [XunleiSubtitle] = []
    private(set) var matchFailed = false
    private(set) var pending: Request?
    private(set) var choice: Choice?
    private(set) var filename: String?
    private var imported: SubtitleDocument?
    private var document: SubtitleDocument?
    private var automatic = true
    var error: String?
    var delayTenths = 0

    init(onlineEnabled: Bool = true) {
        self.onlineEnabled = onlineEnabled
        matching = onlineEnabled
    }

    /// nil preserves VLC's default. External text and explicit "off" both suppress its overlay.
    var vlcIndex: Int32? {
        switch choice {
        case nil: return nil
        case .embedded(let id): return id
        default: return -1
        }
    }

    func text(at position: Double) -> String? {
        document?.text(at: position - Double(delayTenths) / 10)
    }

    func match(_ search: () async throws -> [XunleiSubtitle]) async {
        guard matching else { return }
        do {
            let items = try await search()
            guard !Task.isCancelled else { return }
            matches = items
            if automatic, let first = items.first { pending = .online(first) }
        } catch {
            guard !Task.isCancelled else { return }
            matchFailed = true
        }
        matching = false
    }

    func select(_ next: Choice) {
        automatic = false
        pending = nil
        error = nil
        switch next {
        case .online(let id):
            if next != choice, let item = matches.first(where: { $0.id == id }) {
                pending = .online(item)
            }
            return
        case .imported:
            guard let imported else { return }
            document = imported
        case .off, .embedded:
            document = nil
        }
        choice = next
    }

    func importFile(_ url: URL) {
        automatic = false
        error = nil
        pending = .file(url)
    }

    /// Called from a .task(id: pending), so a new choice also cancels the previous I/O.
    func loadPending(download: (XunleiSubtitle) async throws -> Data = XunleiSubtitles.download) async {
        guard let request = pending else { return }
        do {
            let parsed: SubtitleDocument
            switch request {
            case .online(let item):
                parsed = try await Self.parse(download(item))
            case .file(let url):
                parsed = try await Self.readFile(url)
            }
            guard !Task.isCancelled, pending == request else { return }
            switch request {
            case .online(let item):
                choice = .online(item.id)
            case .file(let url):
                filename = url.lastPathComponent
                imported = parsed
                choice = .imported
            }
            document = parsed
        } catch {
            guard !Task.isCancelled, pending == request else { return }
            switch request {
            case .online(let item):
                if automatic, let index = matches.firstIndex(of: item), index + 1 < matches.count {
                    pending = .online(matches[index + 1])
                    return
                }
                self.error = "迅雷字幕加载失败"
            case .file:
                self.error = (error as? SubtitleDocument.Failure)?.errorDescription ?? "无法读取字幕文件"
            }
        }
        pending = nil
    }

    func changedSource() {
        // Embedded IDs belong to the old player. External documents belong to the film.
        if case .embedded = choice { choice = nil }
    }

    private nonisolated static func parse(_ data: Data) async throws -> SubtitleDocument {
        try Task.checkCancellation()
        return try SubtitleDocument(data: data)
    }

    private nonisolated static func readFile(_ url: URL) async throws -> SubtitleDocument {
        guard url.isFileURL else { throw SubtitleDocument.Failure.invalid }
        #if canImport(Darwin)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: SubtitleDocument.maxBytes + 1) ?? Data()
        return try await parse(data)
    }
}
