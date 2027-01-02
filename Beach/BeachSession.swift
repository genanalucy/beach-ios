import Foundation
import Observation

func readableError(_ error: Error) -> String {
    if let known = error as? BeachError { return known.message }
    if error is DecodingError { return "无法读取返回的数据，请核对格式和版本。" }
    if (error as? URLError)?.code == .timedOut { return "连接超时，请检查网络。" }
    return "连接失败，请核对地址、局域网权限和服务状态。"
}

// The signed-out Inbox sheet also needs to wait for its previous PlayerView.
@MainActor @Observable
final class PlayerTeardown {
    private struct Waiter {
        let ignoring: UUID?
        let continuation: CheckedContinuation<Bool, Never>
    }

    @ObservationIgnored private var active: Set<UUID> = []
    @ObservationIgnored private var previewStops: [UUID: @MainActor () -> Void] = [:]
    private var waiters: [UUID: Waiter] = [:]
    var waiting: Bool { !waiters.isEmpty }

    func register(_ token: UUID, stopPreview: (@MainActor () -> Void)? = nil) {
        active.insert(token)
        previewStops[token] = stopPreview
    }

    private func ready(ignoring token: UUID?) -> Bool {
        !active.contains { $0 != token }
    }

    func unregister(_ token: UUID) {
        previewStops[token] = nil
        active.remove(token)
        for (id, waiter) in waiters where ready(ignoring: waiter.ignoring) {
            waiters.removeValue(forKey: id)?.continuation.resume(returning: true)
        }
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume(returning: false)
    }

    func wait(timeout: Duration?, ignoring token: UUID? = nil) async -> Bool {
        guard !Task.isCancelled else { return false }
        // A grid behind the player can stay mounted. Its decoder owns its
        // token until the stop callback, even if this request times out.
        let stops = previewStops.values
        previewStops.removeAll()
        stops.forEach { $0() }
        if ready(ignoring: token) { return !Task.isCancelled }
        let id = UUID()
        let timer = timeout.map { limit in
            Task { @MainActor [weak self] in
                do { try await Task.sleep(for: limit) } catch { return }
                guard let self, waiters[id] != nil else { return }
                DiagnosticLog.shared.record(.error, module: .player,
                    message: "teardown timeout owners=\(active.count)")
                cancel(id)
            }
        }
        defer { timer?.cancel() }
        let finished = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if ready(ignoring: token) || Task.isCancelled {
                    continuation.resume(returning: !Task.isCancelled)
                } else {
                    waiters[id] = Waiter(ignoring: token, continuation: continuation)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
        return finished && !Task.isCancelled && ready(ignoring: token)
    }
}

@MainActor
enum PlaybackRetry {
    case library(() -> Void)
    case inbox(InboxPlaybackAttempt)

    func perform(position: Double, pendingSeek: Double?, ended: Bool, stop: () -> Void) {
        switch self {
        case .library(let retry):
            stop()
            retry()
        case .inbox(let attempt):
            // Unmount now. onDisappear starts shutdown while the retry timer runs.
            attempt.resumePosition = ended ? 0 : pendingSeek ?? position
            attempt.retry()
        }
    }
}

@MainActor @Observable
final class InboxPlaybackAttempt {
    let localTeardown = PlayerTeardown()
    private(set) var id = 0
    private(set) var readyToPlay = false
    private(set) var loadingError: String?
    var resumePosition: Double?

    func retry() {
        readyToPlay = false
        loadingError = nil
        id += 1
    }

    func start(teardown: PlayerTeardown, timeout: Duration = BeachSession.handoffTimeout,
               prepare: () async throws -> Bool) async {
        guard !readyToPlay else { return }
        let attempt = id
        do {
            if attempt > 0 {
                let stopped = await teardown.wait(timeout: timeout)
                guard !Task.isCancelled, attempt == id else { return }
                guard stopped else { throw BeachError(BeachSession.handoffFailure) }
            }
            guard try await prepare(), !Task.isCancelled, attempt == id else { return }
            readyToPlay = true
        } catch {
            if !Task.isCancelled, attempt == id { loadingError = readableError(error) }
        }
    }
}

@MainActor @Observable
final class BeachSession {
    let id = UUID()
    let client: Peach
    let cache: CatalogCache
    let queue: DailyQueue
    let links = PlaybackLinks()
    let videoNamespace: String
    let videos: VideoPipeline
    let viewing: ViewingStore
    @ObservationIgnored private var viewingWrite: Task<Void, Never>?
    @ObservationIgnored private var playerWrites: [EmbyStore.PlayerWrite] = []
    @ObservationIgnored private var dailyProgressWrite: Task<Void, Never>?
    var viewingRevision = 0
    var markerRevision = 0
    var momentRevision = 0
    private(set) var startingMark: ViewingMark?

