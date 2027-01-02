import Foundation
import Observation
#if canImport(CryptoKit)
import CryptoKit
#endif

extension EmbyUserData {
    // A last-played timestamp alone is not evidence of playback.
    var hasHistory: Bool { played || position > 0 }
    var historyDate: String? { hasHistory ? lastPlayed : nil }
    var hasOnlyPlaybackDate: Bool { !hasHistory && !(lastPlayed ?? "").isEmpty }
    // A clear removes the date and explicitly resets the count. Missing
    // playback fields in a partial response cannot erase a known resume.
    var clearsPlayback: Bool {
        !hasHistory && (lastPlayed ?? "").isEmpty && playCount == 0 && playCountMissing != true
    }

    func matchesPosition(_ seconds: Double) -> Bool {
        // The reporting tolerance must never hide a reset to zero.
        (position == 0) == (seconds == 0) && abs(position - seconds) < 2
    }

    fileprivate var positionTicks: Double { (position * 10_000_000).rounded() }

    // A stopped player no longer advances. Only an exact tick and Played
    // match can explain its position, even if Emby assigned a different date.
    func matchesStop(_ other: EmbyUserData) -> Bool {
        played == other.played && positionTicks == other.positionTicks
    }
}

func beachDigest(_ text: String) -> String {
    #if canImport(CryptoKit)
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    #else
    // Linux fixture tests don't talk to the iOS backup service.
    String(repeating: String(format: "%016llx", UInt64(beachID(text))), count: 4)
    #endif
}

func beachID(_ key: String) -> Int {
    let hash = key.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
    return Int(hash & 0x000f_ffff_ffff_ffff) + 1
}

struct EmbyPreference: Codable, Equatable {
    var rating = 0
    var later = false
    var reason = ""
    var disliked = false
    var hidden = false
    var watched = 0.0
    var last: String?
    var title: String?
    var tags: [String]?
    var code: String?
}

struct EmbyPersonal: Codable, Equatable {
    var films: [Int: EmbyPreference] = [:]
    var lists: [BeachPlaylist] = []
    var smartLists: [SmartPlaylist]?
    var follows: [BeachFollow] = []
    var imported = false
}

struct SourceEdit: Codable {
    let item: String
    let source: String
    let field: String
    var before: EmbyUserData
    var target: EmbyUserData
    var playback: EmbyPlaybackReport?
    // A replaced stop may have reached Emby even when we lost its response.
    var previousStop: EmbyUserData?
    // The stop request returned successfully, but its follow-up verification
    // may have been cancelled before the edit was acknowledged locally.
    var stopDelivered: Bool?
    // A cancelled catalog pass or a cleared index can lose a seek that
    // already superseded this stop. Keep it only until the retry settles.
    var stopConflict: EmbyUserData?
    // Playing and Progress can both be plausible server positions until
    // the first progress update or stop is acknowledged.
    var previousStart: EmbyUserData?
    var previousProgress: EmbyUserData?
    // A handoff can end offline before verification. The stop in 'before'
    // was acknowledged locally but Emby may have assigned its own date.
    var followsConfirmedStop: Bool?
    var nonce = UUID()
}

struct EmbyLocal: Codable {
    var selected: [EmbyLibrary]?
    var personal = EmbyPersonal()
    var pending: [SourceEdit] = []
    var base = EmbyPersonal()
    var version = 0

    // A history edit supersedes earlier stops and seen toggles for its item.
    // Later viewing and independent favorites remain valid.
    mutating func discardSupersededPlaybackEdits() {
        var history = [String: Int]()
        var obsolete = Set<UUID>()
        for index in pending.indices.reversed() {
            let edit = pending[index]
            if edit.field == "history" {
                history[edit.item] = index
            } else if edit.field == "progress" || edit.field == "played", let target = history[edit.item] {
                pending[target].before = edit.before
                obsolete.insert(edit.nonce)
            }
        }
        if !obsolete.isEmpty { pending.removeAll { obsolete.contains($0.nonce) } }
    }
}

struct IndexedMovie: Codable {
    var library: EmbyLibrary
    var movie: EmbyMovie

    // An item detail response does not establish membership in a selected library.
    var playbackOnly: Bool { library.id.isEmpty }

    var key: String {
        if EmbyStore.isPart(movie) { return "item:" + movie.id }
        let ids = movie.providerIDs
        for kind in ["imdb","tmdb","javdb","javbus","dmm","fanza"] {
            if let value = ids.first(where: { $0.key.lowercased() == kind })?.value,
               !value.isEmpty, !["0","-1","unknown"].contains(value.lowercased()) {
                return kind + ":" + value.lowercased()
            }
        }
        if let code = EmbyStore.code(movie) { return "catalog:" + code }
        // Emby's presentation key can be derived from a title. Do not merge on title.
        return "item:" + movie.id
    }

    var versions: [BeachSource] {
        let rows = movie.sources.isEmpty ? [EmbySource(id: movie.id)] : movie.sources
        return rows.map { source in
            let path = source.path ?? movie.path ?? ""
            let label = (source.name ?? "").contains("://") ? "" : (source.name ?? "")
            let strm = path.lowercased().hasSuffix(".strm") || movie.path?.lowercased().hasSuffix(".strm") == true
                || source.isRemote || source.container?.lowercased() == "strm"
            return BeachSource(id: movie.id + ":" + source.id, library: library.name, itemID: movie.id,
                mediaID: source.id, name: label, width: source.width ?? movie.width, height: source.height ?? movie.height,
                duration: source.duration ?? movie.duration,
                ltx: [library.name, path, label].contains { $0.localizedCaseInsensitiveContains("ltx") },
                strm: strm, bitrate: source.bitrate, libraryID: library.id)
        }
    }
}

