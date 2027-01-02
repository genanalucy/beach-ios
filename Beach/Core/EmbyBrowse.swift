import Foundation

struct EmbySearchTerms {
    private let terms: [String]

    init(_ query: String) {
        var seen = Set<String>()
        terms = query.lowercased().split(whereSeparator: \.isWhitespace)
            .map(String.init).filter { seen.insert($0).inserted }
    }

    var isEmpty: Bool { terms.isEmpty }

    func matches(_ text: String) -> Bool {
        terms.allSatisfy { text.contains($0) }
    }
}

extension EmbyStore {
    var all: [Film] { ordered.compactMap { cards[$0] } }

    func values(_ f: Film, kind: String) -> [String] {
        switch kind {
        case "actor": return f.performers
        case "studio": return groups[f.id]?.first?.movie.studios.map(\.name) ?? []
        case "tag": return f.tags
        case "series": return [f.series].compactMap { $0 }
        default: return []
        }
    }

    func labels(_ f: Film) -> [String] {
        ["actor","studio","tag","series"].flatMap { kind in values(f,kind:kind).map { kind + ":" + $0 } }
    }

    func searchable(_ f: Film) -> String {
        let rows = groups[f.id] ?? []
        if rows.count > 1 { return searchable(f.id, rows: rows) }
        var fields = [f.title, f.code, f.originalTitle, f.series].compactMap { $0 }
        fields += rows.first?.movie.studios.map(\.name) ?? []
        return (fields + f.performers + f.tags).joined(separator: "\n").lowercased()
    }

    private func searchable(_ id: Int, rows: [IndexedMovie]) -> String {
        let pref = local.personal.films[id]
        var fields = [String]()
        // Two libraries can receive metadata updates for the same item at different times.
        for row in rows {
            let movie = row.movie
            fields += [pref?.title ?? movie.name, pref?.code ?? Self.code(movie),
                       movie.originalTitle, movie.series].compactMap { $0 }
            fields += movie.studios.map(\.name)
            fields += movie.actors.map(\.name)
            fields += pref?.tags ?? (movie.genres + movie.tags)
        }
        return fields.joined(separator: "\n").lowercased()
    }

    func watched(_ f: Film) -> Bool {
        f.state.feedback == "seen" || f.sourceStates?.values.contains { $0.feedback == "seen" } == true
    }

    func hasHistory(_ film: Film) -> Bool {
        film.state.position > 0 || watched(film)
    }

    func liked(_ f: Film) -> Bool {
        f.sourceStates?.values.contains { $0.favorite } == true || f.state.favorite
    }

    func last(_ id: Int) -> String {
        historyDates[id]?.raw ?? ""
    }

    private func lastOrder(_ id: Int) -> String { historyDates[id]?.order ?? "" }

    func historyIDs() -> [Int] {
        guard !erased else { return [] }
        if let historyOrder { return historyOrder }
        var ids = ordered.filter { cards[$0].map(hasHistory) == true }
        ids.sort { lastOrder($0) > lastOrder($1) }
        historyOrder = ids
        return ids
    }

    func viewed() -> [Film] {
        historyIDs().compactMap { cards[$0] }
    }

    // SplitMix64 finalizer avoids correlated draws for sequential catalog IDs.
    // Midpoints of 52-bit buckets keep both logarithms finite.
    private static func recommendationNoise(seed: Int, id: Int) -> Double {
        var bits = UInt64(truncatingIfNeeded: seed) &* 0x9e3779b97f4a7c15 &+ UInt64(truncatingIfNeeded: id)
        bits = (bits ^ (bits >> 30)) &* 0xbf58476d1ce4e5b9
        bits = (bits ^ (bits >> 27)) &* 0x94d049bb133111eb
        bits ^= bits >> 31
        let draw = (Double(bits >> 12) + 0.5) / 4_503_599_627_370_496
        return -log(-log(draw)) * 85
    }