    var playerMode = PlayerMode.fullScreen
    private(set) var playerID = UUID()
    var playingSourceID: String?
    let playerTeardown = PlayerTeardown()
    nonisolated static let handoffTimeout: Duration = .seconds(8)
    static let handoffFailure = "上一个播放器仍在关闭，请稍后重试。"
    var waitingForPlayerTeardown: Bool { playerTeardown.waiting }
    @ObservationIgnored var closeInboxPlayer: (() -> Void)?
    var playing: Film? {
        didSet {
            // Both stopActivePlayback and direct library selections release the Inbox overlay.
            closeInboxPlayer?()
            closeInboxPlayer = nil
            startingMark = nil
            guard let playing else { return }
            // A second tap on the same film brings its existing player to the front.
            if playing.id != oldValue?.id || (playing.explicitSource == true && playing.sourceKey != playingSourceID) {
                playerID = UUID()
                playingSourceID = playing.selectedSource?.id
            }
            playerMode = .fullScreen
        }
    }

    func registerActivePlayer(_ token: UUID, stopPreview: (@MainActor () -> Void)? = nil) {
        playerTeardown.register(token, stopPreview: stopPreview)
    }

    func unregisterActivePlayer(_ token: UUID) {
        playerTeardown.unregister(token)
    }

    @discardableResult
    func stopActivePlayback(timeout: Duration = BeachSession.handoffTimeout) async -> Bool {
        guard !Task.isCancelled else { return false }
        playing = nil
        return await waitForPlayerTeardown(timeout: timeout)
    }

    // A replacement selected by the library must keep its new playing value.
    func prepareLibraryPlayer(_ id: UUID, timeout: Duration = BeachSession.handoffTimeout) async -> Bool {
        guard !Task.isCancelled, !erased, playerID == id, playing != nil else { return false }
        let ready = await waitForPlayerTeardown(timeout: timeout)
        guard !Task.isCancelled, !erased, playerID == id, playing != nil else { return false }
        guard ready else {
            playing = nil
            notice = Self.handoffFailure
            return false
        }
        return true
    }

    // Only abandon the request on timeout. Never release a renderer on its
    // behalf. Account changes use the unbounded wait until every owner exits.
    func waitForPlayerTeardown() async {
        _ = await waitForPlayerTeardown(timeout: nil)
    }

    func waitForPlayerTeardown(timeout: Duration?, ignoring token: UUID? = nil) async -> Bool {
        await playerTeardown.wait(timeout: timeout, ignoring: token)
    }

    func inboxFilm(for task: InboxTask) async throws -> Film? {
        guard task.isInLibrary, !erased, !Task.isCancelled, let emby = client.emby else { return nil }
        let films = home.map { $0.continuing + $0.recent + $0.recommended } ?? []
        let cached = InboxTask.matchEmbyFilm(in: films, itemId: task.embyItemId,
                                             code: task.embyItemId.isEmpty ? task.lookupCode : "")
        if let cached { return cached }
        let indexed = try await emby.inboxFilm(itemId: task.embyItemId, code: task.lookupCode, home: films)
        guard !erased, !Task.isCancelled else { return nil }
        return indexed
    }

    private struct PosterLookupKey: Hashable {
        let client: UUID
        let task: String
        let code: String
        let updated: Double
    }
    private final class PosterLookup {
        var producer: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<String?, Never>] = [:]
        var itemID: String?
        var expires = Date.distantFuture
    }
    @ObservationIgnored private var posterLookups: [PosterLookupKey: PosterLookup] = [:]

    func inboxPosterItemID(for task: InboxTask, client: InboxClient) async -> String? {
        guard task.isInLibrary, self.client.emby != nil, !erased, !Task.isCancelled else { return nil }
        if !task.embyItemId.isEmpty { return task.embyItemId }
        let key = PosterLookupKey(client: client.id, task: task.id, code: task.lookupCode, updated: task.updatedAt)
        let waiterID = UUID()
        let itemID: String? = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !erased, !Task.isCancelled else { reply.resume(returning: nil); return }
                if let cached = posterLookups[key], cached.expires > Date() {
                    if cached.producer == nil { reply.resume(returning: cached.itemID) }
                    else { cached.waiters[waiterID] = reply }
                    return
                }
                if posterLookups.count >= 256 {
                    posterLookups = posterLookups.filter { $0.value.expires > Date() }
                    if let oldest = posterLookups.min(by: { $0.value.expires < $1.value.expires }),
                       oldest.value.producer == nil { posterLookups[oldest.key] = nil }
                }
                let lookup = PosterLookup()
                lookup.waiters[waiterID] = reply
                posterLookups[key] = lookup
                lookup.producer = Task { @MainActor [weak self, weak lookup] in
                    let current = try? await client.refreshingEmbyID(for: task)
                    guard let self, !self.erased, !Task.isCancelled else { return }
                    var result: String?
                    if let current {
                        if !current.embyItemId.isEmpty { result = current.embyItemId }
                        else { result = try? await self.inboxFilm(for: current)?.selectedSource?.itemID }
                    }
                    guard let lookup, self.posterLookups[key] === lookup else { return }
                    lookup.producer = nil
                    lookup.itemID = result
                    lookup.expires = Date().addingTimeInterval(result == nil ? 15 : 300)
                    let waiters = lookup.waiters.values
                    lookup.waiters.removeAll()
                    waiters.forEach { $0.resume(returning: result) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let lookup = self.posterLookups[key],
                      let reply = lookup.waiters.removeValue(forKey: waiterID) else { return }
                if lookup.waiters.isEmpty {
                    self.posterLookups[key] = nil
                    lookup.producer?.cancel()
                }
                reply.resume(returning: nil)
            }
        }
        guard !erased, !Task.isCancelled else { return nil }
        return itemID
    }

