import Foundation

struct HomeLayout: Codable, Equatable {
    enum Slot: String, Codable, CaseIterable {
        case hero, continuing, recent, walls, recommended

        var title: String {
            switch self {
            case .hero: "滚动海报"
            case .continuing: "横向影片"
            case .recent: "海报预览"
            case .walls: "演员与片商"
            case .recommended: "影片网格"
            }
        }

        var defaultSource: Source? {
            switch self {
            case .hero: .recent
            case .continuing: .continuing
            case .recent: .recent
            case .recommended: .recommended
            default: nil
            }
        }
    }

    enum Source: String, CaseIterable, Codable {
        case continuing, recent, recommended, favorite, later

        var title: String {
            switch self {
            case .continuing: "继续观看"
            case .recent: "最近入库"
            case .recommended: "为你推荐"
            case .favorite: "我的收藏"
            case .later: "稍后看"
            }
        }

        var scope: String {
            switch self {
            case .favorite, .later: rawValue
            default: "all"
            }
        }
    }

    enum Sort: String, Codable, CaseIterable {
        case original, titleAscending, titleDescending, newest, oldest

        var title: String {
            switch self {
            case .original: "默认顺序"
            case .titleAscending: "片名升序"
            case .titleDescending: "片名降序"
            case .newest: "发行日期从新到旧"
            case .oldest: "发行日期从旧到新"
            }
        }

        func order(_ films: [Film]) -> [Film] {
            guard self != .original else { return films }
            return films.sorted { left, right in
                if self == .titleAscending || self == .titleDescending {
                    let order = left.title.localizedStandardCompare(right.title)
                    return self == .titleAscending ? order == .orderedAscending : order == .orderedDescending
                }
                guard let a = left.releaseDate, !a.isEmpty else { return false }
                guard let b = right.releaseDate, !b.isEmpty else { return true }
                return self == .newest ? a > b : a < b
            }
        }

        // Select by seed first. Sorting across page boundaries would change the shelf.
        func recommendationPages(_ films: [Film]) -> [Film] {
            guard self != .original else { return films }
            return stride(from: 0, to: films.count, by: 20).flatMap { start in
                order(Array(films.dropFirst(start).prefix(20)))
            }
        }
    }

    struct Row: Codable, Identifiable, Hashable {
        let id: Slot
        var visible = true
        var source: Source
        var sort = Sort.original
        var libraryID = ""

        init(_ slot: Slot) {
            id = slot
            source = slot.defaultSource ?? .recent
        }

        var usesLibrary: Bool { !libraryID.isEmpty }
        var needsQuery: Bool {
            usesLibrary || source == .favorite || source == .later || (source == .recent && sort != .original)
        }

        func usesIndex(emby: Bool) -> Bool {
            usesLibrary || (emby && sort != .original)
        }

        var browseFilters: DiscoverFilters {
            DiscoverFilters(scope: source.scope, sort: arguments["sort"] ?? "recent",
                            ascending: sort == .titleAscending || sort == .oldest)
        }

        var arguments: [String: String] {
            let field: String
            switch sort {
            case .original: field = "recent"
            case .titleAscending, .titleDescending: field = "title"
            case .newest, .oldest: field = "release"
            }
            let ascending = sort == .titleAscending || sort == .oldest
            return ["scope": source.scope, "library": libraryID, "sort": field,
                    "ascending": ascending ? "1" : "0", "offset": "0", "limit": "60"]
        }

        func preview(_ films: [Film]) -> [Film] {
            switch id {
            case .hero: CatalogPresentation.hero(films)
            case .recent: CatalogPresentation.recent(films)
            default: Array(films.prefix(20))
            }
        }
    }

    var rows = Slot.allCases.map(Row.init)
    var visible: [Row] { rows.filter(\.visible) }

    init() {}

    private struct DecodedRow: Decodable {
        let id: String
        let visible: Bool
        let source: Source?
        let sort: Sort
        let libraryID: String

        enum CodingKeys: String, CodingKey {
            case id, visible, source, sort, libraryID
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            if id == "search" || id == "shortcuts" {
                visible = true
                source = nil
                sort = .original
                libraryID = ""
                return
            }
            visible = try container.decodeIfPresent(Bool.self, forKey: .visible) ?? true
            source = try container.decodeIfPresent(Source.self, forKey: .source)
            sort = try container.decodeIfPresent(Sort.self, forKey: .sort) ?? .original
            libraryID = try container.decodeIfPresent(String.self, forKey: .libraryID) ?? ""
        }

