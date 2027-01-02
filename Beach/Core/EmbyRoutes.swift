import Foundation

extension EmbyStore {
    private func continuingFilms() -> [Film] {
        Array(historyIDs().lazy.compactMap { self.cards[$0] }.filter { $0.state.resume != nil }.prefix(20))
    }

    func card(for source: BeachSource) -> Film? {
        guard !erased, let id = itemGroups[source.itemID] else { return nil }
        return cards[id]
    }

    func selection(for film: Film, inContinuing: Bool?) throws -> (Film, [Film]?) {
        guard !erased else { throw CancellationError() }
        let id: Int
        if film.explicitSource == true {
            guard let source = film.playbackSources.first(where: { $0.id == film.sourceKey }),
                  let group = itemGroups[source.itemID] else {
                throw BeachError("该片源已不在当前媒体库中。")
            }
            id = group
        } else {
            id = film.id
        }
        guard let current = cards[id] else { throw BeachError("该影片不在当前媒体库内。") }
        // A split can put both the remaining card and the selected item on the list.
        let membershipChanged = inContinuing.map { id != film.id || $0 != (current.state.resume != nil) } ?? false
        return (current, membershipChanged ? continuingFilms() : nil)
    }

    func jsonObject(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    func route(_ path: String, _ p: [String:String], body: Data?) async throws -> Data {
        let action = String(path.split(separator: "/").last ?? "")
        let fields = try body.map { try JSONSerialization.jsonObject(with: $0) as? [String:Any] ?? [:] } ?? [:]
        let id = Int(p["id"] ?? "") ?? fields["id"] as? Int ?? 0
        let offset = max(0,Int(p["offset"] ?? "") ?? 0)
        let limit = Int(p["limit"] ?? "") ?? 60
        let seed = Int(p["seed"] ?? "") ?? 0
        var exclude: Set<Int> { Set((p["exclude"] ?? "").split(separator: ",").compactMap { Int($0) }) }
        var preserve: [Int] { (p["preserve"] ?? "").split(separator: ",").compactMap { Int($0) } }
        let q = p["q"] ?? ""
        let encode = JSONEncoder()
        switch action {
        case "home":
            try await hydrate()
            return try encode.encode(BeachHome(continuing: continuingFilms(), recent: Array(all.prefix(20)),
                recommended: suggestions(seed: seed, limit: 20, offset: 0, exclude: exclude, preserving: preserve).items))
        case "library", "discover-films":
            return try encode.encode(browse(p,offset:offset,limit:limit))
        case "discover-facets": return try facets(p)
        case "discover-options":
            return try jsonObject(["libraries":selectedLibraries().map { ["key":$0.id,"name":$0.name] },
                "years":yearOptions(Set(all.map(filmYear))), "regions":[]])
        case "discover": return try walls(seed:seed,page:Int(p["page"] ?? "") ?? 0)
        case "discover-art": return try await entityArt(kind:p["kind"] ?? "", name:p["name"] ?? "")
        case "facets":
            var more = false
            func names(_ kind: String) -> [String] {
                let rows = counts(all,kind:kind).map(\.key).filter { q.isEmpty || $0.localizedCaseInsensitiveContains(q) }
                more = more || rows.count > offset + limit
                return Array(rows.dropFirst(offset).prefix(limit))
            }
            return try encode.encode(BeachFacets(actors:names("actor"),studios:names("studio"),tags:names("tag"),
                                                 series:names("series"),hasMore:more))
        case "item":
            guard !erased else { throw CancellationError() }
            guard let card = cards[id] else { throw BeachError("该影片不在当前媒体库内。") }
            if let source = card.embySources?.first(where: { $0.id == card.sourceKey }) {
                do { _ = try await detailMovie(source.itemID, refresh: true) }
                catch is CancellationError { throw CancellationError() }
                catch { /* Keep the local card available offline. */ }
            }
            guard !erased, !Task.isCancelled, let current = cards[id] else { throw CancellationError() }
            return try encode.encode(current)
        case "detail-extras": return try encode.encode(try await loadExtras(id))
        case "detail-image": return try await picture(id,index:Int(p["index"] ?? "") ?? 0)
        case "related":
            return try encode.encode(suggestions(seed:id,limit:24,offset:0,related:cards[id]))
        case "recommendations":
            if let flag = fields["hidden"] as? Bool {
                local.personal.films[id,default:EmbyPreference()].hidden = flag
                try saveLocal()
                return try jsonObject(["id":id, "hidden":flag])
            }
            return try encode.encode(suggestions(seed: seed, limit: limit, offset: offset,
                                               hidden: p["scope"] == "hidden", exclude: exclude, preserving: preserve))
        case "personal":
            let history = viewed()
            return try encode.encode(PersonalSummary(history: history.count, unfinished:history.filter { $0.state.resume != nil }.count,
                completed: history.filter(watched).count, favorite:all.filter(liked).count, later:all.filter(\.state.later).count,
                rated:all.filter { $0.state.rating > 0 }.count, playlists: local.personal.lists.count + smartPlaylists.count,
                following:local.personal.follows.count, downloads:0))
        case "history":
            let scope = p["scope"] ?? "all"
            let terms = EmbySearchTerms(q)
            let ids = historyIDs()
            let rows: [Int]
            if terms.isEmpty && scope == "all" {
                rows = ids
            } else {
                rows = ids.filter { id in
                    guard let f = cards[id] else { return false }
                    return (terms.isEmpty || terms.matches(searchText[id] ?? searchable(f))) &&
                        (scope == "completed" ? watched(f) : (scope == "unfinished" ? f.state.resume != nil : true))
                }
            }
            let fmt = ISO8601DateFormatter()
            let dates = ISO8601DateFormatter()
            dates.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            let page = rows.dropFirst(offset).prefix(limit).compactMap { id -> HistoryItem? in
                guard let f = cards[id] else { return nil }
                let value = last(f.id)
                let time = (dates.date(from:value) ?? fmt.date(from:value))?.timeIntervalSince1970
                return HistoryItem(film:f,lastPlayed:time,completed:watched(f),playCount:plays(f.id))
            }
            return try encode.encode(HistoryPage(items:page,hasMore:rows.count > offset+limit))
        case "following":
            let subscriptions = local.personal.follows
            let keys = Set(subscriptions.map { $0.kind + ":" + $0.name })
            let films = all.filter { !keys.isDisjoint(with:labels($0)) }
            return try encode.encode(BeachFollowing(items:subscriptions,recent:Array(films.prefix(60))))
        case "follow":
            guard let kind = fields["kind"] as? String, let name = fields["name"] as? String else { throw BeachError("关注信息不完整") }
            let item = BeachFollow(kind:kind,name:name)
            local.personal.follows.removeAll { $0 == item }
            if fields["following"] as? Bool == true { local.personal.follows.insert(item,at:0) }
            try saveLocal()
            return try jsonObject(["ok":true])
        case "playlists": return try encode.encode(["items":local.personal.lists])
        case "playlist":
            let key = id == 0 ? beachID(fields["client_id"] as? String ?? UUID().uuidString) : id
            let current = local.personal.lists.first { $0.id == key }
            if let current, current.version != fields["version"] as? Int {
                return try encode.encode(PlaylistReply(conflict:true,item:current))
            }
            let list = BeachPlaylist(id:key,name:fields["name"] as? String ?? "",
                assetIDs:fields["asset_ids"] as? [Int] ?? [],version:(current?.version ?? 0)+1)
            local.personal.lists.removeAll { $0.id == key }
            let deleting = fields["delete"] as? Bool == true
            if !deleting { local.personal.lists.insert(list,at:0) }
            try saveLocal()
            return try encode.encode(PlaylistReply(conflict:false,item:deleting ? nil : list))
        case "correct","tags":
            guard cards[id] != nil else { throw BeachError("该影片不在当前媒体库内。") }
            var pref = local.personal.films[id] ?? EmbyPreference()
            if let title = fields["title"] as? String { pref.title = title }
            if let code = fields["code"] as? String { pref.code = code }
            if let tags = fields["tags"] as? [String] { pref.tags = tags }
            local.personal.films[id] = pref
            project(id)
            try saveLocal()
            return try encode.encode(cards[id])
        case "assistant": return try await assistant(fields,body:body)
        case "downloads": return try jsonObject(["items":[]])
        default: throw BeachError("当前媒体库不支持此操作。")
        }
    }

    func artwork(_ card: Film) async throws -> Data {
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        guard let image = card.coverKey else { throw BeachError("暂无封面") }
        let data = try await api.image(id:image,tag:card.coverVersion)
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        return data
    }

    func entityArt(kind: String, name: String) async throws -> Data {
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        let matches = ordered.compactMap { groups[$0]?.first?.movie }.filter { m in
            (kind == "actor" ? m.actors : m.studios).contains { $0.name == name }
        }
        let people = matches.flatMap { kind == "actor" ? $0.actors : $0.studios }
        if let entry = people.first(where:{ $0.name == name && !$0.id.isEmpty && $0.imageTag != nil }),
           let photo = try? await api.image(id:entry.id,tag:entry.imageTag,width:240) {
            guard !erased, !Task.isCancelled else { throw CancellationError() }
            return photo
        }
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        if kind == "studio", let rep = matches.first(where:{ $0.imageTag != nil }) {
            let photo = try await api.image(id:rep.id,tag:rep.imageTag,width:280)
            guard !erased, !Task.isCancelled else { throw CancellationError() }
            return photo
        }
        throw BeachError("暂无图片")
    }
}