    var editingServer = false
    var home: BeachHome?
    var homeError: String?
    var syncError: String?
    var syncing = false
    var pending = 0
    var conflicts = 0
    var playlists: [BeachPlaylist] = []
    var following: BeachFollowing?
    var revision = 0
    var wallSeed = WallPage.randomSeed()
    var notice: String?
    var personalRevision = 0
    var historyRevision: String { "\(revision)|\(personalRevision)" }
    // The full-screen overlay leaves the history list mounted. Fetch the latest
    // range once it is visible again, including in floating and stowed modes.
    var visibleHistoryRevision: String? {
        if client.emby == nil, playing != nil, playerMode == .fullScreen { return nil }
        return historyRevision
    }

    struct RecommendationChange: Equatable {
        let id: Int
        let hidden: Bool
    }
    var recommendationChange: RecommendationChange? {
        didSet { homeRequest = nil }
    }

    private enum HomeUpdate {
        case refresh, replace, pull, shuffle
        var isRotation: Bool { self == .pull || self == .shuffle }
    }
    private struct HomeRequest {
        let id = UUID()
        let update: HomeUpdate
        var deferred: HomeUpdate?
    }
    @ObservationIgnored private var homeRequest: HomeRequest?
    // A disk snapshot can be visible before this session accepts its first live batch.
    @ObservationIgnored private var committedRecommendationOrder: RecommendationOrder?
    // Never feed pending watched-time deltas back into the queue as server data.
    @ObservationIgnored private var homeSnapshot: BeachHome?

    private func updateHome(_ update: HomeUpdate, perform: (UUID) async -> Void) async {
        guard !erased, !Task.isCancelled else { return }
        // A passive request cannot take ownership from a pull or shuffle. One full
        // refresh also covers any index replacements that arrived during the rotation.
        if homeRequest?.update.isRotation == true, !update.isRotation {
            if homeRequest?.deferred != .refresh { homeRequest?.deferred = update }
            return
        }
        if update == .refresh, homeRequest?.update == .refresh { return }
        var request = HomeRequest(update: update, deferred: homeRequest?.deferred)
        // A shuffle only writes recommendations. Replay the displaced Home load
        // against the committed order so Recent and Continue Watching catch up.
        if update == .shuffle, let active = homeRequest, !active.update.isRotation {
            request.deferred = active.update
        }
        homeRequest = request
        await perform(request.id)
        guard homeRequest?.id == request.id else { return }
        let deferred = homeRequest?.deferred
        homeRequest = nil
        if let deferred { await loadHome(deferred, afterRotation: true) }
    }

    private func currentHomeRequest(_ request: UUID) -> Bool {
        request == homeRequest?.id && !erased && !Task.isCancelled
    }

    func shuffleRecommendations(from order: RecommendationOrder?, excluding previous: Set<Int>) async {
        guard let home, home.recommendationOrder == order, !erased, !Task.isCancelled else { return }
        let next = (order ?? RecommendationOrder()).shuffled(excluding: previous)
        await updateHome(.shuffle) { request in
            await shuffleRecommendations(from: order, to: next, request: request)
        }
    }

    private func shuffleRecommendations(from order: RecommendationOrder?, to next: RecommendationOrder,
                                        request: UUID) async {
        do {
            let page = try await client.recommendations(hidden: false, seed: next.seed, offset: 0, exclude: next.exclude)
            let batch = await queue.prepareRecommendations(page.items)
            guard currentHomeRequest(request), !batch.visible.isEmpty,
                  var updated = self.home, updated.recommendationOrder == order else { return }
            updated.recommendationOrder = next
            updated.recommended = batch.visible
            committedRecommendationOrder = next
            self.home = updated
            await saveRecommendations(batch.snapshot, order: next)
        } catch {
            if currentHomeRequest(request) { notice = readableError(error) }
        }
    }

    private func saveRecommendations(_ films: [Film], order: RecommendationOrder?) async {
        guard var snapshot = client.emby == nil ? homeSnapshot : home else { return }
        snapshot.recommendationOrder = order
        snapshot.recommended = films
        homeSnapshot = snapshot
        if client.emby == nil { await cache.writeRecommendations(snapshot) }
        else { await cache.writeHome(snapshot) }
    }

    private func removeRecommendation(_ id: Int) async {
        home?.recommended.removeAll { $0.id == id }
        guard let snapshot = homeSnapshot else { return }
        await saveRecommendations(snapshot.recommended.filter { $0.id != id }, order: snapshot.recommendationOrder)
    }