    func suggestions(seed: Int, limit: Int, offset: Int, hidden: Bool = false, related: Film? = nil,
                     exclude: Set<Int> = [], preserving ids: [Int] = [], now: Date = Date()) -> LibraryPage {
        let rotate = related == nil && !hidden
        var effectiveSeed = seed
        if rotate && seed == 0 {
            // A page opened before midnight must finish with the original ordering.
            if offset == 0 || dailyRecommendationSeed == nil {
                dailyRecommendationSeed = Int(now.timeIntervalSince1970 / 86400)
            }
            effectiveSeed = dailyRecommendationSeed ?? seed
        }
        if let cached = ranking, cached.seed == effectiveSeed, cached.hidden == hidden, cached.related == related?.id,
           local.personal.follows == cached.follows, cached.exclude == exclude, cached.preserved == ids {
            let page = cached.rows.dropFirst(offset).prefix(limit).compactMap { id, reason -> Film? in
                guard var card = cards[id] else { return nil }
                card.recommendationReason = reason
                return card
            }
            return LibraryPage(items: page, hasMore: offset + limit < cached.rows.count)
        }
        var weights = [String:Int]()
        var frequency = [String:Int]()
        var candidates: [(film:Film, tokens:[String])] = []
        let catalog = all
        for film in catalog {
            var unique = Set<String>()
            let tokens = labels(film).filter { unique.insert($0).inserted }
            for key in tokens { frequency[key, default: 0] += 1 }
            let blocked = film.state.feedback == "dislike" || local.personal.films[film.id]?.hidden == true
                || (1..<40).contains(film.state.rating)
            if !blocked {
                let weight = (liked(film) ? 5 : 0) + (film.state.rating >= 60 ? 3 : 0)
                    + ((film.state.leaveRatio >= 0.5 || watched(film)) ? 1 : 0)
                if weight > 0 { for key in tokens { weights[key, default: 0] += weight } }
            }
            if blocked == hidden, film.id != related?.id { candidates.append((film,tokens)) }
        }
        for item in local.personal.follows { weights[item.kind + ":" + item.name, default: 0] += 12 }
        let reference = Set(related.map(labels) ?? [])
        let size = Double(catalog.count + 1)
        let scale = log(size)
        var signals = [String:Double]()
        for (key, count) in frequency {
            let weight = weights[key] ?? 0
            let shared = reference.contains(key)
            guard weight > 0 || shared else { continue }
            let idf = catalog.count <= 1 ? 1 : log(size / Double(count + 1)) / scale
            let affinity = sqrt(Double(min(30, weight)) / 30)
            signals[key] = idf * (related == nil ? 500 * affinity : (shared ? 1200 : 0) + 50 * affinity)
        }
        var ranking = [(Double,Int,Film)]()
        for (index, entry) in candidates.enumerated() {
            var item = entry.film
            var best = 0.0, second = 0.0, third = 0.0
            var reason = ""
            for key in entry.tokens {
                guard let strength = signals[key], strength > third else { continue }
                if strength > best {
                    third = second
                    second = best
                    best = strength
                    reason = String(key.drop(while: { $0 != ":" }).dropFirst())
                } else if strength > second {
                    third = second
                    second = strength
                } else { third = strength }
            }
            // A weighted mean of the strongest three signals bounds the influence of long tag lists.
            let affinity = 0.60 * best + 0.25 * second + 0.15 * third
            let fresh = !watched(item) && item.state.position < 1
            let noise = rotate ? Self.recommendationNoise(seed: effectiveSeed, id: item.id) : 0
            let freshness = fresh ? (related == nil ? 600.0 : 60.0) : 0
            let score = (item.artworkID == nil ? 0.0 : 2000.0) + freshness + affinity + noise
            item.recommendationReason = reason.isEmpty ? (fresh ? "未看过" : "再次发现") : "符合你的偏好 · " + reason
            ranking.append((score,index,item))
        }
        ranking.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }
        var deferred = [Film](), result = [Film](), recent = Set<String>()
        for (_,_,item) in ranking {
            if let name = item.performers.first, !recent.insert(name).inserted {
                deferred.append(item)
            } else { result.append(item) }
            if recent.count >= 8 { recent.removeAll() }
        }
        // Preserve illustrated choices even when only a handful of actors are indexed.
        let sequence = result + deferred
        let illustrated = sequence.filter { $0.coverKey != nil } + sequence.filter { $0.coverKey == nil }
        let sorted = rotate ? illustrated.demoting(exclude).preservingRecommendations(ids) : illustrated
        self.ranking = (effectiveSeed, hidden, related?.id, local.personal.follows, exclude, ids,
                        sorted.map { ($0.id, $0.recommendationReason ?? "") })
        return LibraryPage(items: Array(sorted.dropFirst(offset).prefix(limit)), hasMore: offset+limit < sorted.count)
    }

    func filter(_ params: [String:String], now: Date = Date()) -> [Film] {
        let list = Int(params["playlist_id"] ?? "").flatMap { id in local.personal.lists.first { $0.id == id } }
        let members = Set(list?.assetIDs ?? [])
        let rating = Int(params["rating"] ?? "") ?? 0
        let selected = params.filter { !$0.value.isEmpty }
        let query = EmbySearchTerms(params["q"] ?? "")
        let window = Int(params["added_days"] ?? "").flatMap { AddedWindow(days: $0, now: now) }
        let candidates = query.isEmpty ? ordered : ordered.filter { query.matches(searchText[$0] ?? "") }
        return candidates.compactMap { cards[$0] }.filter { f in
            if f.state.rating < rating { return false }
            if selected["playlist_id"] != nil && !members.contains(f.id) { return false }
            if selected["library"] != nil || window != nil || selected["studio"] != nil {
                guard let rows = groups[f.id] else { return false }
                func inScope(_ row: IndexedMovie) -> Bool {
                    if let library = selected["library"], row.library.id != library { return false }
                    return window?.contains(row.movie.created) ?? true
                }
                if selected["studio"] == nil && (query.isEmpty || rows.count == 1) {
                    if !rows.contains(where: inScope) { return false }
                } else {
                    let matching = rows.filter(inScope)
                    guard !matching.isEmpty else { return false }
                    if let studio = selected["studio"],
                       !matching.contains(where: { $0.movie.studios.contains { $0.name == studio } }) { return false }
                    // Recheck terms when the card also contains versions outside the requested scope.
                    if !query.isEmpty && matching.count != rows.count &&
                        !query.matches(searchable(f.id, rows: matching)) { return false }
                }
            }
            for field in ["actor","series","tag","tag2"] {
                if let target = selected[field], !values(f,kind:field == "tag2" ? "tag" : field).contains(target) { return false }
            }
            for state in [params["scope"],params["state"]].compactMap({ $0 }) {
                switch state {
                case "favorite","liked": if !liked(f) { return false }
                case "later": if !f.state.later { return false }
                case "dislike": if f.state.feedback != "dislike" { return false }
                case "rated": if f.state.rating == 0 { return false }
                case "flagged": if f.state.feedback.isEmpty { return false }
                case "seen": if !watched(f) { return false }
                case "fresh","unwatched": if hasHistory(f) { return false }
                case "history","played": if !hasHistory(f) { return false }
                default: break
                }
            }
            if let quick = selected["quick"], !quickMatches(f, quick) { return false }
            if let year = selected["year"], filmYear(f) != year { return false }
            if let medium = selected["medium"] {
                if medium == "jav" && f.code == nil { return false }
                if medium == "strm" && !f.pointer || medium == "file" && f.pointer { return false }
            }
            if let length = selected["length"] {
                guard let duration = f.duration else { return false }
                let label = duration < 1200 ? "short" : duration < 3600 ? "medium" : duration < 7200 ? "long" : "feature"
                if label != length { return false }
            }
            if let orient = selected["orient"] {
                guard let w = f.width, let h = f.height, (w == h ? "方形" : w > h ? "横屏" : "竖屏") == orient else { return false }
            }
            return true
        }
    }

    func quickMatches(_ f: Film, _ quick: String) -> Bool {
        switch quick {
        case "": return true
        case "playable": return f.playable
        case "ltx": return f.embySources?.contains(where: \.ltx) == true
        case "solo": return f.performers.count == 1
        case "subtitle": return groups[f.id]?.contains { $0.movie.hasSubtitles } == true
        default: return false
        }
    }

    func filmYear(_ f: Film) -> String { f.releaseDate.map { String($0.prefix(4)) } ?? "none" }

    func browse(_ p: [String:String], offset: Int, limit: Int) -> LibraryPage {
        var rows = filter(p)
        let ascending = p["ascending"] == "1"
        let sort = p["sort"] ?? "recent"
        let seed = sort == "daily" ? Int(Date().timeIntervalSince1970 / 86400) : Int(p["seed"] ?? "") ?? 0
        if sort == "recent" {
            if let pid = Int(p["playlist_id"] ?? ""), let list = local.personal.lists.first(where: { $0.id == pid }) {
                let selected = Set(rows.map(\.id))
                rows = list.assetIDs.filter { selected.contains($0) }.compactMap { cards[$0] }
            }
            if ascending { rows.reverse() }
        } else if sort == "release" {
            // Dates are ISO calendar dates or a year. Keep undated films last in either direction.
            rows.sort { left, right in
                guard let a = left.releaseDate else { return false }
                guard let b = right.releaseDate else { return true }
                return ascending ? a < b : a > b
            }
        } else if sort == "plays" {
            // Resolve pending history edits once, before comparing films.
            let cleared = pendingHistoryClears
            let counts = rows.map { plays($0.id, excluding: cleared) }
            let order = rows.indices.sorted { ascending ? counts[$0] < counts[$1] : counts[$0] > counts[$1] }
            rows = order.map { rows[$0] }
        } else {
            rows.sort { left,right in
                let a = ascending ? right : left
                let b = ascending ? left : right
                switch sort {
                case "title": return a.title.localizedStandardCompare(b.title) == .orderedDescending
                case "played": return lastOrder(a.id) > lastOrder(b.id)
                case "rating": return a.state.rating > b.state.rating
                case "dur": return (a.duration ?? 0) > (b.duration ?? 0)
                case "size": return size(a.id) > size(b.id)
                default: return beachID("\(seed):\(a.id)") > beachID("\(seed):\(b.id)")
                }
            }
        }
        return LibraryPage(items: Array(rows.dropFirst(offset).prefix(limit)), hasMore: rows.count > offset+limit)
    }

    private var pendingHistoryClears: Set<String> {
        Set(local.pending.lazy.filter { $0.field == "history" && !$0.target.played }.map(\.item))
    }

    func plays(_ id: Int, excluding cleared: Set<String>? = nil) -> Int {
        guard let rows = groups[id] else { return 0 }
        let ignored = cleared ?? pendingHistoryClears
        if rows.count == 1 {
            let movie = rows[0].movie
            return ignored.contains(movie.id) ? 0 : movie.user.playCount
        }
        var counted = Set<String>()
        var total = 0
        for row in rows where !ignored.contains(row.movie.id) && counted.insert(row.movie.id).inserted {
            total += row.movie.user.playCount
        }
        return total
    }

    func size(_ id: Int) -> Double {
        guard let movie = groups[id]?.first?.movie else { return 0 }
        return Double(movie.size ?? 0)
    }

    func counts(_ rows: [Film], kind: String) -> [(key:String,value:Int)] {
        var totals = [String:Int]()
        for f in rows {
            for value in Set(values(f,kind:kind)) { totals[value,default:0] += 1 }
        }
        return totals.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
    }

    func facets(_ p: [String:String]) throws -> Data {
        var options = p
        options["year"] = nil
        options["quick"] = nil
        let base = filter(options)
        let years = Set(base.filter { quickMatches($0, p["quick"] ?? "") }.map(filmYear))
        let selectedYear = p["year"] ?? ""
        let byYear = base.filter { selectedYear.isEmpty || filmYear($0) == selectedYear }
        let rows = byYear.filter { quickMatches($0,p["quick"] ?? "") }
        let tags = counts(rows,kind:"tag").filter { $0.key != p["tag"] && $0.key != p["tag2"] }.prefix(48)
        let quick = DiscoverFilters.quickOrder.filter { key in byYear.contains { quickMatches($0,key) } }
        return try jsonObject(["total":rows.count, "quick":quick, "years":yearOptions(years),
                               "tags":tags.map { ["name":$0.key,"count":$0.value] as [String:Any] }])
    }

    func yearOptions(_ years: Set<String>) -> [[String:String]] {
        years.sorted(by: >).map { ["key":$0, "name":$0 == "none" ? "未标注" : $0] }
    }

    func walls(seed: Int, page: Int) throws -> Data {
        func wall(_ kind: String) -> [[String:Any]] {
            var names = counts(all,kind:kind)
            if kind == "actor" {
                names.removeAll { $0.value < WallPage.minimumActorFilms }
            }
            if seed > 0 {
                names.sort { beachID("\(seed):\($0.key)") < beachID("\(seed):\($1.key)") }
            }
            return names.dropFirst(page * WallPage.pageSize).prefix(WallPage.pageSize).map {
                ["name":$0.key,"count":$0.value,"image":true]
            }
        }
        return try jsonObject(["actors":wall("actor"),"studios":wall("studio")])
    }
}
