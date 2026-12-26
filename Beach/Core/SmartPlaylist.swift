import Foundation

struct AddedWindow {
    private let range: DateInterval

    init?(days: Int, now: Date, calendar: Calendar = .current) {
        guard (1...365).contains(days),
              let start = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: now)) else {
            return nil
        }
        range = DateInterval(start: start, end: now)
    }

    func contains(_ created: String?) -> Bool {
        guard let created,
              let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: created.contains(".")).parse(created) else {
            return false
        }
        return range.contains(date)
    }
}

struct SmartPlaylist: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var query: String
    var filters: DiscoverFilters

    init(id: UUID = UUID(), name: String = "", query: String = "",
         filters: DiscoverFilters = DiscoverFilters(), facet: BeachFollow? = nil) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.filters = filters
        // A facet page supplies a locked condition outside its filter form.
        if let facet {
            switch facet.kind {
            case "actor": self.filters.actor = facet.name
            case "studio": self.filters.studio = facet.name
            case "series": self.filters.series = facet.name
            case "tag": self.filters.tag = facet.name
            default: break
            }
        }
    }
}

extension EmbyStore {
    var smartPlaylists: [SmartPlaylist] { local.personal.smartLists ?? [] }

    func saveSmartPlaylist(_ item: SmartPlaylist, delete: Bool = false) throws {
        var lists = smartPlaylists
        lists.removeAll { $0.id == item.id }
        if !delete {
            guard !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BeachError("请填写智能片单名称。")
            }
            lists.insert(item, at: 0)
        }
        var next = local
        next.personal.smartLists = lists.isEmpty ? nil : lists
        try save(next, "account.json")
        local = next
    }
}