    func setHidden(_ hidden: Bool, film: Film) async {
        do {
            try await client.setHidden(hidden, id: film.id)
            guard !erased, !Task.isCancelled else { return }
            recommendationChange = RecommendationChange(id: film.id, hidden: hidden)
            if hidden { await removeRecommendation(film.id) }
            else { await refresh() }
        } catch { if !erased, !Task.isCancelled, !(error is CancellationError) { notice = readableError(error) } }
    }
    private var playlistIDs: [Int: Int] = [:]

    func resolvePlaylistID(_ id: Int) -> Int { playlistIDs[id] ?? id }

    private var states: [Int: FilmState] = [:]
    private var homeStates: [Int: FilmState] = [:]
    // The evictable home cache may disappear while an offline edit is pending.
    @ObservationIgnored private var continuingBeforeEdits: [Film]?
    private var corrections: [Int: Film] = [:]
    private var indexing: Task<Void,Never>?
    var indexingEmby = false
    private var selections: [Int:Film] = [:]
    private var selectionGroups: [String:Int] = [:]
    private(set) var authoritativeItemSources: [String: [BeachSource]] = [:]
    private var selectionRevision = 0
    private var requestingLists = false
    private var syncAgain = false
    private(set) var erased = false

    init(client: Peach, namespace: String, home: BeachHome? = nil) {
        self.client = client
        videoNamespace = namespace
        videos = VideoPipeline(namespace: namespace)
        viewing = ViewingStore(namespace: namespace)
        let catalog = CatalogCache(namespace: namespace)
        self.cache = catalog
        self.queue = DailyQueue(namespace: namespace, cache: catalog)
        self.home = home
        homeSnapshot = home
        committedRecommendationOrder = home?.recommendationOrder
    }

    func start() async {
        guard homeRequest == nil, !erased else { return }
        let start = HomeRequest(update: .replace)
        homeRequest = start
        let request = start.id
        defer { if homeRequest?.id == request { homeRequest = nil } }
        if let home {
            guard await acceptHome(home, request: request, refreshing: false) else { return }
            await synchronize()
        } else {
            if let cached = await cache.readHome() {
                let current = await queue.overlay(cached)
                guard currentHomeRequest(request) else { return }
                homeSnapshot = cached
                home = current
            }
            guard currentHomeRequest(request) else { return }
            await refresh()
        }
        if client.emby != nil {
            try? await loadPlaylists()
        }
    }

    private func acceptHome(_ fresh: BeachHome, request: UUID, refreshing: Bool) async -> Bool {
        let batch = await queue.prepareHome(fresh, recordServerStates: client.emby == nil)
        guard currentHomeRequest(request) else { return false }
        if client.emby == nil {
            // Already-visible history rows may outlive a failed page refresh.
            // Keep server fields separate from equal-version optimistic edits.
            for film in fresh.continuing + fresh.recent + fresh.recommended {
                homeStates[film.id] = homeStates[film.id]?.merging(film.state) ?? film.state
            }
        }
        committedRecommendationOrder = batch.visible.recommendationOrder
        homeSnapshot = batch.snapshot
        home = batch.visible
        if refreshing {
            homeError = nil
            revision += 1
        }
        await cache.writeHome(batch.snapshot)
        return currentHomeRequest(request)
    }

    private func fetchHome(rotateRecommendations: Bool, afterRotation: Bool) async throws -> BeachHome {
        let order: RecommendationOrder
        if !rotateRecommendations, let committedRecommendationOrder {
            order = committedRecommendationOrder
        } else {
            let previous = rotateRecommendations ? Set(home?.recommended.map(\.id) ?? []) : []
            order = (home?.recommendationOrder ?? RecommendationOrder()).shuffled(excluding: previous)
        }
        let keeping = !rotateRecommendations && order == committedRecommendationOrder
        // A deferred update may fetch newer history, but the server just chose this batch.
        let serverBatch = afterRotation && keeping && client.emby == nil ? homeSnapshot?.recommended : nil
        let ids = keeping && client.emby != nil ? home?.recommended.map(\.id) ?? [] : []
        var fresh = try await client.home(order: order, preserving: ids, serverBatch: serverBatch)
        // A transient /recommendations failure can leave only the unseeded legacy shelf.
        if fresh.recommendationOrder == nil, let committedRecommendationOrder, let homeSnapshot {
            fresh.recommendationOrder = committedRecommendationOrder
            fresh.recommended = homeSnapshot.recommended
        }
        return fresh
    }

    func refresh(rotateRecommendations: Bool = false) async {
        await loadHome(rotateRecommendations ? .pull : .refresh)
    }

    func replaceHome() async {
        await loadHome(.replace)
    }

    private func loadHome(_ update: HomeUpdate, afterRotation: Bool = false) async {
        await updateHome(update) { request in
            await refreshHome(request: request, update: update, afterRotation: afterRotation)
        }
    }

