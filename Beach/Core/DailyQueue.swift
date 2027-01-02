import Foundation

enum DailyEdit: Codable, Equatable {
    case favorite(Bool)
    case rating(Int)
    case later(Bool)
    case reason(String)
    case feedback(String)
    case progress(position: Double, duration: Double, session: UUID? = nil, watched: Double? = nil, seeks: Int? = nil)
    case history(complete: Bool)

    var field: String {
        switch self {
        case .favorite: return "favorite"
        case .rating: return "rating"
        case .later: return "later"
        case .reason: return "reason"
        case .feedback: return "feedback"
        case .progress, .history: return "progress"
        }
    }

    func version(in state: FilmState) -> Int {
        switch self {
        case .favorite: return state.versions.favorite
        case .rating: return state.versions.rating
        case .later: return state.versions.later
        case .reason: return state.versions.reason
        case .feedback: return state.versions.feedback
        case .progress, .history: return state.versions.progress
        }
    }

    func apply(to state: inout FilmState) {
        switch self {
        case .favorite(let value): state.favorite = value
        case .rating(let value): state.rating = value
        case .later(let value): state.later = value
        case .reason(let value): state.likeReason = value
        case .feedback(let value): state.feedback = value
        case .history(let complete):
            state.pendingPlayback = nil
            state.position = complete ? state.duration : 0
            state.leaveRatio = complete ? 1 : 0
            if !complete { state.playSeconds = 0 }
            if complete && state.feedback != "dislike" { state.feedback = "seen" }
            if !complete && state.feedback == "seen" { state.feedback = "" }
        case .progress(let position, let duration, let session, let watched, _):
            state.pendingPlayback = session
            state.position = position
            state.duration = duration
            state.leaveRatio = duration > 0 ? position / duration : 0
            state.playSeconds += watched ?? 0
        }
    }

    /// Coalesce absolute resume positions, but sum time deltas and subtract only acknowledged deltas.
    func combining(_ older: DailyEdit, acknowledged: Bool = false) -> DailyEdit {
        guard case .progress(let position, let duration, let session, let watched, let seeks) = self,
              case .progress(_, _, _, let earlier, let jumps) = older else { return self }
        let seconds = (watched ?? 0) + (acknowledged ? -1 : 1) * (earlier ?? 0)
        let count = (seeks ?? 0) + (acknowledged ? -1 : 1) * (jumps ?? 0)
        return .progress(position: position, duration: duration, session: session,
                         watched: seconds > 0 ? seconds : nil, seeks: count > 0 ? count : nil)
    }
}

