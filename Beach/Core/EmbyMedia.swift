import Foundation

extension EmbyMovie {
    // List, detail and PlaybackInfo can each return only part of the same item's versions.
    mutating func includeSources(_ versions: [EmbySource]) {
        for version in versions {
            guard let i = sources.firstIndex(where: { $0.id == version.id }) else {
                sources.append(version)
                continue
            }
            let old = sources[i]
            var updated = version
            updated.name = version.name ?? old.name
            updated.path = version.path ?? old.path
            updated.container = version.container ?? old.container
            updated.width = version.width ?? old.width
            updated.height = version.height ?? old.height
            updated.bitrate = version.bitrate ?? old.bitrate
            updated.duration = version.duration ?? old.duration
            updated.isRemote = version.isRemote || old.isRemote
            sources[i] = updated
        }
    }

    // PlaybackInfo is the authoritative set for an explicit source lookup.
    // Preserve metadata already known for surviving versions while dropping
    // versions that Emby has withdrawn.
    mutating func replaceSources(_ versions: [EmbySource]) {
        guard !versions.isEmpty else { return }
        let previous = sources
        sources = versions.map { version in
            guard let old = previous.first(where: { $0.id == version.id }) else { return version }
            var updated = version
            updated.name = version.name ?? old.name
            updated.path = version.path ?? old.path
            updated.container = version.container ?? old.container
            updated.width = version.width ?? old.width
            updated.height = version.height ?? old.height
            updated.bitrate = version.bitrate ?? old.bitrate
            updated.duration = version.duration ?? old.duration
            updated.isRemote = version.isRemote || old.isRemote
            return updated
        }
    }
}

extension EmbyStore {
    private func checkMediaAccess() throws {
        guard !erased, !Task.isCancelled else { throw CancellationError() }
    }

    @discardableResult
    private func checkMediaAccess(for source: BeachSource) throws -> Film {
        try checkMediaAccess()
        guard let film = card(for: source), film.playbackSources.contains(where: { $0.id == source.id }) else {
            throw BeachError("该片源已不在当前媒体库中。")
        }
        return film
    }

    // URLSession is shared across logins. Cancel just this lookup when its
    // caller leaves, or all lookups belonging to a retired login.
    private func mediaRequest<Value: Sendable>(
        _ fetch: @escaping @Sendable (EmbyClient) async throws -> Value
    ) async throws -> Value {
        try checkMediaAccess()
        let id = UUID()
        let request = Task {
            try checkMediaAccess()
            return try await fetch(api)
        }
        cancelMediaRequests[id] = { _ in request.cancel() }
        defer { cancelMediaRequests[id] = nil }
        let result = await withTaskCancellationHandler {
            await request.result
        } onCancel: {
            request.cancel()
        }
        try checkMediaAccess()
        return try result.get()
    }

    func inboxPoster(id: String) async throws -> Data {
        guard !id.isEmpty, !id.contains("/"), id != ".", id != ".." else {
            throw BeachError("Emby 项目标识无效。")
        }
        return try await mediaRequest { try await $0.image(id: id, width: 400) }
    }

    // A newly imported item may be playable before the next library scan.
    func resolveInboxItem(_ item: String) async throws {
        guard !item.contains("/") else { throw BeachError("Emby 项目标识无效。") }
        let epoch = generation
        let movie: EmbyMovie
        do {
            movie = try await mediaRequest { try await $0.movie(id: item).movie }
        } catch let error as BeachError where error.status == 404 {
            // Only a missing item permits choosing a different film by code.
            guard epoch == generation else { throw CancellationError() }
            return
        }
        guard epoch == generation else { throw CancellationError() }
        if itemGroups[item] == nil { registerInboxMovie(movie) }
    }

    func previewURL(for source: BeachSource, direct: Bool) async throws -> URL {
        if direct { return try await resolve(source, relay: false, forPlayback: false) }
        try checkMediaAccess(for: source)
        return try api.previewURL(for: source)
    }

