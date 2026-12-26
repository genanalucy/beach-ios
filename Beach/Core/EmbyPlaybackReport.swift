import Foundation

/// The route that actually started playing, shared by start, progress and stop.
struct EmbyPlaybackReport: Codable, Equatable, Sendable {
    let sessionID: String
    let method: String

    static func local() -> Self {
        Self(sessionID: UUID().uuidString, method: "DirectPlay")
    }
}
