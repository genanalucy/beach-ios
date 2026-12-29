import Foundation

extension EmbyStore {
    var pendingCount: Int { local.pending.count }

    func choose(_ source: BeachSource, id: Int) throws -> Film? {
        guard itemGroups[source.itemID] == id else { return nil }
        local.personal.films[id, default: EmbyPreference()].last = source.id
        try saveLocal()
        project(id)
        return cards[id]
    }

    func begin(_ source: BeachSource, position: Double, paused: Bool,
               playbackReport: EmbyPlaybackReport? = nil) async {
        let playback = playbackReport ?? .local()
        guard checkins[source.id] != playback else { return }
        checkins[source.id] = playback
        try? await api.report(id:source.itemID,sourceID:source.mediaID,playback:playback,
                              position:position,paused:paused,event:.start)
    }

    func end(_ source: BeachSource, position: Double, playbackReport: EmbyPlaybackReport? = nil) async {
        // A delayed stop from the previous route must not end its replacement.
        guard let playback = checkins[source.id], playbackReport == nil || playbackReport == playback else { return }
        checkins[source.id] = nil
        try? await api.report(id:source.itemID,sourceID:source.mediaID,playback:playback,
                              position:position,paused:true,event:.stop)
    }

    func apply(_ edit: DailyEdit, film: Film, playbackReport: EmbyPlaybackReport? = nil) throws -> Film {
        let id = film.id
        guard let source = film.embySources?.first(where: { $0.id == film.sourceKey }) ?? primary(id),
              let row = row(for:source) else { throw BeachError("当前片源不可用") }
        var pref = local.personal.films[id] ?? EmbyPreference()
        let before = row.movie.user
        var next = before
        var field: String?
        switch edit {
        case .favorite(let value):
            next.favorite = value
            field = "favorite"
            if value { pref.disliked = false }
        case .feedback(let value):
            let undoSeen = value.isEmpty && !pref.disliked
            pref.disliked = value == "dislike"
            if value == "seen" || undoSeen { next.played = value == "seen"; field = "played" }
        case .progress(let position,let duration,_,let watched,_):
            guard position.isFinite, duration.isFinite, position >= 0, duration > 0 else { throw BeachError("进度无效") }
            pref.watched += max(0,watched ?? 0)
            next.position = min(position,duration)
            next.lastPlayed = ISO8601DateFormatter().string(from:Date())
            field = "progress"
        case .history(let completed):
            next.position = 0
            next.played = completed
            if !completed { next.lastPlayed = nil; next.playCount = 0; pref.watched = 0 }
            field = "history"
        case .reason(let text): pref.reason = text
        case .rating(let rating): pref.rating = rating
        case .later(let value): pref.later = value
        }
        if let field {
            let previous = local.pending.first { $0.item == source.itemID && $0.field == field }
            local.pending.removeAll { $0.item == source.itemID && $0.field == field }
            let playback = field == "progress" ? (playbackReport ?? checkins[source.id]) : nil
            local.pending.append(SourceEdit(item:source.itemID,source:source.mediaID,field:field,
                                            before:previous?.before ?? before,target:next,playback:playback))
        }
        local.personal.films[id] = pref
        try saveLocal()
        project(id)
        return cards[id] ?? film
    }

    func commit(_ user: EmbyUserData, item: String, sources: [EmbySource] = []) {
        guard let id = itemGroups[item], var rows = groups[id] else { return }
        // The index has one row per library, but Emby stores user data per item.
        for index in rows.indices where rows[index].movie.id == item {
            rows[index].movie.user = user
        }
        groups[id] = rows
        saveIndexUser(item)
        details[item]?.user = user
        // Keep additional detail sources in memory only.
        if !sources.isEmpty, let index = rows.firstIndex(where: { $0.movie.id == item }) {
            groups[id]?[index].movie.includeSources(sources)
        }
        project(id)
    }

    func flush() async throws -> Int {
        guard !activeSync, !erased else { return 0 }
        activeSync = true
        defer { activeSync = false }
        var conflicts = 0
        while let change = local.pending.first {
            try Task.checkCancellation()
            let key = change.item + ":" + change.source
            let active = checkins[key]
            let playback = change.playback ?? active
            let live = active != nil && active == playback && change.field == "progress"
            var remote = change.before
            if !live { remote = try await api.userData(id:change.item) }
            guard !erased else { throw CancellationError() }
            let collision: Bool
            switch change.field {
            case "favorite": collision = remote.favorite != change.before.favorite
            case "played": collision = remote.played != change.before.played
            default: collision = remote.lastPlayed != change.before.lastPlayed ||
                abs(remote.position - change.before.position) >= 2 || remote.played != change.before.played
            }
            if !collision {
                switch change.field {
                case "favorite":
                    try await api.favorite(id:change.item,value:change.target.favorite)
                case "played","history":
                    try await api.played(id:change.item,value:change.target.played)
                default:
                    try await api.report(id:change.item,sourceID:change.source,playback:playback ?? .local(),
                        position:change.target.position,paused: !live,event: live ? .progress : .stop)
                }
                change.apply(to:&remote)
            } else { conflicts += 1 }
            guard !erased else { throw CancellationError() }
            commit(remote,item:change.item)
            if let index = local.pending.firstIndex(where: { $0.item == change.item && $0.field == change.field }) {
                if collision || local.pending[index].nonce == change.nonce { local.pending.remove(at:index) }
                else { local.pending[index].before = remote }
                try saveLocal()
            }
            if let id = itemGroups[change.item] { project(id) }
        }
        return conflicts
    }
}

extension SourceEdit {
    func apply(to value: inout EmbyUserData) {
        switch field {
        case "favorite": value.favorite = target.favorite
        case "played": value.played = target.played
        case "history":
            value.played = target.played
            value.position = 0
            value.lastPlayed = target.lastPlayed
            if !target.played { value.playCount = 0 }
        default: value.position = target.position; value.lastPlayed = target.lastPlayed
        }
    }
}