    private func refreshHome(request: UUID, update: HomeUpdate, afterRotation: Bool) async {
        let needsFirstPage = home == nil
        if update != .replace, !needsFirstPage { await synchronize(refreshingHome: true) }
        guard currentHomeRequest(request) else { return }
        do {
            let fresh = try await fetchHome(rotateRecommendations: update == .pull, afterRotation: afterRotation)
            guard currentHomeRequest(request), await acceptHome(fresh, request: request, refreshing: true) else { return }
            guard update != .replace else { return }
            if let store = client.emby, indexing == nil {
                indexingEmby = true
                indexing = Task { [weak self] in
                    defer { self?.indexing = nil; self?.indexingEmby = false }
                    DiagnosticLog.shared.record(module: .emby, message: "index start")
                    do {
                        let changed = try await store.refreshIndex(force:false)
                        DiagnosticLog.shared.record(module: .emby, message: "index complete")
                        if changed, let self, !Task.isCancelled {
                            self.selections.removeAll()
                            self.selectionGroups.removeAll()
                            self.corrections.removeAll()
                            self.states.removeAll()
                            await self.replaceHome()
                        }
                    } catch {
                        DiagnosticLog.shared.record(.error, module: .emby, message: "index failed")
                        if !Task.isCancelled && !(error is CancellationError) { self?.homeError = readableError(error) }
                    }
                }
            }
        } catch {
            if update != .replace, currentHomeRequest(request) { homeError = readableError(error) }
        }
        if update != .replace, needsFirstPage { await synchronize() }
    }

    // The same title can be visible in several tabs or a pushed detail view.
    func displayed(_ film: Film) -> Film {
        if client.emby != nil {
            return film.displayingEmby(currentCard(for: film)).applyingItemSources(authoritativeItemSources)
        }
        var item = corrections[film.id] ?? film
        item.state = homeStates[film.id]?.merging(film.state) ?? film.state
        if let state = states[film.id] { item.state = item.state.merging(state) }
        return item
    }

    private func currentCard(for film: Film) -> Film? {
        // A player or source chooser can outlive a split of its original card.
        if film.explicitSource == true {
            guard let source = film.playbackSources.first(where: { $0.id == film.sourceKey }) else { return nil }
            let id = selectionGroups[source.itemID] ?? film.id
            guard let current = corrections[id] ?? selections[id],
                  current.playbackSources.contains(where: { $0.itemID == source.itemID }) else { return nil }
            return current
        }
        let group = film.playbackSources.compactMap { selectionGroups[$0.itemID] }.first
        let id = group ?? film.id
        return corrections[id] ?? selections[id] ?? corrections[film.id] ?? selections[film.id]
    }

    private func recordDiscovery(_ result: (item: String, film: Film)) throws {
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        authoritativeItemSources[result.item] = result.film.playbackSources.filter { $0.itemID == result.item }
    }

    private func rememberSelection(_ film: Film) {
        selectionRevision += 1
        corrections[film.id] = nil
        selections[film.id] = film
        for source in film.playbackSources {
            if let old = selectionGroups.updateValue(film.id, forKey: source.itemID), old != film.id,
               selections[old]?.playbackSources.contains(where: { $0.itemID == source.itemID }) == true {
                selections[old] = nil
                corrections[old] = nil
            }
        }
    }

    func corrected(_ film: Film) async {
        corrections[film.id] = film
        await cache.remember(film)
    }

    func detail(id: Int, pinnedSource: BeachSource? = nil) async throws -> Film {
        if let store = client.emby, let pinnedSource {
            guard !erased, !Task.isCancelled else { throw CancellationError() }
            // Detail metadata is partial. Finish that read before replacing
            // this item's versions with its complete PlaybackInfo response.
            guard let card = await store.card(for: pinnedSource) else {
                throw BeachError("该片源已不在当前媒体库中。")
            }
            _ = try? await store.detailMovie(pinnedSource.itemID, refresh: true)
            let result = try await store.sourceDiscovery(for: card.id, matching: pinnedSource.id)
            try recordDiscovery(result)
            return try await refreshSelection(result.film, from: store)
        }
        let film = try await client.detail(id: id)
        guard let store = client.emby else { return film }
        return try await refreshSelection(film, from: store)
    }

    func playbackFilm(_ film: Film) async throws -> Film {
        guard let store = client.emby else { return film }
        let updated = await store.playbackFilm(film)
        return try await refreshSelection(updated, from: store)
    }

    func sourceChoice(_ source: BeachSource, for film: Film) async throws -> Film {
        guard !erased, !Task.isCancelled, let store = client.emby else { throw CancellationError() }
        let offered = film.applyingItemSources(authoritativeItemSources)
        guard offered.playbackSources.contains(where: { $0.id == source.id }) else {
            throw BeachError("该片源已不在当前媒体库中。")
        }
        return try await refreshSelection(offered.selecting(source), from: store, requiring: source)
    }