        func row() throws -> Row? {
            if id == "search" || id == "shortcuts" { return nil }
            guard let slot = Slot(rawValue: id) else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unknown home slot: \(id)"))
            }
            var result = Row(slot)
            result.visible = visible
            result.source = source ?? result.source
            result.sort = sort
            result.libraryID = libraryID
            return result
        }
    }

    private enum CodingKeys: String, CodingKey { case rows }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = try container.decode([DecodedRow].self, forKey: .rows)
        rows = try decoded.compactMap { try $0.row() }
    }

    mutating func move(_ id: Slot, by amount: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }),
              rows.indices.contains(index + amount) else { return }
        rows.swapAt(index, index + amount)
    }

    static func key(_ namespace: String) -> String { "beach.home.layout.v1.\(namespace)" }

    static func load(namespace: String, defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key(namespace)), data.count <= 64 * 1024,
              var layout = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        var seen = Set<Slot>()
        layout.rows = layout.rows.filter { seen.insert($0.id).inserted }
        if seen.count == Slot.allCases.count - 1 && !seen.contains(.hero) {
            layout.rows.insert(Row(.hero), at: 0)
            seen.insert(.hero)
        }
        for slot in Slot.allCases where !seen.contains(slot) { layout.rows.append(Row(slot)) }
        return layout
    }

    func save(namespace: String, defaults: UserDefaults = .standard) {
        guard !namespace.isEmpty, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key(namespace))
    }

    static func remove(namespace: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(namespace))
    }
}

extension Array where Element == Film {
    // Only IDs are stable. Recover the newest card and reason from the eligible
    // ranking, then append unseen candidates in their original seeded order.
    func preservingRecommendations(_ ids: [Int]) -> [Film] {
        guard !ids.isEmpty else { return self }
        let wanted = Set(ids)
        var current = [Int: Film]()
        for film in self where wanted.contains(film.id) { current[film.id] = film }
        return ids.compactMap { current.removeValue(forKey: $0) } + filter { !wanted.contains($0.id) }
    }
}

extension EmbyStore {
    // Filter the full local index before imposing the shelf limit. A merged
    // card may belong to more than one selected library.
    func randomHeroFilms(_ row: HomeLayout.Row, seed: Int) throws -> [Film] {
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        if row.usesLibrary && !selectedLibraries().contains(where: { $0.id == row.libraryID }) {
            throw BeachError("媒体库已不可用，请在编辑首页中重新选择。")
        }
        let matching = filter(["scope": "all", "library": row.libraryID,
                               "sort": "recent", "ascending": "0", "offset": "0",
                               "limit": "\(max(cards.count, 1))"])
        return CatalogPresentation.randomHero(matching, seed: seed)
    }

    func homeFilms(_ row: HomeLayout.Row, seed: Int, exclude: Set<Int> = [], preview: Bool = false,
                   randomHero requestedRandomHero: Bool = false) throws -> [Film] {
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        if row.usesLibrary && !selectedLibraries().contains(where: { $0.id == row.libraryID }) {
            throw BeachError("媒体库已不可用，请在编辑首页中重新选择。")
        }
        let films: [Film]
        switch row.source {
        case .continuing:
            films = viewed().filter { $0.state.resume != nil }
        case .recommended:
            films = suggestions(seed: seed, limit: cards.count, offset: 0, exclude: exclude).items
        case .favorite, .later, .recent:
            return row.sort.order(filter(row.arguments))
        }
        let matching = row.usesLibrary ? films.filter { film in
            groups[film.id]?.contains(where: { $0.library.id == row.libraryID }) == true
        } : films
        if row.source == .recommended {
            let randomHero = requestedRandomHero && preview && row.id == .hero
            let order = RecommendationOrder(seed: seed, exclude: exclude)
            let previous = recommendationShelves[row.id].flatMap {
                $0.row == row && $0.randomHero == randomHero ? $0 : nil
            }
            let page: [Film]
            let ranked: [Film]
            if let previous, previous.order == order {
                ranked = matching.preservingRecommendations(previous.ids)
                page = Array(ranked.prefix(randomHero ? 8 : 20))
            } else {
                // A pull may exclude a different shelf's batch. Demote this row's
                // previous cards too, after restricting the ranking to its library.
                ranked = preview && !exclude.isEmpty ? matching.demoting(Set(previous?.ids ?? [])) : matching
                let batch = Array(ranked.prefix(20))
                page = randomHero ? CatalogPresentation.randomHero(batch, seed: seed) : row.sort.order(batch)
            }
            if preview {
                try Task.checkCancellation()
                recommendationShelves[row.id] = RecommendationShelf(row: row, order: order, randomHero: randomHero,
                                                                    ids: page.map(\.id))
                return page
            }
            return page + row.sort.recommendationPages(Array(ranked.dropFirst(page.count)))
        }
        return row.sort.order(matching)
    }
}

struct RecommendationPages {
    let order: RecommendationOrder
    let sort: HomeLayout.Sort
    let generation = UUID()
    private(set) var films: [Film] = []
    private(set) var offset = 0
    private(set) var more = false

    init(order: RecommendationOrder, sort: HomeLayout.Sort) {
        self.order = order
        self.sort = sort
    }

    mutating func restart(order: RecommendationOrder? = nil) {
        // Hiding even one film can pull an unseen film into the reordered first 40.
        self = Self(order: order ?? self.order, sort: sort)
    }

    mutating func receive(_ page: LibraryPage, reset: Bool = false) {
        if reset {
            films.removeAll()
            offset = 0
        }
        var seen = Set(films.map(\.id))
        films += sort.recommendationPages(page.items).filter { seen.insert($0.id).inserted }
        offset += page.items.count
        more = page.hasMore && !page.items.isEmpty
    }
}