actor EmbyStore {
    nonisolated let account: EmbyAccount
    nonisolated let namespace: String
    let api: EmbyClient
    let root: URL
    var local: EmbyLocal
    var groups: [Int: [IndexedMovie]] = [:]
    var cards: [Int: Film] = [:]
    private(set) var historyDates: [Int: (raw: String, order: String)] = [:]
    // Cache IDs only. Favorites, sources and resume positions always come from cards.
    var historyOrder: [Int]?
    private let utcSeconds = ISO8601DateFormatter()

    // Compare UTC whole seconds plus the original decimal digits. Converting
    // the fraction through Date rounds distinct Emby ticks to the same value.
    func playbackOrder(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "" }
        // Keep unzoned or incomplete input distinct from an explicit UTC stamp.
        guard value.utf8.count >= 20 else { return "!" + value }
        let utc = value.hasSuffix("Z")
        let suffix = utc ? 1 : 6
        guard value.count >= 19 + suffix else { return "!" + value }
        var body = value.dropLast(suffix)
        if body.count > 19 {
            let fraction = body.dropFirst(19)
            guard fraction.first == ".", fraction.count > 1,
                  fraction.dropFirst().utf8.allSatisfy({ (48...57).contains($0) }) else { return "!" + value }
            while body.last == "0" { body.removeLast() }
            if body.last == "." { body.removeLast() }
        }
        if utc { return String(body) }
        let stamp = String(body.prefix(19)) + value.suffix(suffix)
        guard let date = utcSeconds.date(from: stamp) else { return "!" + value }
        return String(utcSeconds.string(from: date).dropLast()) + body.dropFirst(19)
    }
    var ordered: [Int] = []
    var details: [String: EmbyMovie] = [:]
    // A retry can echo the original stop at the exact same instant. Keep
    // only its comparison fields for this login, outside the index and queue.
    private struct ClearedPlayback {
        let date: String
        let ticks: Double
        let played: Bool

        init?(_ user: EmbyUserData?) {
            guard let user, let date = user.historyDate else { return nil }
            self.date = date
            ticks = user.positionTicks
            played = user.played
        }
    }
    private var clearedPlayback: [String: ClearedPlayback] = [:]

    // A seek can share the cleared stop's timestamp. Until that instant
    // changes, independent reads can still echo the original position.
    private func pendingClear(_ previous: ClearedPlayback?, after user: EmbyUserData) -> ClearedPlayback? {
        guard let previous, let date = user.historyDate,
              playbackOrder(date) == playbackOrder(previous.date),
              validPlaybackDate(date), validPlaybackDate(previous.date),
              user.positionTicks != previous.ticks || user.played != previous.played else { return nil }
        return previous
    }

    func rememberClear(_ user: EmbyUserData, item: String) {
        if user.hasHistory {
            clearedPlayback[item] = pendingClear(clearedPlayback[item], after: user)
        } else if !user.hasOnlyPlaybackDate, let previous = ClearedPlayback(indexedUser(item)) {
            clearedPlayback[item] = previous
        }
    }

    func isStaleAfterClear(_ user: EmbyUserData, item: String) -> Bool {
        guard let previous = clearedPlayback[item] else { return false }
        return isStaleAfterClear(user, since: previous)
    }

    private func isStaleAfterClear(_ user: EmbyUserData, since previous: ClearedPlayback) -> Bool {
        guard let date = user.historyDate else { return false }
        if hasOlderPlaybackDate(user, than: previous.date) { return true }
        return user.positionTicks == previous.ticks && user.played == previous.played &&
            playbackOrder(date) == playbackOrder(previous.date) &&
            validPlaybackDate(date) && validPlaybackDate(previous.date)
    }

    private func afterClear(_ user: EmbyUserData, since previous: ClearedPlayback) -> EmbyUserData {
        user.hasHistory && !isStaleAfterClear(user, since: previous) ? user : EmbyUserData(favorite: user.favorite)
    }
    // Only track items changed while a detail or catalog request is in flight.
    struct UserChanges {
        var favorite = false
        var playback = false

        init(_ user: EmbyUserData, replacing previous: EmbyUserData, field: String?) {
            favorite = field == "favorite" || previous.favorite != user.favorite
            var oldPlayback = previous
            oldPlayback.favorite = user.favorite
            playback = (field != nil && field != "favorite") || oldPlayback != user
        }

        mutating func include(_ newer: UserChanges) {
            favorite = favorite || newer.favorite
            playback = playback || newer.playback
        }
    }
    private var indexChanges: [String: UserChanges]?
    struct DetailReads {
        var pending = 0
        var issued = 0
        var applied = 0
        var favoriteThrough = 0
        var playbackThrough = 0

        mutating func record(_ changes: UserChanges) {
            if changes.favorite { favoriteThrough = issued }
            if changes.playback { playbackThrough = issued }
        }
    }
    var detailReads: [String: DetailReads] = [:]
    // Only the newest read accepts additional consumers. An explicit refresh
    // can supersede an older read without dropping its existing waiters.
    final class MediaLookup<Value: Sendable> {
        let epoch: Int
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]

        init(epoch: Int) { self.epoch = epoch }
    }
    var movieLookups: [String: MediaLookup<EmbyMovie>] = [:]
    var sourceLookups: [String: (filmID: Int, lookup: MediaLookup<Film>)] = [:]

    func recordUserChanges(_ user: EmbyUserData, item: String, field: String?, fromDetail: Bool) {
        guard indexChanges != nil || (!fromDetail && detailReads[item] != nil),
              let previous = indexedUser(item) else { return }
        let changes = UserChanges(user, replacing: previous, field: field)
        guard changes.favorite || changes.playback else { return }
        if !fromDetail { detailReads[item]?.record(changes) }
        indexChanges?[item, default: changes].include(changes)
    }
    var extras: [Int: (FilmExtras, String?)] = [:]
    var checkins: [String: EmbyPlaybackReport] = [:]
    struct QueuedStart {
        let playback: EmbyPlaybackReport
        let position: Double
        let paused: Bool
        let sample: EmbyUserData?
        var confirmedStop = false
    }
    var queuedStarts: [String: QueuedStart] = [:]
    var finishedCheckins: [String: Set<String>] = [:]
    var unconfirmedCheckins = Set<String>()
    var conflictedCheckins = Set<String>()
    // Each media version has a separate server report. A single player can
    // switch versions (or leave and return to an item) within one viewing.
    struct ViewedItem {
        var report: EmbyPlaybackReport
        var stopped: EmbyUserData?
        var verifyStop = false
        var interrupted = false
    }
    var viewingID: UUID?
    var viewingItems: [String: ViewedItem] = [:]

    func registerViewing(_ id: UUID, item: String, report: EmbyPlaybackReport) {
        if id != viewingID {
            viewingID = id
            viewingItems.removeAll()
        }
        if viewingItems[item]?.interrupted == true {
            // The old stop can still echo in a late detail after the new route starts.
            viewingItems[item]?.report = report
        } else if viewingItems[item]?.report != report {
            viewingItems[item] = ViewedItem(report: report)
        }
    }

    func finishViewing(_ id: UUID) {
        guard id == viewingID else { return }
        viewingID = nil
        viewingItems.removeAll()
    }

    func interruptViewing(item: String, report: EmbyPlaybackReport?) {
        guard let report, viewingItems[item]?.report == report else { return }
        viewingItems[item]?.interrupted = true
    }

    func interrupted(item: String, report: EmbyPlaybackReport?) -> Bool {
        guard let viewing = viewingItems[item], viewing.report == report else { return false }
        return viewing.interrupted
    }

    var reconciledFilmIDs = Set<Int>()
    // Keep the last different playback observed during a report, even if a
    // second detail or index page returns the original value before the ack.
    struct ReportRead {
        let item: String
        let initial: EmbyUserData
        var changed: EmbyUserData?
        var needsVerification = false
    }
    var reportReads: [UUID: ReportRead] = [:]
    // Between reports the index can change independently of the player.
    // Compare only position and Played. Emby can stamp its own date and count.
    struct ConfirmedPlayback {
        let item: String
        let user: EmbyUserData
        var startPosition: Double?

        func matches(_ other: EmbyUserData) -> Bool {
            other.played == user.played && (other.matchesPosition(user.position) ||
                startPosition.map { other.matchesPosition($0) } == true)
        }
    }
    var confirmedCheckins: [String: ConfirmedPlayback] = [:]

    // A catalog page can cover hundreds of items. Index outstanding stops
    // once per batch, after the await that may have changed the queue.
    private var pendingStops: [String: SourceEdit] {
        var stops = [String: SourceEdit]()
        for edit in local.pending where edit.field == "progress" && edit.previousStop != nil {
            stops[edit.item] = edit
        }
        return stops
    }

    func preservePlayback(_ user: EmbyUserData, item: String, current: EmbyUserData,
                          explicitZero: Bool = false, catalogStops: [String: SourceEdit]? = nil) -> EmbyUserData {
        if current.confirmedZero == true, !user.clearsPlayback,
           !user.hasHistory || hasOlderPlaybackDate(user, than: current) {
            var saved = current
            saved.favorite = user.favorite
            return saved
        }
        if let previous = clearedPlayback[item] {
            if !current.hasHistory { return afterClear(user, since: previous) }
            if isStaleAfterClear(user, since: previous) {
                var saved = current
                saved.favorite = user.favorite
                return saved
            }
        }
        // A preview and another device seeking to zero can look identical.
        // Keep the known resume on screen, but verify before the next write.
        if !user.hasHistory, !user.clearsPlayback, current.hasHistory {
            // An explicit reset during a report or between versions must
            // interrupt the old player even when the detail omits the count.
            if explicitZero, !user.hasOnlyPlaybackDate,
               viewingItems[item]?.stopped != nil || reportReads.values.contains(where: { $0.item == item }) {
                return user
            }
            if user.hasOnlyPlaybackDate, playbackOrder(user.lastPlayed) > playbackOrder(current.lastPlayed) {
                if viewingItems[item]?.stopped != nil {
                    viewingItems[item]?.verifyStop = true
                }
                for (key, baseline) in confirmedCheckins where baseline.item == item {
                    unconfirmedCheckins.insert(key)
                }
                for (key, read) in reportReads where read.item == item {
                    reportReads[key]?.needsVerification = true
                }
            }
            var saved = current
            saved.favorite = user.favorite
            return saved
        }
        // A second detail can echo the original position before a failed
        // rewind is retried. Keep the conflict available across a restart.
        if user.hasHistory, current.hasHistory, !user.matchesStop(current),
           let pending = (catalogStops ?? pendingStops)[item],
           let stop = pending.previousStop, stop.position == 0, user.matchesStop(pending.before),
           conflictsWithReport(current, baseline: pending.before, report: stop) {
            return preservingConflict(user, observed: current, baseline: pending.before, report: stop)
        }
        // A stale detail response can echo the old player's position after
        // another device has already displaced it. Still accept its favorite.
        if let viewing = viewingItems[item], viewing.interrupted, let stop = viewing.stopped,
           stop.matchesStop(user), !stop.matchesStop(current),
           playbackOrder(user.historyDate) <= playbackOrder(current.historyDate) {
            var saved = current
            saved.favorite = user.favorite
            return saved
        }
        for (key, baseline) in confirmedCheckins where baseline.item == item {
            let incomingDate = playbackOrder(user.historyDate)
            let currentDate = playbackOrder(current.historyDate)
            let older = !incomingDate.isEmpty && incomingDate < currentDate
            let echo = conflictedCheckins.contains(key) && baseline.matches(user) && !baseline.matches(current)
                && incomingDate <= max(currentDate, playbackOrder(baseline.user.historyDate))
            if older || echo {
                var saved = current
                saved.favorite = user.favorite
                return saved
            }
        }
        return user
    }

    private func rememberStopConflict(_ user: EmbyUserData, edit: SourceEdit) {
        guard let stop = edit.previousStop, stop.position == 0,
              (user.clearsPlayback && (edit.before.hasHistory || edit.stopConflict != nil)) ||
              (user.hasHistory && conflictsWithReport(user, baseline: edit.before, report: stop)),
              !hasOlderPlaybackDate(user, than: edit.stopConflict ?? edit.before) else { return }
        // A partial catalog must never supply the favorite on retry.
        var observed = user
        observed.favorite = false
        guard observed != edit.stopConflict,
              let index = local.pending.firstIndex(where: { $0.nonce == edit.nonce }) else { return }
        local.pending[index].stopConflict = observed
        try? saveLocal()
    }

    func observePlayback(_ user: EmbyUserData, item: String, catalogStops: [String: SourceEdit]? = nil) {
        if let edit = (catalogStops ?? pendingStops)[item] { rememberStopConflict(user, edit: edit) }
        var inFlight = false
        for (key, read) in reportReads where read.item == item {
            inFlight = true
            if UserChanges(user, replacing: read.initial, field: nil).playback {
                reportReads[key]?.changed = user
            }
        }
        guard !inFlight else { return }
        // During a handoff no report is active between the old stop's
        // acknowledgement and the next version's first qualified sample.
        if let stop = viewingItems[item]?.stopped, !stop.matchesStop(user) {
            viewingItems[item]?.interrupted = true
        }
        for (key, baseline) in confirmedCheckins where baseline.item == item {
            guard let playback = checkins[key], !unconfirmedCheckins.contains(key),
                  !baseline.matches(user), conflictedCheckins.insert(key).inserted else { continue }
            interruptViewing(item: item, report: playback)
            if let index = local.pending.firstIndex(where: {
                $0.item == item && $0.field == "progress" && $0.playback == playback
            }) {
                local.pending.remove(at: index)
                try? saveLocal()
                if let id = itemGroups[item] { project(id) }
            }
            if let id = itemGroups[item] { reconciledFilmIDs.insert(id) }
        }
    }

    // A conflicting start or progress invalidates a stop waiting behind it.
    var starting: [String: (playback: EmbyPlaybackReport, task: Task<Bool, Error>)] = [:]
    var progressReport: (playback: EmbyPlaybackReport, task: Task<Bool, Error>)?
    var stopping: [UUID: (item: String, task: Task<Void, Error>)] = [:]
    var cancelMediaRequests: [UUID: (isolated EmbyStore) -> Void] = [:]
    var searchText: [Int: String] = [:]
    var dailyRecommendationSeed: Int?
    // Keep only the displayed page per slot. The index owns the live cards and eligibility.
    struct RecommendationShelf {
        let row: HomeLayout.Row
        let order: RecommendationOrder
        let randomHero: Bool
        let ids: [Int]
    }
    var recommendationShelves: [HomeLayout.Slot: RecommendationShelf] = [:]
    var ranking: (seed: Int, hidden: Bool, related: Int?, follows: [BeachFollow], exclude: Set<Int>, preserved: [Int],
                  rows: [(Int,String)])?
    private var reconciled: Date?
    var reviews: [String:(Int,String?)] = [:]
    var generation = 0 {
        didSet { indexChanges = nil }
    }
    var missingIndex = true
    var lastIndex: Date?
    var activeSync = false
    var erased = false
    // SwiftUI must see an index replacement even before the next Home request completes.
    // The store is the only writer. Views can read the revision synchronously.
    @Observable fileprivate final class IndexRevision: @unchecked Sendable {
        private let lock = NSLock()
        @ObservationIgnored private var count = 0

        var value: Int {
            get {
                access(keyPath: \.value)
                return lock.withLock { count }
            }
            set {
                withMutation(keyPath: \.value) { lock.withLock { count = newValue } }
            }
        }
    }

    private nonisolated let observedIndex = IndexRevision()
    nonisolated var currentIndexRevision: Int { observedIndex.value }
    var indexRevision: Int {
        get { currentIndexRevision }
        set { observedIndex.value = newValue }
    }

    init(account: EmbyAccount, helper: Connection? = nil, api: EmbyClient? = nil, directory: URL? = nil) {
        self.account = account
        self.api = api ?? EmbyClient(account: account)
        let name = beachDigest(account.serverID + "\u{0}" + account.userID)
        namespace = name
        let parent = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = parent.appendingPathComponent("BeachEmby").appendingPathComponent(name)
        let file = root.appendingPathComponent("account.json")
        if let bytes = try? Data(contentsOf: file), let value = try? JSONDecoder().decode(EmbyLocal.self, from: bytes) {
            local = value
            local.discardSupersededPlaybackEdits()
        } else { local = EmbyLocal() }
    }

    func save<T: Encodable>(_ value: T, _ name: String) throws {
        guard !erased else { throw CancellationError() }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(value)
        try bytes.write(to: root.appendingPathComponent(name), options: .atomic)
    }

    func saveLocal() throws {
        ranking = nil
        try save(local, "account.json")
    }

    // Retire this login before another store can reopen the same account files.
    func invalidate(saving writes: [PlayerWrite] = []) {
        for start in starting.values { start.task.cancel() }
        progressReport?.task.cancel()
        for stop in stopping.values { stop.task.cancel() }
        for cancel in cancelMediaRequests.values { cancel(self) }
        cancelMediaRequests.removeAll()
        // Never yield between cancelling the old reports and closing this login.
        for write in writes { _ = try? writePlayerEvent(write, localOnly: true) }
        generation += 1
        erased = true
        clearedPlayback.removeAll()
        historyOrder = nil
        checkins.removeAll()
        confirmedCheckins.removeAll()
        queuedStarts.removeAll()
        finishedCheckins.removeAll()
        unconfirmedCheckins.removeAll()
        conflictedCheckins.removeAll()
        viewingID = nil
        viewingItems.removeAll()
    }

    func purge() async {
        invalidate()
        try? FileManager.default.removeItem(at: root)
        local = EmbyLocal()
        rebuild([])
    }

    func selectedLibraries() -> [EmbyLibrary] { local.selected ?? [] }

    private var indexFile: URL { root.appendingPathComponent("index.sqlite3") }
    private var legacyFile: URL { root.appendingPathComponent("index.json") }

    func indexCacheSection() throws -> CacheSection {
        let size = try CacheSection.fileBytes(indexFile)
        let legacy = try CacheSection.fileBytes(legacyFile)
        var entries = [CacheSection.Entry]()
        if size > 0 {
            entries = (try? EmbyIndex(file: indexFile).entries()) ?? []
        } else if legacy > 0, let rows = try? legacyRows() {
            entries = rows.enumerated().map { offset, row in
                .init(id: String(offset), title: row.movie.name, subtitle: row.library.name)
            }
        }
        return CacheSection(id: .index, bytes: size + legacy, entries: entries)
    }

    private func removeIndexFiles() throws {
        for file in [legacyFile, indexFile, root.appendingPathComponent("index.sqlite3-journal")] {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }

    func clearIndexCache() throws {
        guard !erased else { throw CancellationError() }
        // Invalidate in-flight fetches. Keep the active view usable until the next refresh.
        generation += 1
        historyOrder = nil
        lastIndex = nil
        reconciled = nil
        try removeIndexFiles()
    }

    func select(_ libraries: [EmbyLibrary]) throws {
        guard !libraries.isEmpty else { throw BeachError("请至少选择一个媒体库。") }
        var seen = Set<String>()
        local.selected = libraries.filter { seen.insert($0.id).inserted }
        try saveLocal()
        recommendationShelves.removeAll()
        generation += 1
        rebuild([])
        clearedPlayback.removeAll()
        lastIndex = nil
        reconciled = nil
        missingIndex = true
        try removeIndexFiles()
    }

    private func legacyRows() throws -> [IndexedMovie] {
        let bytes = try Data(contentsOf: legacyFile, options: .mappedIfSafe)
        let selected = Set(selectedLibraries().map(\.id))
        return try JSONDecoder().decode([IndexedMovie].self, from: bytes).filter { selected.contains($0.library.id) }
    }

    private func restoreIndex() throws -> Bool {
        if FileManager.default.fileExists(atPath: indexFile.path) {
            let index = try EmbyIndex(file: indexFile)
            if let snapshot = try index.snapshot() {
                let selected = Set(selectedLibraries().map(\.id))
                let rows = try index.load().filter { selected.contains($0.library.id) }
                rebuild(rows)
                lastIndex = snapshot.updated
                reconciled = snapshot.reconciled
                return true
            }
        }
        guard FileManager.default.fileExists(atPath: legacyFile.path) else { return false }
        let rows = try legacyRows()
        try Task.checkCancellation()
        // Keep the previous JSON usable offline even if the disk is full during migration.
        if let index = try? EmbyIndex(file: indexFile),
           (try? index.write(rows, replacing: true, snapshot: .init(updated: .distantPast, reconciled: nil))) != nil {
            try? FileManager.default.removeItem(at: legacyFile)
        }
        rebuild(rows)
        return true
    }

    func hydrate() async throws {
        guard !erased else { throw CancellationError() }
        if local.selected == nil {
            let epoch = generation
            let all = try await api.libraries()
            guard epoch == generation else { throw CancellationError() }
            guard let first = all.first(where: { $0.name.lowercased() == "mix" }) ?? all.first else {
                throw BeachError("此账号没有可用的影片媒体库。")
            }
            try select([first])
        }
        guard missingIndex else { return }
        let restored = (try? restoreIndex()) == true
        try Task.checkCancellation()
        if !restored, let first = local.selected?.first {
            let epoch = generation
            let page = try await api.movies(libraryID: first.id, offset: 0, limit: 100)
            guard epoch == generation else { throw CancellationError() }
            rebuild(page.items.map { IndexedMovie(library: first, movie: $0.movie) })
        }
        missingIndex = false
    }

    func registerInboxMovie(_ movie: EmbyMovie) {
        // Keep a transient card for selection, streaming and progress until a scan
        // supplies the real library. Do not merge it into a same-code library card.
        let id = beachID("item:" + movie.id)
        groups[id] = [IndexedMovie(library: EmbyLibrary(id: "", name: "Emby"), movie: movie)]
        project(id)
    }

    func saveIndexUser(_ item: String) {
        guard !erased, let id = itemGroups[item], let rows = groups[id],
              rows.first?.playbackOnly != true,
              FileManager.default.fileExists(atPath: indexFile.path) else { return }
        try? EmbyIndex(file: indexFile).write(rows.filter { $0.movie.id == item }, replacing: false)
    }

    private var observedPlaybackItems: Set<String> {
        Set(reportReads.values.map(\.item)).union(confirmedCheckins.values.map(\.item))
            .union(viewingItems.compactMap { $0.value.stopped == nil ? nil : $0.key })
    }

    private func olderPlayback(_ user: EmbyUserData, than other: EmbyUserData) -> Bool {
        !user.clearsPlayback && user.historyDate != other.historyDate &&
            playbackOrder(user.historyDate) < playbackOrder(other.historyDate)
    }

    private func catalogUser(_ incoming: EmbyUserData, item: String, cleared: ClearedPlayback?,
                             stops: [String: SourceEdit]) -> EmbyUserData {
        guard let current = indexedUser(item) else { return incoming }
        let fields = indexChanges?[item]
        if current.confirmedZero == true, fields?.playback != true {
            var saved = preservePlayback(incoming, item: item, current: current, catalogStops: stops)
            if fields?.favorite == true { saved.favorite = current.favorite }
            return saved
        }
        if fields?.playback != true, cleared != nil || !current.hasHistory,
           let previous = cleared ?? clearedPlayback[item] {
            var saved = afterClear(incoming, since: previous)
            if fields?.favorite == true { saved.favorite = current.favorite }
            return saved
        }
        if !incoming.hasHistory, !incoming.clearsPlayback, current.hasHistory, fields?.playback != true {
            var saved = preservePlayback(incoming, item: item, current: current, catalogStops: stops)
            if fields?.favorite == true { saved.favorite = current.favorite }
            return saved
        }
        var user = fields?.playback == true || olderPlayback(incoming, than: current) ? current : incoming
        user.favorite = fields?.favorite == true ? current.favorite : incoming.favorite
        if stops[item]?.previousStop?.position == 0 || !conflictedCheckins.isEmpty ||
            viewingItems[item]?.interrupted == true || clearedPlayback[item] != nil {
            return preservePlayback(user, item: item, current: current, catalogStops: stops)
        }
        return user
    }

    // While switching versions, a rejected delta may already have exposed a
    // conflict. A sparse full page or an echo of the report cannot undo it.
    // The successful read alone supplies favorites and catalog membership.
    func preservingConflict(_ incoming: EmbyUserData, observed: EmbyUserData,
                            baseline: EmbyUserData, report: EmbyUserData?) -> EmbyUserData {
        guard !incoming.clearsPlayback else { return incoming }
        let echo = [baseline, report].compactMap { $0 }.contains { sample in
            sample.matchesStop(incoming) && playbackOrder(incoming.historyDate) <= playbackOrder(sample.historyDate)
        }
        let older = observed.clearsPlayback ? hasOlderPlaybackDate(incoming, than: baseline)
                                           : hasOlderPlaybackDate(incoming, than: observed)
        guard !incoming.hasHistory || older || (echo && !hasOlderPlaybackDate(observed, than: incoming)) else {
            return incoming
        }
        var user = observed
        user.favorite = incoming.favorite
        return user
    }

    private func fetchRows(_ selections: [EmbyLibrary], since: Date?, epoch: Int,
                           conflicts: inout [String: EmbyUserData]) async throws
        -> (rows: [IndexedMovie], clears: [String: ClearedPlayback]) {
        let changes: [EmbyClient.IndexChange?] = since == nil ? [nil] : [.metadata, .user]
        var rows = [IndexedMovie]()
        var positions = [String: Int]()
        var clears = [String: ClearedPlayback]()
        for library in selections {
            for change in changes {
                var start = 0
                var seen = Set<String>()
                while true {
                    try Task.checkCancellation()
                    guard generation == epoch else { throw CancellationError() }
                    let page = try await api.movies(libraryID: library.id, offset: start, limit: 300,
                                                    change: change, since: since)
                    guard generation == epoch else { throw CancellationError() }
                    try Task.checkCancellation()
                    // A later library may fail. Protect an active player as soon as
                    // we see a conflict without publishing an incomplete catalog.
                    let observed = observedPlaybackItems
                    let stops = pendingStops
                    for read in page.items {
                        var movie = read.movie
                        guard seen.insert(movie.id).inserted else { continue }
                        // Metadata, user changes and other libraries can contain
                        // different fields for the same item in one refresh.
                        let prior = positions[movie.id]
                        let previous = prior.map { rows[$0].movie.user }
                        if !read.hasFavorite {
                            movie.user.favorite = previous?.favorite ?? indexedUser(movie.id)?.favorite ?? false
                        }
                        // Even after a failed stop leaves reportReads, another
                        // library can echo the position before a rewind to zero.
                        let stop = stops[movie.id]?.previousStop
                        let rewinding = stop?.position == 0
                        let watching = rewinding || observed.contains(movie.id)
                        if watching, since == nil || rewinding, let conflict = conflicts[movie.id],
                           indexChanges?[movie.id]?.playback != true,
                           let baseline = indexedUser(movie.id) {
                            movie.user = preservingConflict(movie.user, observed: previous ?? conflict, baseline: baseline,
                                                            report: stop)
                        }
                        // The next library can echo playback from before this clear.
                        // Keep the comparison local until every page has succeeded.
                        if movie.user.clearsPlayback {
                            let known = clears[movie.id] ?? ClearedPlayback(indexedUser(movie.id)) ?? clearedPlayback[movie.id]
                            if let earlierPage = ClearedPlayback(previous),
                               known == nil || (validPlaybackDate(earlierPage.date) &&
                                   playbackOrder(earlierPage.date) > playbackOrder(known?.date)) {
                                clears[movie.id] = earlierPage
                            } else {
                                clears[movie.id] = known
                            }
                        } else if let previous, previous.hasHistory,
                                  let cleared = clears[movie.id] ?? clearedPlayback[movie.id],
                                  isStaleAfterClear(movie.user, since: cleared) {
                            // Another library can echo the cleared stop after a
                            // genuine seek in the same second on the first page.
                            let favorite = movie.user.favorite
                            movie.user = previous
                            movie.user.favorite = favorite
                        }
                        if watching, movie.user.hasHistory || movie.user.hasOnlyPlaybackDate ||
                            movie.user.playCountMissing != true {
                            let user = catalogUser(movie.user, item: movie.id, cleared: clears[movie.id], stops: stops)
                            if since != nil || rewinding, user.hasHistory || user.clearsPlayback,
                               let baseline = indexedUser(movie.id),
                               !baseline.matchesStop(user) || (rewinding && hasOlderPlaybackDate(baseline, than: user)),
                               conflicts[movie.id].map({ !hasOlderPlaybackDate(user, than: $0) }) ?? true {
                                conflicts[movie.id] = user
                            }
                            observePlayback(user, item: movie.id, catalogStops: stops)
                        }
                        if let previous, olderPlayback(movie.user, than: previous) ||
                            (!movie.user.hasHistory && !movie.user.clearsPlayback &&
                             (previous.hasHistory || previous.clearsPlayback)) {
                            let favorite = movie.user.favorite
                            movie.user = previous
                            movie.user.favorite = favorite
                        }
                        movie.overview = nil
                        movie.backdropTags = Array(movie.backdropTags.prefix(1))
                        let row = IndexedMovie(library: library, movie: movie)
                        if let i = prior, rows[i].library.id == library.id { rows[i] = row }
                        else { positions[movie.id] = rows.count; rows.append(row) }
                    }
                    start += page.items.count
                    guard seen.count == start, !page.items.isEmpty || start >= page.total else {
                        throw BeachError("Emby 分页不完整，已保留上一次索引。")
                    }
                    if start >= page.total { break }
                }
            }
        }
        return (rows, clears)
    }

    func refreshIndex(force: Bool) async throws -> Bool {
        try await hydrate()
        let started = Date()
        if !force, let lastIndex, let reconciled, started >= lastIndex, started.timeIntervalSince(lastIndex) < 180,
           started.timeIntervalSince(reconciled) < 86_400 { return false }
        generation += 1
        let epoch = generation
        indexChanges = [:]
        defer { if generation == epoch { indexChanges = nil } }
        let available = try await api.libraries()
        guard generation == epoch else { throw CancellationError() }
        let selections = selectedLibraries().compactMap { choice in available.first { $0.id == choice.id } }
        if selections.isEmpty {
            rebuild([])
            try clearIndexCache()
            throw BeachError("所选媒体库不可用，请重新选择。")
        }
        // Overlap successive requests to cover clock skew and one-second server timestamps.
        // A daily unfiltered pass reconciles deletes, moves and older Emby versions.
        var since: Date?
        if !force, let reconciled, let lastIndex, started >= lastIndex, started.timeIntervalSince(reconciled) < 86_400,
           selections == selectedLibraries(), FileManager.default.fileExists(atPath: indexFile.path) {
            since = lastIndex.addingTimeInterval(-60)
        }
        var rows: [IndexedMovie]
        let clears: [String: ClearedPlayback]
        var conflicts: [String: EmbyUserData] = [:]
        do {
            (rows, clears) = try await fetchRows(selections, since: since, epoch: epoch, conflicts: &conflicts)
        } catch let error as BeachError where since != nil && error.status == 400 {
            since = nil
            (rows, clears) = try await fetchRows(selections, since: nil, epoch: epoch, conflicts: &conflicts)
        }
        guard generation == epoch else { throw CancellationError() }
        try Task.checkCancellation()
        let full = since == nil
        let stops = pendingStops
        for i in rows.indices {
            let item = rows[i].movie.id
            rows[i].movie.user = catalogUser(rows[i].movie.user, item: item, cleared: clears[item], stops: stops)
        }
        if selections.count > 1 { reconcileLibraries(in: &rows, full: full) }
        let snapshot = EmbyIndex.Snapshot(updated: started, reconciled: full ? started : reconciled)
        try EmbyIndex(file: indexFile).write(rows, replacing: full, snapshot: snapshot)
        if !clears.isEmpty || !clearedPlayback.isEmpty {
            for row in rows {
                let item = row.movie.id
                if row.movie.user.hasHistory {
                    let previous = indexChanges?[item]?.playback == true ? nil : clears[item]
                    clearedPlayback[item] = pendingClear(previous ?? clearedPlayback[item], after: row.movie.user)
                } else if let previous = clears[item], indexChanges?[item]?.playback != true {
                    clearedPlayback[item] = previous
                }
            }
        }
        // A detail can start during this refresh and finish after its commit.
        // Protect only fields changed by the successfully persisted catalog.
        if !detailReads.isEmpty {
            for row in rows where detailReads[row.movie.id] != nil {
                guard let previous = indexedUser(row.movie.id) else { continue }
                detailReads[row.movie.id]?.record(UserChanges(row.movie.user, replacing: previous, field: nil))
            }
        }
        if full { try? FileManager.default.removeItem(at: legacyFile) }
        lastIndex = snapshot.updated
        reconciled = snapshot.reconciled
        if full { rebuild(rows) }
        else if !rows.isEmpty { merge(rows) }
        for item in observedPlaybackItems {
            if let user = indexedUser(item) { observePlayback(user, item: item) }
        }
        return full || !rows.isEmpty
    }

    // Libraries are fetched in order. The last response for an item supplies
    // its user data, even when an incremental pass skipped one of its copies.
    private func reconcileLibraries(in rows: inout [IndexedMovie], full: Bool) {
        var latest = [String: Int]()
        var earlierLibraries = [String: Set<String>]()
        for i in rows.indices.reversed() {
            let item = rows[i].movie.id
            if let last = latest[item] {
                if !full { earlierLibraries[item, default: []].insert(rows[i].library.id) }
                if rows[i].key != rows[last].key { rows[i].movie = rows[last].movie }
                else { rows[i].movie.user = rows[last].movie.user }
            } else { latest[item] = i }
        }
        guard !full else { return }
        for (item, last) in latest {
            guard let id = itemGroups[item], let previous = groups[id] else { continue }
            let incoming = rows[last]
            for var row in previous where !row.playbackOnly && row.movie.id == item && row.library.id != incoming.library.id {
                // Only fill missing libraries. A provider correction moves all
                // copies to the new card, leaving independent items in place.
                guard earlierLibraries[item]?.contains(row.library.id) != true else { continue }
                if row.key != incoming.key { row.movie = incoming.movie }
                else if row.movie.user != incoming.movie.user { row.movie.user = incoming.movie.user }
                else { continue }
                rows.append(row)
            }
        }
    }

    private func merge(_ rows: [IndexedMovie]) {
        historyOrder = nil
        var changed = Set<Int>()
        let priority = Dictionary(uniqueKeysWithValues: selectedLibraries().enumerated().map { ($1.id, $0) })
        for row in rows {
            let item = row.movie.id
            if let old = itemGroups[item] {
                groups[old]?.removeAll { $0.movie.id == item && ($0.playbackOnly || $0.library.id == row.library.id) }
                changed.insert(old)
            }
        }
        for row in rows {
            let item = row.movie.id
            details[item] = nil
            let id = beachID(row.key)
            groups[id, default: []].append(row)
            itemGroups[item] = id
            changed.insert(id)
        }
        for id in changed {
            extras[id] = nil
            if groups[id]?.isEmpty == true {
                groups[id] = nil
                cards[id] = nil
                historyDates[id] = nil
                searchText[id] = nil
            } else {
                groups[id]?.sort { priority[$0.library.id, default: 0] < priority[$1.library.id, default: 0] }
                project(id)
            }
        }
        sortCards()
        indexRevision += 1
    }

    func rebuild(_ rows: [IndexedMovie]) {
        let incoming = Set(rows.map(\.movie.id))
        let kept = erased ? [] : groups.values.flatMap { $0 }.filter { $0.playbackOnly && !incoming.contains($0.movie.id) }
        ranking = nil
        historyOrder = nil
        itemGroups.removeAll()
        searchText.removeAll(keepingCapacity: true)
        groups = Dictionary(grouping: rows) { beachID($0.key) }
        for row in kept { groups[beachID("item:" + row.movie.id)] = [row] }
        cards.removeAll(keepingCapacity: true)
        historyDates.removeAll(keepingCapacity: true)
        extras.removeAll()
        details.removeAll()
        sortCards()
        // Group once for a full rebuild, preserving edit order within each item.
        let edits = Dictionary(grouping: local.pending, by: \.item)
        for id in ordered { project(id, edits: edits) }
        for row in kept { project(beachID("item:" + row.movie.id), edits: edits) }
        indexRevision += 1
    }

    private func sortCards() {
        ordered = groups.keys.filter { groups[$0]?.first?.playbackOnly != true }.sorted(by: catalogPrecedes)
    }

    private func catalogPrecedes(_ left: Int, _ right: Int) -> Bool {
        let a = groups[left]?.first?.movie.created ?? "", b = groups[right]?.first?.movie.created ?? ""
        return a == b ? left > right : a > b
    }

    // Match the stable sort of the catalog even when timestamps are tied or absent.
    private func moveInHistory(_ id: Int, order: String?) {
        guard historyOrder != nil else { return }
        let previous = cards[id].flatMap { hasHistory($0) ? (historyDates[id]?.order ?? "") : nil }
        guard previous != order else { return }
        if let old = historyOrder?.firstIndex(of: id) { historyOrder?.remove(at: old) }
        guard let order, let ids = historyOrder else { return }
        var low = 0, high = ids.count
        while low < high {
            let middle = (low + high) / 2
            let other = ids[middle]
            let key = historyDates[other]?.order ?? ""
            if key > order || (key == order && catalogPrecedes(other, id)) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        historyOrder?.insert(id, at: low)
    }

    func row(for source: BeachSource) -> IndexedMovie? {
        guard let id = itemGroups[source.itemID] else { return nil }
        return groups[id]?.first { $0.movie.id == source.itemID }
    }
    var itemGroups: [String: Int] = [:]

    func project(_ id: Int, edits: [String: [SourceEdit]]? = nil) {
        ranking = nil
        guard let rows = groups[id], !rows.isEmpty else { return }
        let pref = local.personal.films[id] ?? EmbyPreference()
        var seen = Set<String>()
        let sources = rows.flatMap(\.versions).filter { seen.insert($0.id).inserted }
        guard let source = BeachSource.preferred(in: sources, last: pref.last),
              let chosen = rows.first(where: { $0.movie.id == source.itemID }) else { return }
        let movie = chosen.movie
        let cover = rows.first { $0.movie.imageTag != nil }?.movie
        var film = Film(id: id, name: movie.name, catalogTitle: pref.title ?? movie.name,
            originalTitle: movie.originalTitle, location: "local", isStrm: source.strm,
            duration: source.duration, coverKey: cover?.id, hasThumb: false, hasLocalPoster: false)
        film.coverVersion = cover?.imageTag
        film.landscapeVersion = movie.backdropTags.first
        film.embySources = sources
        film.sourceKey = source.id
        film.code = pref.code ?? Self.code(movie)
        film.width = source.width
        film.height = source.height
        film.performers = movie.actors.map(\.name)
        film.tags = pref.tags ?? (movie.genres + movie.tags).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        film.studio = movie.studios.first?.name
        film.series = movie.series
        // Keep a merged card's date stable when switching playback versions.
        film.releaseDate = rows.lazy.compactMap { $0.movie.releaseDate }.first
            ?? rows.lazy.compactMap { $0.movie.year }.first.map(String.init)
        var states: [String: FilmState] = [:]
        var marked: [String] = []
        var latest: ((raw: String, order: String), FilmState)?
        for row in rows {
            let mid = row.movie.id
            itemGroups[mid] = id
            var user = row.movie.user
            let pending = edits.map { $0[mid] ?? [] } ?? local.pending
            for edit in pending where edit.item == mid { edit.apply(to: &user) }
            var state = FilmState()
            state.favorite = user.favorite
            state.feedback = pref.disliked ? "dislike" : (user.played ? "seen" : "")
            state.position = user.position
            state.duration = row.movie.duration ?? row.versions.first?.duration ?? 0
            state.leaveRatio = state.duration > 0 ? state.position / state.duration : 0
            state.rating = pref.rating
            state.later = pref.later
            state.likeReason = pref.reason
            state.playSeconds = pref.watched
            if user.favorite || user.played {
                let flags = [user.favorite ? "喜欢" : "", user.played ? "看过了" : ""].filter { !$0.isEmpty }
                marked.append(row.library.name + " · " + flags.joined(separator: "、"))
            }
            for v in row.versions { states[v.id] = state }
            if user.hasHistory {
                let time = user.lastPlayed ?? ""
                let order = playbackOrder(time)
                // Equal instants can have different offsets or fractional precision.
                // In a tie the card should show the remembered version's own progress.
                let previous = latest?.0.order
                if previous == nil || order > (previous ?? "") || (order == previous && mid == source.itemID) {
                    latest = ((time, order), state)
                }
            }
        }
        film.sourceStates = states
        film.markedSources = marked
        film.state = states[source.id] ?? FilmState()
        if let latest {
            film.state.position = latest.1.position
            film.state.duration = latest.1.duration
            film.state.leaveRatio = latest.1.leaveRatio
        }
        if !chosen.playbackOnly {
            moveInHistory(id, order: hasHistory(film) ? (latest?.0.order ?? "") : nil)
        }
        cards[id] = film
        // The resume position and sort date must reflect the same pending edits.
        historyDates[id] = latest?.0
        searchText[id] = searchable(film)
    }

    static func code(_ movie: EmbyMovie) -> String? {
        var found = Set<String>()
        for text in [movie.name, movie.originalTitle].compactMap({ $0 }) {
            let string = text as NSString
            for result in codePattern.matches(in: text, range: NSRange(location: 0, length: string.length)) {
                let prefix = string.substring(with: result.range(at: 1)).uppercased()
                guard !["PART","DISC","DISK","CD","DVD","HEVC","AVC","HDD","HDR","MP","VOL","EP","AAC","HD","UHD","FPS","LTX"].contains(prefix) else { continue }
                found.insert(prefix + "-" + string.substring(with: result.range(at: 2)))
            }
        }
        return found.count == 1 ? found.first : nil
    }
    static func isPart(_ movie: EmbyMovie) -> Bool {
        let text = movie.name + " " + (movie.path.map { ($0 as NSString).lastPathComponent } ?? "")
        return partPattern.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)) != nil
    }
    private static let codePattern = try! NSRegularExpression(pattern: #"(?i)(?<![A-Z0-9])([A-Z]{2,7})[-_ ]([0-9]{3,6})(?![0-9A-Z])"#)
    private static let partPattern = try! NSRegularExpression(pattern: #"(?i)(?<![A-Z])(?:part|disc|disk|cd|pt|vol|ep)[ ._-]*\d+|[-_]\d{3,6}[-_][1-9](?!\d)"#)
}