    private func refreshSelection(_ film: Film, from store: EmbyStore,
                                  requiring choice: BeachSource? = nil) async throws -> Film {
        // An edit or reconciliation may have completed during the detail request.
        let inContinuing = home?.continuing.contains { $0.id == film.id }
        let (current, continuing) = try await store.selection(for: film, inContinuing: inContinuing)
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        rememberSelection(current)
        if let continuing {
            home?.continuing = continuing
        } else if let index = home?.continuing.firstIndex(where: { $0.id == film.id }) {
            home?.continuing[index] = current
        }
        // A sheet can survive a regroup or a version removal. Only the current
        // card can authorize a tap, including versions added by discoverSources.
        if let choice {
            let offered = current.applyingItemSources(authoritativeItemSources)
            guard current.playbackSources.contains(where: { $0.id == choice.id }),
                  let source = offered.playbackSources.first(where: { $0.id == choice.id }) else {
                throw BeachError("该片源已不在当前媒体库中。")
            }
            return offered.selecting(source)
        }
        let refreshed = film.displayingEmby(current).applyingItemSources(authoritativeItemSources)
        if film.explicitSource == true, !refreshed.playbackSources.contains(where: { $0.id == film.sourceKey }) {
            throw BeachError("该片源已不在当前媒体库中。")
        }
        return refreshed
    }

    func edit(_ change: DailyEdit, for film: Film, startingSource: BeachSource? = nil,
              playbackReport: EmbyPlaybackReport? = nil) async {
        guard !erased else { return }
        do {
            if let store = client.emby {
                let current = displayed(film)
                let edited = try await store.apply(change, film: current, playbackReport: playbackReport,
                                                   startingSource: startingSource)
                guard !erased else { return }
                rememberSelection(edited)
                if change.field == "progress" { updateContinuing(edited) }
                if case .feedback = change {
                    let hidden = edited.state.feedback == "dislike"
                    recommendationChange = RecommendationChange(id: edited.id, hidden: hidden)
                    if hidden { await removeRecommendation(edited.id) }
                }
                personalRevision += 1
                if case .progress = change {
                    // NowPlaying orders local samples independently of network responses.
                    Task { await synchronize() }
                } else {
                    await synchronize()
                }
                return
            }
            let edited = try await queue.enqueue(change, for: displayed(film))
            guard !erased else { return }
            states[film.id] = edited.state
            if change.field == "progress" { updateContinuing(edited) }
            await synchronize()
            if case .feedback = change {
                let hidden = displayed(edited).state.feedback == "dislike"
                recommendationChange = RecommendationChange(id: film.id, hidden: hidden)
                if hidden { await removeRecommendation(film.id) }
            }
        } catch { if !erased, !Task.isCancelled { notice = readableError(error) } }
    }

    private func updateContinuing(_ film: Film) {
        guard var current = home else { return }
        if client.emby == nil, continuingBeforeEdits == nil {
            continuingBeforeEdits = current.continuing
        }
        current.continuing.removeAll { $0.id == film.id }
        if film.state.resume != nil { current.continuing.insert(film, at: 0) }
        home = current
    }

