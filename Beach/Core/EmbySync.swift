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
        guard !erased, checkins[source.id] != playback else { return }
        checkins[source.id] = playback
        try? await api.report(id:source.itemID,sourceID:source.mediaID,playback:playback,
                              position:position,paused:paused,event:.start)
    }

    func end(_ source: BeachSource, position: Double, playbackReport: EmbyPlaybackReport? = nil) async {
        // A delayed stop from the previous route must not end its replacement.
        guard !erased, let playback = checkins[source.id], playbackReport == nil || playbackReport == playback,
              position.isFinite, position >= 0, position < 1e11 else { return }
        checkins[source.id] = nil
        let previous = progressReport?.playback == playback ? progressReport?.task : nil
        let nonce = UUID()
        let pending = local.pending.firstIndex { $0.item == source.itemID && $0.field == "progress" }
        let sameSession = pending.map {
            local.pending[$0].source == source.mediaID && local.pending[$0].playback == playback
        } ?? true
        if sameSession, let user = row(for: source)?.movie.user,
           !local.pending.contains(where: { $0.item == source.itemID && $0.field == "history" }) {
            // A prior progress response must not acknowledge this stop. Keep its
            // conflict baseline even if we haven't yet sent the previous sample.
            var final = pending.map { local.pending[$0] } ?? SourceEdit(
                item: source.itemID, source: source.mediaID, field: "progress",
                before: user, target: user, playback: playback)
            final.nonce = nonce
            final.target.position = position
            if pending == nil { final.target.lastPlayed = ISO8601DateFormatter().string(from: Date()) }
            if let pending { local.pending[pending] = final } else { local.pending.append(final) }
            try? saveLocal()
            if let id = itemGroups[source.itemID] { project(id) }
        }
        let task = Task {
            defer { stopping[nonce] = nil }
            _ = try? await previous?.value
            guard !erased else { throw CancellationError() }
            try await api.report(id:source.itemID,sourceID:source.mediaID,playback:playback,
                                 position:position,paused:true,event:.stop)
            guard !erased, let index = local.pending.firstIndex(where: { $0.nonce == nonce }),
                  var user = row(for: source)?.movie.user else { return }
            local.pending.remove(at: index).apply(to: &user)
            commit(user, item: source.itemID)
            try saveLocal()
        }
        stopping[nonce] = task
        try? await task.value
    }

    func apply(_ edit: DailyEdit, film: Film, playbackReport: EmbyPlaybackReport? = nil) throws -> Film {
        guard !erased else { throw CancellationError() }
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
            if let stop = stopping[change.nonce] {
                try await stop.value
                continue
            }
            let key = change.item + ":" + change.source
            let active = checkins[key]
            let playback = change.playback
            let live = active != nil && active == playback && change.field == "progress"
            let initial = indexedUser(change.item)
            var remote = change.before
            if !live { remote = try await api.userData(id:change.item) }
            guard !erased else { throw CancellationError() }
            guard local.pending.first?.nonce == change.nonce else { continue }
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
                    if live, let playback {
                        let task = Task {
                            try await api.report(id:change.item,sourceID:change.source,playback:playback,
                                position:change.target.position,paused:false,event:.progress)
                        }
                        progressReport = (playback, task)
                        defer { progressReport = nil }
                        try await task.value
                        // Other fields may have advanced while this sample was queued.
                        guard checkins[key] == playback else { continue }
                        remote = indexedUser(change.item) ?? remote
                    } else {
                        try await api.report(id:change.item,sourceID:change.source,playback:playback ?? .local(),
                            position:change.target.position,paused:true,event:.stop)
                    }
                }
                change.apply(to:&remote)
            } else { conflicts += 1 }
            guard !erased else { throw CancellationError() }
            if change.field == "favorite", let current = indexedUser(change.item), current != initial {
                // A stop can finish while the independent favorite request is in flight.
                let favorite = remote.favorite
                remote = current
                remote.favorite = favorite
            }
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

    private func indexedUser(_ item: String) -> EmbyUserData? {
        guard let id = itemGroups[item] else { return nil }
        return groups[id]?.first { $0.movie.id == item }?.movie.user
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