    private func serverVersion(_ source: BeachSource) -> String {
        // IndexedMovie uses the item ID as a placeholder until versions arrive.
        row(for: source)?.movie.sources.isEmpty == true ? "" : source.mediaID
    }

    func resolve(_ source: BeachSource, relay: Bool, forPlayback: Bool = true) async throws -> URL {
        try checkMediaAccess(for: source)
        if relay {
            let version = serverVersion(source)
            let url = try await mediaRequest { try await $0.relayURL(id: source.itemID, sourceID: version) }
            try checkMediaAccess(for: source)
            return url
        }
        let info = try await mediaRequest {
            try await $0.playbackInfo(id: source.itemID, sourceID: source.mediaID,
                                      forPlayback: forPlayback, retainRemoteURL: true)
        }
        return try await directURL(for: source, info: info)
    }

    // A retired login must not follow a redirect from a late PlaybackInfo response.
    private func directURL(for source: BeachSource, info: EmbyPlayback) async throws -> URL {
        try checkMediaAccess(for: source)
        let url = try await mediaRequest { try await $0.directURL(info: info, sourceID: source.mediaID) }
        try checkMediaAccess(for: source)
        guard let url else {
            throw BeachError("Emby 未提供可用的直链，请使用自动播放。")
        }
        return url
    }

    func openStream(_ source: BeachSource, route: EmbyRoute, links: PlaybackLinks? = nil) async throws -> EmbyStream {
        let filmID = try checkMediaAccess(for: source).id
        if route != .direct {
            let version = serverVersion(source)
            let stream = try await mediaRequest { api in
                try await api.serverStream(id: source.itemID, sourceID: version, route: route) {
                    try await self.checkMediaAccess(for: source)
                }
            }
            try checkMediaAccess(for: source)
            return stream
        }
        let preload = try await links?.preloadNonce(filmID, sourceID: source.id)
        let stream: EmbyStream
        do {
            try checkMediaAccess(for: source)
            let info = try await mediaRequest { try await $0.playbackInfo(id: source.itemID, sourceID: source.mediaID) }
            guard let selected = info.sources.first(where: { $0.id == source.mediaID }), !selected.requiresHeaders
            else { throw BeachError("该片源需要通过 Emby 播放。") }
            // A stable version ID can point to a newly signed URL or a new redirect target.
            let url = try await directURL(for: source, info: info)
            stream = EmbyStream(url: url, route: .direct, sessionID: info.sessionID)
        } catch {
            try await links?.validatePreload(preload, against: nil)
            throw error
        }
        try await links?.validatePreload(preload, against: stream.url)
        try checkMediaAccess(for: source)
        return stream
    }

    private func cancelWaiter(_ id: UUID) {
        cancelMediaRequests.removeValue(forKey: id)?(self)
    }