    func synchronize(refreshingHome: Bool = false) async {
        guard !erased else { return }
        guard !syncing else { syncAgain = true; return }
        syncing = true
        defer { syncing = false }
        repeat {
            syncAgain = false
            pending = await queue.count
            if let store = client.emby {
                var count = 0
                do {
                    let before = await store.pendingCount
                    try await store.flush(counting: &count)
                    guard !erased, !Task.isCancelled else { return }
                    if before > 0 { syncError = nil }
                } catch {
                    DiagnosticLog.shared.record(.error, module: .sync, message: "Emby sync failed")
                    if !erased, !Task.isCancelled, !(error is CancellationError) {
                        syncError = readableError(error)
                    }
                }
                guard !erased, !Task.isCancelled else { return }
                conflicts += count
                let changed = await store.takeReconciledFilms()
                guard !erased, !Task.isCancelled else { return }
                if !changed.isEmpty {
                    for film in changed { rememberSelection(film) }
                    // The calling refresh already owns a request and will fetch Home next.
                    if !refreshingHome { await replaceHome() }
                }
                guard !erased, !Task.isCancelled else { return }
                pending += await store.pendingCount
                if await queue.count == 0 { continue }
            }
            guard !erased, !Task.isCancelled else { return }
            guard pending > 0 else { syncError = nil; continue }
            do {
                let result = try await queue.sync(using: client)
                // Only the visible list was changed optimistically. Recover
                // conflicted cards at their confirmed positions, even after a clear.
                let saved = result.progressConflicts.isEmpty ? nil : await cache.readHome()
                guard !erased, !Task.isCancelled else { return }
                playlistIDs.merge(result.playlistIDs) { _, new in new }
                personalRevision += 1
                pending = result.pending + (await client.emby?.pendingCount ?? 0)
                conflicts += result.conflicts
                // These rows can later be saved with a recommendation change.
                // Keep the server snapshot free of optimistic watched-time deltas.
                if var current = home, !result.confirmedStates.isEmpty {
                    func applyingReceipt(_ film: Film) -> Film {
                        guard let state = result.confirmedStates[film.id] else { return film }
                        var updated = film
                        updated.state = film.state.merging(state)
                        return updated
                    }
                    current.recent = current.recent.map(applyingReceipt)
                    current.recommended = current.recommended.map(applyingReceipt)
                    home = current
                    if var snapshot = homeSnapshot {
                        snapshot.recent = snapshot.recent.map(applyingReceipt)
                        snapshot.recommended = snapshot.recommended.map(applyingReceipt)
                        snapshot.continuing = snapshot.continuing.map(applyingReceipt).filter { $0.state.resume != nil }
                        homeSnapshot = snapshot
                    }
                }
                for (id, state) in result.states {
                    states[id] = state
                    if let film = home?.continuing.first(where: { $0.id == id }) {
                        let updated = displayed(film)
                        home?.updateContinuing(updated, promote: false)
                    }
                }
                if !result.progressConflicts.isEmpty, var current = home,
                   let originals = saved?.continuing ?? continuingBeforeEdits {
                    for (index, film) in originals.enumerated() where result.progressConflicts.contains(film.id) {
                        let restored = displayed(film)
                        guard restored.state.resume != nil, restored.state.pendingPlayback == nil else { continue }
                        current.continuing.removeAll { $0.id == film.id }
                        current.continuing.insert(restored, at: min(index, current.continuing.count))
                    }
                    home = current
                }
                if !result.hasPendingProgress { continuingBeforeEdits = nil }
                let refreshedPlaylists = await queue.playlists()
                guard !erased, !Task.isCancelled else { return }
                playlists = refreshedPlaylists
                syncError = result.errorMessage
            } catch {
                DiagnosticLog.shared.record(.error, module: .sync, message: "sync failed")
                guard !erased, !Task.isCancelled else { return }
                pending = await queue.count
                if !erased, !Task.isCancelled, !(error is CancellationError) {
                    syncError = readableError(error)
                }
            }
        } while syncAgain && !erased && !Task.isCancelled
    }

    func loadPlaylists() async throws {
        guard !requestingLists else { return }
        requestingLists = true
        defer { requestingLists = false }
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        let cached = await queue.playlists()
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        playlists = cached
        let fresh = try await queue.refreshPlaylists(using: client)
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        playlists = fresh
    }

    func save(_ playlist: BeachPlaylist, delete: Bool = false) async throws {
        let fresh = try await queue.savePlaylist(playlist, delete: delete)
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        playlists = fresh
        Task { [weak self] in
            guard let self, !self.erased else { return }
            await self.synchronize()
        }
    }

    func refreshFollows() async throws {
        let fresh = try await client.following()
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        following = fresh
    }

    func toggleFollow(_ kind: String, _ name: String) async throws {
        guard let following else { return }
        let followed = following.items.contains { $0.kind == kind && $0.name == name }
        try await client.follow(kind: kind, name: name, following: !followed)
        guard !erased, !Task.isCancelled else { throw CancellationError() }
        try await refreshFollows()
    }

    func queueProgress(_ film: Film, start: BeachSource?, report: EmbyPlaybackReport?, id: UUID,
                       position: Double, duration: Double, watched: Double, seeks: Int,
                       after previous: Task<Void, Never>?, openingVersion: Int? = nil,
                       openingPendingPlayback: UUID? = nil) -> Task<Void, Never> {
        guard !erased else { return previous ?? Task {} }
        let change = DailyEdit.progress(position: position, duration: duration, session: id,
                                        watched: watched, seeks: seeks)
        guard client.emby != nil else {
            // Only local writes are ordered here. A slow sync must not hold up sign-out.
            let prior = dailyProgressWrite
            let write = Task {
                await prior?.value
                do {
                    let edited = try await queue.enqueue(change, for: displayed(film),
                                                         openingVersion: openingVersion ?? film.state.versions.progress,
                                                         openingPendingPlayback: openingPendingPlayback)
                    guard !erased else { return }
                    states[film.id] = edited.state
                    if edited.state.pendingPlayback == id { updateContinuing(edited) }
                    Task { await synchronize() }
                } catch { if !erased { notice = readableError(error) } }
            }
            dailyProgressWrite = write
            return write
        }
        return queuePlayerWrite(.progress(change, film, start, report), after: previous)
    }

    func queueStop(_ source: BeachSource, position: Double, report: EmbyPlaybackReport?,
                   after previous: Task<Void, Never>?) -> Task<Void, Never> {
        queuePlayerWrite(.stop(source, position, report), after: previous)
    }

