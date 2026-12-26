import Foundation

extension EmbyAccount {
    var profileID: String { beachDigest(serverID + "\u{0}" + userID) }
}

struct EmbyAccounts: Codable {
    private(set) var profiles: [EmbyAccount] = []
    var current: EmbyAccount? { profiles.first }

    mutating func select(_ profile: EmbyAccount) {
        remove(profile)
        profiles.insert(profile, at: 0)
    }

    mutating func remove(_ profile: EmbyAccount) {
        profiles.removeAll { $0.profileID == profile.profileID }
    }
}