    private func wait<Value>(for lookup: MediaLookup<Value>) async throws -> Value {
        let id = UUID()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                lookup.waiters[id] = reply
                cancelMediaRequests[id] = { _ in
                    // The last consumer waits for the producer to unwind its
                    // conflict tracking. New reads skip the cancelled task.
                    if lookup.waiters.count == 1 {
                        lookup.task?.cancel()
                    } else {
                        lookup.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        try checkMediaAccess()
        guard lookup.epoch == generation else { throw CancellationError() }
        return value
    }

    private func finish<Value>(_ lookup: MediaLookup<Value>, _ result: Result<Value, Error>) {
        for (id, reply) in lookup.waiters {
            cancelMediaRequests[id] = nil
            if Task.isCancelled || erased || lookup.epoch != generation {
                reply.resume(throwing: CancellationError())
            } else {
                reply.resume(with: result)
            }
        }
        lookup.waiters.removeAll()
        lookup.task = nil
    }

    func detailMovie(_ item: String, refresh: Bool = false) async throws -> EmbyMovie {
        try checkMediaAccess()
        if !refresh, let current = movieLookups[item], current.epoch == generation,
           current.task?.isCancelled == false { return try await wait(for: current) }
        if !refresh, let value = details[item] { return value }
        let epoch = generation
        var reads = detailReads[item] ?? DetailReads()
        reads.pending += 1
        reads.issued += 1
        let request = reads.issued
        detailReads[item] = reads
        let lookup = MediaLookup<EmbyMovie>(epoch: epoch)
        movieLookups[item] = lookup
        lookup.task = Task {
            defer { if movieLookups[item] === lookup { movieLookups[item] = nil } }
            do {
                let movie = try await fetchMovie(item, epoch: epoch, request: request)
                finish(lookup, .success(movie))
            } catch { finish(lookup, .failure(error)) }
        }
        return try await wait(for: lookup)
    }

    private func fetchMovie(_ item: String, epoch: Int, request: Int) async throws -> EmbyMovie {
        defer {
            detailReads[item]?.pending -= 1
            if detailReads[item]?.pending == 0 { detailReads[item] = nil }
        }
        try checkMediaAccess()
        guard generation == epoch else { throw CancellationError() }
        let response = try await api.movie(id:item)
        var movie = response.movie
        try checkMediaAccess()
        guard generation == epoch, let latest = detailReads[item] else { throw CancellationError() }
        guard let current = indexedUser(item) else {
            throw BeachError("影片不在当前选库范围内")
        }
        // A later detail may already have won. Otherwise apply only the fields
        // that were not confirmed independently while this request was in flight.
        if latest.applied > request {
            guard let newer = details[item] else { throw CancellationError() }
            return newer
        }
        let favorite = !response.hasFavorite || latest.favoriteThrough >= request ? current.favorite : movie.user.favorite
        if latest.playbackThrough >= request || hasOlderPlaybackDate(movie.user, than: current) {
            movie.user = current
        }
        movie.user.favorite = favorite
        movie.user = preservePlayback(movie.user, item: item, current: current,
                                      explicitZero: response.explicitZero && latest.playbackThrough < request)
        detailReads[item]?.applied = request
        recordUserChanges(movie.user, item: item, field: nil, fromDetail: true)
        if details.count >= 200, let key = details.keys.first { details.removeValue(forKey:key) }
        details[item] = movie
        updateItem(movie.user, item: item, sources: movie.sources)
        return movie
    }

    func primary(_ id: Int) -> BeachSource? {
        guard let item = cards[id] else { return nil }
        return item.embySources?.first { $0.id == item.sourceKey }
    }

    func discoverSources(for id: Int, matching sourceID: String? = nil) async throws -> Film {
        let (item, snapshot) = try await sourceDiscovery(for: id, matching: sourceID)
        guard snapshot.playbackSources.contains(where: { $0.itemID == item }) else {
            throw BeachError("当前 Emby 版本没有可播放的片源。")
        }
        return snapshot
    }

    // Only the item actually queried is authoritative, even on a grouped card.
    func sourceDiscovery(for id: Int, matching sourceID: String? = nil) async throws -> (item: String, film: Film) {
        try checkMediaAccess()
        let item: String
        if let sourceID {
            // A mark can belong to a secondary library or a version only exposed by PlaybackInfo.
            guard let row = groups[id]?.first(where: { sourceID.hasPrefix($0.movie.id + ":") }) else {
                throw BeachError("该标记的片源已不在当前媒体库中。")
            }
            item = row.movie.id
        } else {
            guard let primary = primary(id) else { throw BeachError("影片不可用") }
            item = primary.itemID
        }
        // Browsing and explicit checks can share one request, but only an
        // explicit check consumes an empty snapshot. Keep the index intact.
        return (item, try await sourceSnapshot(for: id, item: item))
    }

    private func sourceSnapshot(for id: Int, item: String) async throws -> Film {
        // Rebuilding the library can move an item to another film while
        // PlaybackInfo is in flight. Its result belongs to the original card.
        if let current = sourceLookups[item], current.filmID == id,
           current.lookup.epoch == generation, current.lookup.task?.isCancelled == false {
            return try await wait(for: current.lookup)
        }
        let lookup = MediaLookup<Film>(epoch: generation)
        sourceLookups[item] = (id, lookup)
        lookup.task = Task {
            defer { if sourceLookups[item]?.lookup === lookup { sourceLookups[item] = nil } }
            do {
                let film = try await fetchSources(for: id, item: item, epoch: lookup.epoch)
                finish(lookup, .success(film))
            } catch { finish(lookup, .failure(error)) }
        }
        return try await wait(for: lookup)
    }

    private func fetchSources(for id: Int, item: String, epoch: Int) async throws -> Film {
        try checkMediaAccess()
        guard generation == epoch else { throw CancellationError() }
        let info = try await api.playbackInfo(id: item, forPlayback: false, allowEmpty: true)
        try checkMediaAccess()
        guard epoch == generation, var rows = groups[id], rows.contains(where: { $0.movie.id == item }) else {
            throw CancellationError()
        }
        if info.sources.isEmpty {
            guard let card = cards[id] else { throw BeachError("影片不可用") }
            return card.applyingItemSources([item: []])
        }
        // An item can be indexed in multiple libraries. Projecting even one
        // stale copy would put its withdrawn versions back on the card.
        for index in rows.indices where rows[index].movie.id == item {
            rows[index].movie.replaceSources(info.sources)
        }
        groups[id] = rows
        details[item]?.replaceSources(info.sources)
        project(id)
        guard let film = cards[id] else { throw BeachError("影片不可用") }
        return film
    }

    // Quick play can start from a list item without ever visiting FilmDetail.
    func playbackFilm(_ film: Film, ask: Bool = BeachSource.shouldAsk) async -> Film {
        guard film.explicitSource != true, film.playbackSources.count <= 1,
              let source = primary(film.id) else { return film }
        if cards[film.id]?.playbackSources.count == 1, ask || details[source.itemID] == nil {
            _ = try? await detailMovie(source.itemID)
        }
        if ask, !Task.isCancelled, cards[film.id]?.playbackSources.count == 1,
           let discovered = try? await discoverSources(for: film.id) { return discovered }
        return cards[film.id] ?? film
    }

    func loadExtras(_ id: Int) async throws -> FilmExtras {
        try checkMediaAccess()
        guard let source = primary(id), let indexed = row(for:source) else { throw BeachError("影片不可用") }
        let epoch = generation
        let movie = (try? await detailMovie(source.itemID)) ?? indexed.movie
        try checkMediaAccess()
        guard generation == epoch else { throw CancellationError() }
        return FilmExtras(director: movie.director, summary: movie.overview,
                          stills: max(0, movie.backdropTags.count - 1),
                          hasLandscape: !movie.backdropTags.isEmpty, releaseDate: movie.releaseDate,
                          duration: movie.duration, rating: movie.rating)
    }

    func picture(_ id: Int, index: Int, sourceID: String? = nil) async throws -> Data {
        try checkMediaAccess()
        guard let source = cards[id]?.playbackSources.first(where: { $0.id == sourceID }) ?? primary(id)
        else { throw BeachError("图片不可用") }
        let data = try await api.backdrop(id: source.itemID, index: index)
        try checkMediaAccess()
        return data
    }

    func assistant(_ fields: [String:Any], body: Data?) async throws -> Data {
        guard !erased else { throw CancellationError() }
        guard let body else {
            let tasks = (try? PhoneAIStorage.read(namespace))?.flatMap { $0.provider.tasks } ?? []
            return try jsonObject(["tasks": Array(Set(tasks + ["search","tags"]))])
        }
        let request = try JSONDecoder().decode(AssistantTurn.self, from: body)
        return try await assistantReply(request)
    }
}