    private func queuePlayerWrite(_ event: EmbyStore.PlayerWrite.Event,
                                  after previous: Task<Void, Never>?) -> Task<Void, Never> {
        guard !erased, let store = client.emby else { return previous ?? Task {} }
        let write = EmbyStore.PlayerWrite(event)
        playerWrites.append(write)
        return Task {
            await previous?.value
            guard !erased else { return }
            defer { playerWrites.removeAll { $0 === write } }
            do {
                let (current, stop) = try await store.writePlayerEvent(write)
                guard !erased else { return }
                if let current {
                    rememberSelection(current)
                    updateContinuing(current)
                }
                if let stop {
                    Task { if await stop.value { await synchronize() } }
                } else if case .progress = event {
                    personalRevision += 1
                    Task { await synchronize() }
                }
            } catch { if !erased { notice = readableError(error) } }
        }
    }

    func recordViewing(for film: Film, hours: [Date: Double]) {
        guard !erased, !hours.isEmpty else { return }
        // Register each interval before returning to the player. Logout drains the chain.
        let previous = viewingWrite
        viewingWrite = Task { [id = film.id, title = film.title, tags = film.tags] in
            await previous?.value
            do {
                try await viewing.record(filmID: id, title: title, tags: tags, hours: hours)
                if !erased { viewingRevision += 1 }
            } catch is CancellationError {} catch {
                if !erased { notice = "观影统计保存失败。" }
            }
        }
    }

    func retire() {
        erased = true
        authoritativeItemSources.removeAll()
        for lookup in posterLookups.values {
            lookup.producer?.cancel()
            lookup.waiters.values.forEach { $0.resume(returning: nil) }
            lookup.waiters.removeAll()
        }
        posterLookups.removeAll()
        continuingBeforeEdits = nil
        indexing?.cancel()
        playing = nil
    }

    func disconnect() async {
        authoritativeItemSources.removeAll()
        await client.emby?.invalidate(saving: playerWrites)
        playerWrites.removeAll()
        await links.invalidate()
        await viewingWrite?.value
        viewingWrite = nil
        await viewing.invalidate()
        await dailyProgressWrite?.value
        dailyProgressWrite = nil
        await queue.invalidate()
        await cache.invalidate()
        await videos.invalidate()
    }

    func erase() async {
        retire()
        playerWrites.removeAll()
        await links.invalidate()
        await videos.invalidate()
        await viewing.invalidate()
        try? await VideoDisk.shared.clear(namespace: videoNamespace)
        UserDefaults.standard.removeObject(forKey: VideoPreferences.librariesKey(namespace: videoNamespace))
        HomeLayout.remove(namespace: videoNamespace)
        await dailyProgressWrite?.value
        dailyProgressWrite = nil
        await queue.clear()
        await cache.clear()
    }

    func playMark(_ mark: ViewingMark) async throws {
        var film = try await client.item(id: mark.filmID)
        if let store = client.emby, !film.playbackSources.contains(where: { $0.id == mark.sourceID }) {
            film = try await store.discoverSources(for: mark.filmID, matching: mark.sourceID)
        }
        guard let source = film.playbackSources.first(where: { $0.id == mark.sourceID }) else {
            throw BeachError("该标记的片源已不在当前媒体库中。")
        }
        try Task.checkCancellation()
        guard !erased else { throw CancellationError() }
        playing = film.selecting(source)
        startingMark = mark
        playerID = UUID()
    }

    func marksChanged() {
        markerRevision += 1
        viewingRevision += 1
    }

    func reindex() async {
        guard client.emby != nil else { return }
        indexing?.cancel()
        await indexing?.value
        indexing = nil
        homeRequest = nil
        home = nil
        homeSnapshot = nil
        states.removeAll()
        corrections.removeAll()
        selections.removeAll()
        selectionGroups.removeAll()
        authoritativeItemSources.removeAll()
        await links.clear()
        await cache.clear()
        await refresh()
        await indexing?.value
        try? await loadPlaylists()
        try? await refreshFollows()
    }

    func discoverSources(for id: Int) async throws {
        guard !erased, let store = client.emby else { throw CancellationError() }
        let result = try await store.sourceDiscovery(for: id)
        try recordDiscovery(result)
        rememberSelection(result.film)
    }

    // A source sheet can outlive a catalog regroup. Resolve its current card
    // before asking Emby for versions so a late lookup does not target the
    // retired card ID.
    func discoverSources(for film: Film) async throws {
        let current = displayed(film)
        let requestRevision = selectionRevision
        guard !erased, let store = client.emby else { throw CancellationError() }
        let result = try await store.sourceDiscovery(for: current.id, matching: current.selectedSource?.id)
        guard !erased, !Task.isCancelled, requestRevision == selectionRevision,
              displayed(film).id == current.id else { throw CancellationError() }
        try recordDiscovery(result)
        rememberSelection(result.film)
    }

    func setSource(_ source: BeachSource, for film: Film) async {
        guard !erased, let store = client.emby else { return }
        if var item = try? await store.choose(source, for: film), !erased {
            item.sourceKey = source.id
            item.state = item.sourceStates?[source.id] ?? item.state
            rememberSelection(item)
        }
    }

    func stopSource(_ source: BeachSource, for film: Film, position: Double,
                    playbackReport: EmbyPlaybackReport? = nil) async {
        await queueStop(source, position: position, report: playbackReport, after: nil).value
    }
}