// Only pending field values, their original server versions and editable playlist
// membership survive a restart here. Artwork and film metadata are evictable.
actor DailyQueue {
    private struct Change: Codable {
        let id: Int
        var edit: DailyEdit
        var version: Int
    }

    private struct ListChange: Codable {
        var item: BeachPlaylist
        var delete: Bool
        var clientID = UUID()
        var submitted = false
    }

    private struct Records: Codable {
        var changes: [Change] = []
        var lists: [BeachPlaylist] = []
        var listChanges: [ListChange] = []
        var nextID = -1
    }

    struct Report {
        var states: [Int: FilmState] = [:]
        var confirmedStates: [Int: FilmState] = [:]
        var progressConflicts = Set<Int>()
        var hasPendingProgress = false
        var playlistIDs: [Int: Int] = [:]
        var conflicts = 0
        var pending = 0
        var errorMessage: String?
    }

    private let file: URL
    private let cache: CatalogCache?
    private var records: Records
    private var unreadable: Bool
    private var active: Task<Report, Error>?
    // A page can arrive after a newer home snapshot or sync receipt.
    private var confirmed: [Int: FilmState] = [:]
    // Keep this playback's last confirmed revision across sync batches.
    private var progressReceipts: [Int: (session: UUID, base: Int, version: Int)] = [:]
    private var currentPlayback: UUID?
    // An old player keeps ticking even after the UI has adopted another device's edit.
    private var conflictedPlaybacks: [UUID: (id: Int, state: FilmState)] = [:]
    private var generation = 0
    private var invalidated = false
    private var listRevision = 0
    var count: Int { records.changes.count + records.listChanges.count }

    init(namespace: String, cache: CatalogCache? = nil, directory: URL? = nil) {
        let parent = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let valid = !namespace.isEmpty && namespace.utf8.count <= 128 &&
            namespace.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        self.file = parent.appendingPathComponent("BeachPending", isDirectory: true)
            .appendingPathComponent(valid ? namespace : UUID().uuidString).appendingPathExtension("json")
        self.cache = cache
        do {
            records = try JSONDecoder().decode(Records.self, from: Data(contentsOf: file))
            unreadable = false
        } catch {
            records = Records()
            unreadable = FileManager.default.fileExists(atPath: file.path)
        }
    }

    private func persist(_ next: Records) throws {
        guard !invalidated else { throw CancellationError() }
        guard !unreadable else { throw BeachError("无法读取本机待同步记录，已保留原文件。") }
        do {
            let data = try JSONEncoder().encode(next)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: file, options: .atomic)
            #endif
            records = next
        } catch {
            throw BeachError("无法保存待同步记录，请检查手机存储空间。")
        }
    }

    private func cancelSync() {
        confirmed.removeAll()
        progressReceipts.removeAll()
        currentPlayback = nil
        conflictedPlaybacks.removeAll()
        generation += 1
        active?.cancel()
        active = nil
    }

    func invalidate() {
        invalidated = true
        cancelSync()
    }

    func clear() {
        guard !invalidated else { return }
        cancelSync()
        records = Records()
        unreadable = false
        try? FileManager.default.removeItem(at: file)
    }

    private func reconciled(_ film: Film) -> Film {
        guard let state = confirmed[film.id] else { return film }
        var result = film
        result.state = film.state.merging(state)
        return result
    }

    func overlay(_ film: Film) -> Film {
        var result = film
        result.state = overlay(reconciled(film).state, id: film.id)
        return result
    }

    private func overlay(_ state: FilmState, id: Int) -> FilmState {
        var result = state
        for change in records.changes where change.id == id {
            // A newer value already fetched from the server wins immediately.
            if change.edit.version(in: state) <= change.version {
                change.edit.apply(to: &result)
            }
        }
        return result
    }

    func overlay(_ films: [Film]) -> [Film] { films.map(overlay) }

    func prepareRecommendations(_ films: [Film]) -> (visible: [Film], snapshot: [Film]) {
        (overlay(films), films.map(reconciled))
    }

    func overlayHistory(_ rows: [HistoryItem], scope: String) -> [HistoryItem] {
        guard !invalidated else { return [] }
        return rows.compactMap { original in
            var row = original
            // Sync omits the timestamp, play count and completion flag. Only a
            // current history row can tell a clear from a seek back to zero.
            if let state = confirmed[row.id],
               row.film.state.versions.progress < state.versions.progress { return nil }
            if let pending = records.changes.first(where: { $0.id == row.id && $0.edit.field == "progress" }),
               pending.version >= row.film.state.versions.progress,
               case .history(let complete) = pending.edit {
                if !complete || scope == "unfinished" { return nil }
                row.completed = true
            }
            row.film = overlay(row.film)
            return row
        }
    }

    func prepareHome(_ home: BeachHome, recordServerStates: Bool) async -> (visible: BeachHome, snapshot: BeachHome) {
        guard !invalidated else { return (BeachHome(), BeachHome()) }
        if recordServerStates {
            for film in home.continuing + home.recent + home.recommended {
                confirmed[film.id] = reconciled(film).state
            }
        }
        let visible = await overlay(home)
        return (visible, reconciled(home))
    }

    // Only the accepted server snapshot can be saved. Pending watched seconds are a delta.
    private func reconciled(_ home: BeachHome) -> BeachHome {
        var fresh = home
        fresh.continuing = home.continuing.map(reconciled).filter { $0.state.resume != nil }
        fresh.recent = home.recent.map(reconciled)
        fresh.recommended = home.recommended.map(reconciled)
        return fresh
    }

    func overlay(_ home: BeachHome, save: Bool = false) async -> BeachHome {
        if save { await cache?.writeHome(reconciled(home)) }
        let recent = records.changes.contains { $0.edit.field == "progress" } ? await cache?.recent() ?? [] : []
        var result = home
        result.continuing = overlay(home.continuing).filter { $0.state.resume != nil }
        result.recent = overlay(home.recent)
        result.recommended = overlay(home.recommended)
        let updates = records.changes.filter { $0.edit.field == "progress" }
        guard !updates.isEmpty else { return result }
        // Pending watch time is a delta. Apply it to the original record only once.
        let candidates = home.continuing + home.recent + home.recommended + recent
        for update in updates {
            guard let film = candidates.first(where: { $0.id == update.id }) else { continue }
            guard update.version >= reconciled(film).state.versions.progress else { continue }
            let current = overlay(film)
            result.continuing.removeAll { $0.id == current.id }
            if current.state.resume != nil { result.continuing.insert(current, at: 0) }
        }
        return result
    }

    @discardableResult
    func enqueue(_ edit: DailyEdit, for film: Film, openingVersion: Int? = nil,
                 openingPendingPlayback: UUID? = nil) throws -> Film {
        if case .progress(let position, let duration, let session, let watched, let seeks) = edit {
            guard position.isFinite, duration.isFinite, position >= 0, duration >= position,
                  (watched ?? 0).isFinite, (watched ?? 0) >= 0, (seeks ?? 0) >= 0 else {
                throw BeachError("播放进度无效。")
            }
            currentPlayback = session
            if let session, let receipt = progressReceipts[film.id], receipt.session == session,
               film.state.versions.progress > receipt.version {
                conflictedPlaybacks[session] = (film.id, film.state)
                progressReceipts[film.id] = nil
            }
            if let session, let conflict = conflictedPlaybacks[session], conflict.id == film.id {
                var current = film
                current.state = conflict.state.merging(film.state)
                return current
            }
            if let openingVersion, film.state.versions.progress > openingVersion {
                guard let receipt = progressReceipts[film.id],
                      receipt.session == session ||
                      (receipt.session == openingPendingPlayback && openingVersion >= receipt.base &&
                       film.state.versions.progress == receipt.version) else { return film }
            }
        }
        if case .rating(let value) = edit, !(0...100).contains(value) {
            throw BeachError("评分应在 0 至 100 之间。")
        }
        if case .reason(let value) = edit, value.unicodeScalars.count > 2000 {
            throw BeachError("喜欢理由最多 2000 个字符。")
        }
        if case .feedback(let value) = edit, !["", "seen", "dislike"].contains(value) {
            throw BeachError("不支持这种影片反馈。")
        }
        var next = records
        let existing = next.changes.firstIndex { $0.id == film.id && $0.edit.field == edit.field }
        // Coalescing progress ticks must never move the comparison baseline.
        let prior = existing.map { next.changes.remove(at: $0) }
        var version = prior?.version ?? edit.version(in: film.state)
        if prior == nil, case .progress(_, _, let session?, _, _) = edit,
           let receipt = progressReceipts[film.id],
           receipt.session == session || receipt.session == openingPendingPlayback,
           version >= receipt.base, version < receipt.version {
            version = receipt.version
        }
        let merged = prior.map { edit.combining($0.edit) } ?? edit
        next.changes.append(Change(id: film.id, edit: merged, version: version))
        try persist(next)
        var current = film
        edit.apply(to: &current.state)
        return current
    }

    func playlists() -> [BeachPlaylist] {
        var result = records.lists
        for change in records.listChanges {
            if let index = result.firstIndex(where: { $0.id == change.item.id }) {
                guard result[index].version <= change.item.version else { continue }
                result.remove(at: index)
            }
            if !change.delete { result.insert(change.item, at: 0) }
        }
        return result
    }

    func refreshPlaylists(using client: Peach) async throws -> [BeachPlaylist] {
        guard !invalidated else { throw CancellationError() }
        let epoch = generation
        let revision = listRevision
        let fresh = try await client.playlists()
        guard epoch == generation else { throw CancellationError() }
        if revision == listRevision {
            var next = records
            next.lists = fresh
            try persist(next)
            listRevision += 1
        }
        return playlists()
    }

    @discardableResult
    func savePlaylist(_ playlist: BeachPlaylist, delete: Bool = false) throws -> [BeachPlaylist] {
        var item = playlist
        item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !item.name.isEmpty, item.name.unicodeScalars.count <= 80 else {
            throw BeachError("片单名称需为 1 至 80 个字符。")
        }
        var seen = Set<Int>()
        item.assetIDs = item.assetIDs.filter { seen.insert($0).inserted }
        guard item.assetIDs.count <= 200 else { throw BeachError("每个片单最多添加 200 部影片。") }
        var next = records
        if let index = next.listChanges.firstIndex(where: { $0.item.id == item.id }) {
            let old = next.listChanges.remove(at: index)
            if !delete || old.item.id > 0 || old.submitted {
                item.version = old.item.version
                next.listChanges.append(ListChange(item: item, delete: delete, clientID: old.clientID,
                                                   submitted: old.submitted))
            }
        } else {
            guard item.id >= 0, !delete || item.id > 0 else { throw BeachError("片单已变更，请刷新后重试。") }
            if item.id == 0 {
                item.id = next.nextID
                item.version = 0
                next.nextID -= 1
            }
            next.listChanges.append(ListChange(item: item, delete: delete))
        }
        try persist(next)
        return playlists()
    }

    func sync(using client: Peach) async throws -> Report {
        guard !invalidated else { throw CancellationError() }
        if let active { return try await active.value }
        let epoch = generation
        let task = Task { try await self.drain(using: client, epoch: epoch) }
        active = task
        defer {
            if epoch == generation {
                active = nil
                // On cold launch the player may open a restored pending card
                // before its first tick identifies which receipt it inherited.
                if let currentPlayback {
                    progressReceipts = progressReceipts.filter { $0.value.session == currentPlayback }
                }
                conflictedPlaybacks = conflictedPlaybacks.filter { $0.key == currentPlayback }
            }
        }
        return try await task.value
    }

    private func drain(using client: Peach, epoch: Int) async throws -> Report {
        var report = Report()
        do {
            try await process(using: client, epoch: epoch, report: &report)
        } catch {
            guard generation == epoch, !report.states.isEmpty || !report.playlistIDs.isEmpty || report.conflicts > 0 else { throw error }
            report.errorMessage = error.localizedDescription
        }
        guard generation == epoch else { throw CancellationError() }
        report.confirmedStates = report.states
        report.hasPendingProgress = records.changes.contains { $0.edit.field == "progress" }
        for (id, state) in report.states { report.states[id] = overlay(state, id: id) }
        report.pending = count
        return report
    }

    private func recordProgress(_ change: Change, reply: FilmReply) {
        let prior = progressReceipts[change.id]
        if case .progress(_, _, let session?, _, _) = change.edit {
            if reply.conflict {
                conflictedPlaybacks[session] = (change.id, reply.state)
            } else {
                var base = change.version
                if let prior, prior.session == session, prior.version == change.version {
                    base = prior.base
                }
                progressReceipts[change.id] = (session, base, reply.state.versions.progress)
                if prior?.session == session { return }
            }
        }
        // Favorites can reveal another device's progress, and history edits
        // or a new playback can also supersede the old player.
        if let prior, reply.state.versions.progress > prior.version {
            conflictedPlaybacks[prior.session] = (change.id, reply.state)
            if progressReceipts[change.id]?.session == prior.session {
                progressReceipts[change.id] = nil
            }
        }
    }

    private func process(using client: Peach, epoch: Int, report: inout Report) async throws {
        while let change = records.changes.first {
            try Task.checkCancellation()
            let reply: FilmReply
            do {
                reply = try await client.sync(id: change.id, edit: change.edit, version: change.version)
            } catch let error as BeachError where error.status == 410 {
                // Deleted media cannot receive any remaining personal changes.
                guard generation == epoch else { throw CancellationError() }
                var next = records
                next.changes.removeAll { $0.id == change.id }
                try persist(next)
                report.conflicts += 1
                report.states[change.id] = FilmState()
                confirmed[change.id] = nil
                progressReceipts[change.id] = nil
                await cache?.forget(id: change.id)
                continue
            }
            guard generation == epoch else { throw CancellationError() }
            var next = records
            if let index = next.changes.firstIndex(where: { $0.id == change.id && $0.edit.field == change.edit.field }) {
                if reply.conflict || next.changes[index].edit == change.edit {
                    next.changes.remove(at: index)
                } else {
                    // A later tap arrived while this request was on the wire.
                    next.changes[index].version = change.edit.version(in: reply.state)
                    next.changes[index].edit = next.changes[index].edit.combining(change.edit, acknowledged: true)
                }
            }
            // A seen toggle can change the history revision in the same transaction.
            // Only advance an offline edit that was current just before our write.
            if !reply.conflict, let before = reply.previousVersions {
                for index in next.changes.indices where next.changes[index].id == change.id {
                    let pending = next.changes[index]
                    if pending.edit.field == "progress", pending.version == before.progress {
                        next.changes[index].version = reply.state.versions.progress
                    } else if pending.edit.field == "feedback", pending.version == before.feedback {
                        next.changes[index].version = reply.state.versions.feedback
                    }
                }
            }
            try persist(next)
            // A delayed receipt can acknowledge a favorite while carrying
            // progress older than the latest home response.
            let current = confirmed[change.id]?.merging(reply.state) ?? reply.state
            confirmed[change.id] = current
            recordProgress(change, reply: reply)
            if reply.conflict {
                report.conflicts += 1
                if change.edit.field == "progress" { report.progressConflicts.insert(change.id) }
            }
            report.states[change.id] = current
            await cache?.update(id: change.id, state: current,
                                promote: !reply.conflict && change.edit.field == "progress")
        }
        while !records.listChanges.isEmpty {
            try Task.checkCancellation()
            if records.listChanges[0].item.id < 0 && !records.listChanges[0].submitted {
                var next = records
                next.listChanges[0].submitted = true
                try persist(next)
            }
            let change = records.listChanges[0]
            // A timed-out create may already be on the server. Resolve the
            // same client ID before issuing a delete against a real list ID.
            let deleting = change.delete && change.item.id > 0
            let reply = try await client.sync(playlist: change.item, delete: deleting, clientID: change.clientID)
            guard generation == epoch else { throw CancellationError() }
            var next = records
            if let index = next.listChanges.firstIndex(where: { $0.clientID == change.clientID }) {
                let latest = next.listChanges.remove(at: index)
                if !reply.conflict, let saved = reply.item, latest.item != change.item || latest.delete != deleting {
                    var pending = latest
                    pending.item.id = saved.id
                    pending.item.version = saved.version
                    next.listChanges.append(pending)
                }
            }
            next.lists.removeAll { $0.id == change.item.id || $0.id == reply.item?.id }
            if let saved = reply.item { next.lists.insert(saved, at: 0) }
            try persist(next)
            listRevision += 1
            if let saved = reply.item, change.item.id < 0 { report.playlistIDs[change.item.id] = saved.id }
            if reply.conflict { report.conflicts += 1 }
        }
    }
}
