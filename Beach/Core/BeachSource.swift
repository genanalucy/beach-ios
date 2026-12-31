import Foundation

extension Film {
    var playbackSources: [BeachSource] { embySources ?? [] }

    // Apply after displayingEmby. Each PlaybackInfo covers only its own item,
    // and a checked item must still belong to this group after a regroup.
    func applyingItemSources(_ checked: [String: [BeachSource]]) -> Film {
        guard !checked.isEmpty, playbackSources.contains(where: { checked[$0.itemID] != nil }) else { return self }
        var replaced = Set<String>()
        var sources: [BeachSource] = []
        var card = self
        for source in playbackSources {
            guard let versions = checked[source.itemID] else {
                sources.append(source)
                continue
            }
            guard replaced.insert(source.itemID).inserted else { continue }
            sources.append(contentsOf: versions)
            for version in versions where sourceStates?[version.id] == nil {
                guard var state = sourceStates?[source.id] else { continue }
                if let duration = version.duration, duration > 0 {
                    state.duration = duration
                    state.leaveRatio = state.position / duration
                }
                card.sourceStates?[version.id] = state
            }
        }
        let ids = Set(sources.map(\.id))
        card.embySources = sources
        card.sourceStates = card.sourceStates?.filter { ids.contains($0.key) }
        if let sourceKey, !ids.contains(sourceKey) {
            card.sourceKey = nil
            card.explicitSource = nil
            if let next = card.selectedSource {
                card.sourceKey = next.id
                if let state = card.sourceStates?[next.id] { card.state = state }
            }
        }
        return card
    }

    var selectedSource: BeachSource? {
        if let key = sourceKey, let match = playbackSources.first(where: { $0.id == key }) { return match }
        return BeachSource.preferred(in: playbackSources, last: nil)
    }

    func selecting(_ source: BeachSource?) -> Film {
        guard let source else { return self }
        var copy = self
        copy.sourceKey = source.id
        copy.explicitSource = true
        if let state = sourceStates?[source.id] { copy.state = state }
        return copy
    }

    // A group card carries the account default. Never use selectedSource's
    // preferred-version fallback when restoring a specific version.
    func preservingExplicitSource(from selection: Film) -> Film? {
        guard selection.explicitSource == true else { return self }
        guard let key = selection.sourceKey,
              let source = playbackSources.first(where: { $0.id == key }) else { return nil }
        return selecting(source)
    }

    func displayingEmby(_ updated: Film?) -> Film {
        var value = updated ?? self
        // PlaybackInfo can expose versions absent from the index. Keep them
        // only for an indexed item and use that item's current Emby user data.
        if updated != nil {
            for source in playbackSources where !value.playbackSources.contains(where: { $0.id == source.id }) {
                guard let sibling = value.playbackSources.first(where: { $0.itemID == source.itemID }),
                      var state = value.sourceStates?[sibling.id] else { continue }
                if let duration = source.duration, duration > 0 {
                    state.duration = duration
                    state.leaveRatio = state.position / duration
                }
                value.embySources?.append(source)
                value.sourceStates?[source.id] = state
            }
        }
        if explicitSource == true, let key = sourceKey {
            value.sourceKey = key
            value.explicitSource = true
            if let state = value.sourceStates?[key] { value.state = state }
        }
        return value
    }
}

struct BeachSource: Codable, Equatable, Identifiable {
    let id: String
    let library: String
    let itemID: String
    let mediaID: String
    let name: String
    let width: Int?
    let height: Int?
    let duration: Double?
    let ltx: Bool
    let strm: Bool
    var bitrate: Int? = nil
    var libraryID: String? = nil

    enum Policy: String, CaseIterable {
        case library, ltx, quality, ask
        var label: String {
            switch self {
            case .library: return "按媒体库顺序"
            case .ltx: return "LTX 优先"
            case .quality: return "清晰度优先"
            case .ask: return "每次询问"
            }
        }
    }

    static let policyKey = "beach.emby.defaultSource"
    static let rememberKey = "beach.emby.rememberSource"
    static var policy: Policy { Policy(rawValue: UserDefaults.standard.string(forKey: policyKey) ?? "") ?? .library }
    static var shouldAsk: Bool { policy == .ask }
    static var remember: Bool { UserDefaults.standard.object(forKey: rememberKey) as? Bool ?? true }

    static func preferred(in sources: [Self], last: String?,
                          policy: Policy = Self.policy, remember: Bool = Self.remember) -> Self? {
        if remember, policy != .ask, let last, let match = sources.first(where: { $0.id == last }) {
            return match
        }
        switch policy {
        case .library, .ask:
            return sources.first
        case .ltx:
            return sources.first(where: \.ltx) ?? sources.first
        case .quality:
            guard sources.allSatisfy({ ($0.width ?? 0) > 0 && ($0.height ?? 0) > 0 }) else { return sources.first }
            return sources.max { $0.pixels < $1.pixels }
        }
    }

    private var pixels: Double { Double(width ?? 0) * Double(height ?? 0) }

    var summary: String {
        var parts = [String]()
        if ltx { parts.append("LTX") }
        if let width, let height, width > 0, height > 0 { parts.append("\(width) × \(height)") }
        if let duration, duration.isFinite, duration > 0 { parts.append(PlaybackGeometry.timestamp(duration)) }
        if strm { parts.append("STRM") }
        return parts.joined(separator: " · ")
    }

    var displayName: String { name.isEmpty || name == library ? library : "\(library) · \(name)" }
}

enum SourceSeekDecision: Equatable {
    case verify
    case askToRestart

    static func at(_ seconds: Double, duration: Double?, seekable: Bool?) -> Self {
        guard seconds > 0 else { return .verify }
        if let duration, duration > 0, seconds >= duration { return .askToRestart }
        return seekable == false ? .askToRestart : .verify
    }
}
