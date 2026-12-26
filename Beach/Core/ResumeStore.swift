import Foundation

enum ResumeStore {
    struct Entry: Codable {
        let seconds: Double
        let fraction: Double
    }

    static func entry(_ seconds: Double, _ duration: Double, _ ended: Bool) -> Entry? {
        guard !ended, seconds.isFinite, duration.isFinite, seconds > 0, duration > seconds else { return nil }
        return Entry(seconds: seconds, fraction: seconds / duration)
    }

    static func read() -> [Int: Entry] {
        guard let data = UserDefaults.standard.data(forKey: "resume") else { return [:] }
        return (try? JSONDecoder().decode([Int: Entry].self, from: data)) ?? [:]
    }

    static func write(_ progress: [Int: Entry]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(progress), forKey: "resume")
    }
}
