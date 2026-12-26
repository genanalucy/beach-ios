import Foundation

struct WallEntry: Decodable, Identifiable {
    let name: String
    let count: Int
    let image: Bool
    var id: String { name }
}

struct WallPage: Decodable {
    static let pageSize = 28
    static let minimumActorFilms = 10
    static func randomSeed() -> Int { Int.random(in: 1...1_000_000) }

    let actors: [WallEntry]
    let studios: [WallEntry]

    // Older Beach servers paginate before applying the home wall's threshold.
    var visibleActors: [WallEntry] { actors.filter { $0.count >= Self.minimumActorFilms } }
}

struct DiscoverOption: Codable, Identifiable, Equatable {
    let key: String
    let name: String
    var id: String { key }
    static let any = Self(key: "", name: "不限")
}

struct DiscoverOptions: Decodable {
    let libraries: [DiscoverOption]
    let years: [DiscoverOption]
    let regions: [DiscoverOption]
}

struct DiscoverFacets: Decodable, Equatable {
    struct Tag: Decodable, Identifiable, Equatable {
        let name: String
        let count: Int
        var id: String { name }
    }
    let total: Int
    let tags: [Tag]
    let years: [DiscoverOption]
    let quick: [String]
}

struct DiscoverFilters: Codable, Equatable {
    var scope = "all"
    var sort = "recent"
    var ascending = false
    var seed = 0
    var library = DiscoverOption.any
    var region = DiscoverOption.any
    var year = DiscoverOption.any
    var addedDays = 0
    var actor = ""
    var studio = ""
    var series = ""
    var tag = ""
    var tag2 = ""
    var state = ""
    var length = ""
    var medium = ""
    var orient = ""
    var rating = 0
    var quick = ""

    static let quickOrder = ["playable", "ltx", "solo", "magnet", "ltx_magnet", "subtitle"]
    static let quickNames = ["playable":"可播放", "ltx":"LTX 可播放", "solo":"单体作品",
                             "magnet":"含磁链", "ltx_magnet":"含 LTX 磁链", "subtitle":"含字幕"]
    static let sortOrder = ["release", "recent", "played", "rating", "title", "plays", "dur", "size", "daily", "seed"]
    static let sortNames = ["release":"发行日期", "recent":"最近入库", "played":"最近播放", "rating":"个人评分",
                            "title":"片名", "plays":"播放次数", "dur":"时长", "size":"文件大小",
                            "daily":"每日轮换", "seed":"随机顺序"]
    var directional: Bool { sort != "daily" && sort != "seed" }

    var selectedTags: [String] { [tag, tag2].filter { !$0.isEmpty } }

    mutating func clearConditions() {
        self = DiscoverFilters(scope: scope, sort: sort, ascending: ascending, seed: seed)
    }

    mutating func remove(_ field: Field) {
        switch field {
        case .library: library = .any
        case .region: region = .any
        case .year: year = .any
        case .addedDays: addedDays = 0
        case .actor: actor = ""
        case .studio: studio = ""
        case .series: series = ""
        case .tag: tag = tag2; tag2 = ""
        case .tag2: tag2 = ""
        case .orient: orient = ""
        case .quick: quick = ""
        case .state: state = ""
        case .length: length = ""
        case .medium: medium = ""
        case .rating: rating = 0
        }
    }

    mutating func toggleTag(_ value: String, lockedTag: Bool) {
        if lockedTag {
            tag2 = tag2 == value ? "" : value
        } else if tag == value {
            remove(.tag)
        } else if tag2 == value {
            tag2 = ""
        } else if tag.isEmpty {
            tag = value
        } else {
            tag2 = value
        }
    }

    func arguments(query: String, facet: BeachFollow?, playlistID: Int?) -> [String: String] {
        var args = params
        args["q"] = query
        if let facet { args[facet.kind] = facet.name }
        if let playlistID { args["playlist_id"] = String(playlistID) }
        return args
    }

    static let states = ["fresh":"新鲜", "played":"播放过", "liked":"喜欢", "dislike":"不合口味",
                         "flagged":"已标记", "seen":"看过了", "later":"稍后看"]
    static let lengths = ["short":"20 分钟以内", "medium":"20–60 分钟", "long":"1–2 小时", "feature":"2 小时以上"]
    static let media = ["strm":"STRM", "file":"本地视频", "jav":"有发行编号"]
    enum Field {
        case library, region, year, addedDays, actor, studio, series, tag, tag2, orient, quick, state, length, medium, rating
    }

    var applied: [(field: Field, label: String)] {
        let values: [(Field, String)] = [
            (.library, library.key.isEmpty ? "" : library.name),
            (.region, region.key.isEmpty ? "" : region.name),
            (.year, year.key.isEmpty ? "" : year.name),
            (.addedDays, addedDays > 0 ? "近 \(addedDays) 天入库" : ""),
            (.actor, actor), (.studio, studio), (.series, series), (.tag, tag), (.tag2, tag2), (.orient, orient),
            (.quick, Self.quickNames[quick] ?? ""), (.state, Self.states[state] ?? ""),
            (.length, Self.lengths[length] ?? ""), (.medium, Self.media[medium] ?? ""),
            (.rating, rating > 0 ? "\(rating) 分以上" : "")
        ]
        return values.filter { !$0.1.isEmpty }
    }

    var params: [String: String] {
        var result = ["scope":scope, "sort":sort, "ascending":ascending ? "1":"0", "seed":String(seed),
         "library":library.key, "region":region.key, "year":year.key, "actor":actor,
         "studio":studio, "series":series, "tag":tag, "tag2":tag2, "state":state,
         "length":length, "medium":medium, "orient":orient, "rating":String(rating), "quick":quick]
        if addedDays > 0 { result["added_days"] = String(addedDays) }
        return result
    }
}
