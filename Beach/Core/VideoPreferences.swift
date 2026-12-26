import Foundation

struct VideoPreferences {
    enum DetailMode: String { case always, wifi, never }

    static let enabledKey = "beach.video.enabled"
    static let wifiKey = "beach.video.wifiMiB"
    static let cellularKey = "beach.video.cellularMiB"
    static let detailModeKey = "beach.video.detailMode"
    static let prepareKey = "beach.play.prepare"
    static let embyRelayKey = "beach.play.embyRelay"
    static let playbackModeKey = "beach.play.embyMode"

    static func playbackMode(_ defaults: UserDefaults = .standard) -> EmbyPlaybackMode {
        if let raw = defaults.string(forKey: playbackModeKey), let mode = EmbyPlaybackMode(rawValue: raw) {
            return mode
        }
        guard defaults.object(forKey: embyRelayKey) != nil else { return .automatic }
        return defaults.bool(forKey: embyRelayKey) ? .relay : .direct
    }

    static func startViaEmby(connected: Bool, defaults: UserDefaults = .standard) -> Bool {
        connected && playbackMode(defaults) == .relay
    }

    static let legacyLibrary = "beach-local"
    static let wifiDefault = 2048
    static let cellularDefault = 1024
    static let limits = [64, 128, 256, 512, 1024, 2048, 4096]

    static func librariesKey(namespace: String) -> String {
        "beach.video.libraries." + namespace
    }

    // No override follows the selected libraries automatically. An explicit
    // empty list opts out of preloading in this account only.
    static func libraryIDs(_ data: Data) -> Set<String>? {
        guard !data.isEmpty else { return nil }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    let enabled: Bool
    let wifiBytes: Int64
    let cellularBytes: Int64
    private let mode: DetailMode
    private let selected: Set<String>?

    init(namespace: String, defaults: UserDefaults = .standard) {
        let wifi = defaults.integer(forKey: Self.wifiKey)
        let cellular = defaults.object(forKey: Self.cellularKey) as? Int ?? Self.cellularDefault
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        wifiBytes = Int64(Self.limits.contains(wifi) ? wifi : Self.wifiDefault) * 1024 * 1024
        cellularBytes = Int64(Self.limits.contains(cellular) ? cellular : 0) * 1024 * 1024
        let prepare = defaults.object(forKey: Self.prepareKey) as? Bool ?? true
        let stored = defaults.string(forKey: Self.detailModeKey).flatMap(DetailMode.init(rawValue:))
        mode = prepare ? (stored ?? .always) : .never
        selected = Self.libraryIDs(defaults.data(forKey: Self.librariesKey(namespace: namespace)) ?? Data())
    }

    func allowsLink(libraryID: String?, cellular: Bool) -> Bool {
        guard mode != .never, !cellular || mode == .always else { return false }
        return selected?.contains(libraryID ?? Self.legacyLibrary) ?? true
    }

    func allowsDetail(libraryID: String?, cellular: Bool) -> Bool {
        enabled && (!cellular || cellularBytes > 0) && allowsLink(libraryID: libraryID, cellular: cellular)
    }
}
