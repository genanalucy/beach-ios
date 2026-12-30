import Foundation

extension EmbyStore {
    // Only this login's store can consume a player's sample. A disconnect may
    // arrive after the write but before the UI has removed it from its queue.
    final class PlayerWrite {
        enum Event {
            case progress(DailyEdit, Film, BeachSource?, EmbyPlaybackReport?)
            case stop(BeachSource, Double, EmbyPlaybackReport?)
        }
        let event: Event
        fileprivate var consumed = false
        init(_ event: Event) { self.event = event }
    }

    func writePlayerEvent(_ write: PlayerWrite, localOnly: Bool = false) throws -> (Film?, Task<Bool, Never>?) {
        guard !erased, !write.consumed else { return (nil, nil) }
        write.consumed = true
        switch write.event {
        case let .progress(change, film, start, report):
            if let start { _ = try choose(start, for: film) }
            let current = try apply(change, film: film, playbackReport: report, startingSource: start,
                                    localOnly: localOnly)
            return (current, nil)
        case let .stop(source, position, report):
            let stop = enqueueEnd(source, position: position, playbackReport: report, localOnly: localOnly)
            return (stop == nil ? nil : card(for: source), stop)
        }
    }

    var pendingCount: Int { local.pending.count }

    func takeReconciledFilms() -> [Film] {
        defer { reconciledFilmIDs.removeAll() }
        return reconciledFilmIDs.compactMap { cards[$0] }
    }

    func choose(_ source: BeachSource, for film: Film) throws -> Film? {
        guard !erased, let id = itemGroups[source.itemID],
              id == film.id || film.playbackSources.contains(where: { $0.itemID == source.itemID }) else { return nil }
        local.personal.films[id, default: EmbyPreference()].last = source.id
        try saveLocal()
        project(id)
        return cards[id]
    }

    func begin(_ source: BeachSource, position: Double, paused: Bool,
               playbackReport: EmbyPlaybackReport? = nil) async {
        let start = enqueueBegin(source, position: position, paused: paused, playback: playbackReport ?? .local())
        _ = await start?.result
    }

    @discardableResult
    private func enqueueBegin(_ source: BeachSource, position: Double, paused: Bool,
                              playback: EmbyPlaybackReport, localOnly: Bool = false) -> Task<Bool, Error>? {
        guard !erased, checkins[source.id] != playback,
              finishedCheckins[source.id]?.contains(playback.sessionID) != true else { return nil }
        if let previous = checkins[source.id] {
            finishedCheckins[source.id, default: []].insert(previous.sessionID)
        }
        checkins[source.id] = playback
        confirmedCheckins[source.id] = nil
        if interrupted(item: source.itemID, report: playback) {
            conflictedCheckins.insert(source.id)
            return nil
        }
        conflictedCheckins.remove(source.id)
        unconfirmedCheckins.insert(source.id)
        if localOnly { return nil }
        let change = local.pending.first {
            $0.item == source.itemID && $0.field == "progress" && $0.playback == playback &&
            $0.target.position == position
        }
        let sample = change?.target
        // An older stop for this item may still be in flight. Its successor
        // cannot safely send even Playing until we know which baseline to use.
        if starting[source.itemID] != nil || queuedStarts[source.id]?.playback == playback || local.pending.contains(where: {
            $0.item == source.itemID && $0.field == "progress" && $0.playback != playback
        }) {
            let confirmed = queuedStarts[source.id]?.playback == playback && queuedStarts[source.id]?.confirmedStop == true
            queuedStarts[source.id] = QueuedStart(playback: playback, position: position, paused: paused,
                                                  sample: sample, confirmedStop: confirmed)
            return nil
        }
        let task = Task {
            defer { starting[source.itemID] = nil }
            guard !erased else { throw CancellationError() }
            try recordStart(sample, item: source.itemID, playback: playback)
            let initial = indexedUser(source.itemID)
            if let change, let initial { reportReads[change.nonce] = ReportRead(item: change.item, initial: initial) }
            defer { if let change { reportReads[change.nonce] = nil } }
            try await api.report(id:source.itemID,sourceID:source.mediaID,playback:playback,
                                 position:position,paused:paused,event:.start)
            if let change, try await recheckReport(change, initial: initial)?.conflict == true { return true }
            if checkins[source.id] == playback {
                unconfirmedCheckins.remove(source.id)
                if let initial {
                    confirmedCheckins[source.id] = ConfirmedPlayback(item: source.itemID, user: initial,
                                                                    startPosition: position)
                }
            }
            return false
        }
        starting[source.itemID] = (playback, task)
        return task
    }

    // A queued start may be older than the latest local sample. Only the
    // position actually being sent can explain a lost response.
    private func recordStart(_ sample: EmbyUserData?, item: String, playback: EmbyPlaybackReport) throws {
        guard let sample, let index = local.pending.firstIndex(where: {
            $0.item == item && $0.field == "progress"
        }) else { return }
        local.pending[index].previousStart = sample
        if local.pending[index].playback != playback || local.pending[index].target != sample {
            try saveLocal()
        }
    }

    /// Returns true when the final sample needs the regular conflict-aware sync.
    @discardableResult
    func end(_ source: BeachSource, position: Double, playbackReport: EmbyPlaybackReport? = nil) async -> Bool {
        await enqueueEnd(source, position: position, playbackReport: playbackReport)?.value ?? false
    }

    /// Register the stop before allowing the next source to save its first sample.
    func enqueueEnd(_ source: BeachSource, position: Double,
                    playbackReport: EmbyPlaybackReport? = nil, localOnly: Bool = false) -> Task<Bool, Never>? {
        // A delayed stop from the previous route must not end its replacement.
        guard !erased, let playback = checkins[source.id], playbackReport == nil || playbackReport == playback,
              position.isFinite, position >= 0, position < 1e11 else { return nil }
        checkins[source.id] = nil
        confirmedCheckins[source.id] = nil
        queuedStarts[source.id] = nil
        finishedCheckins[source.id, default: []].insert(playback.sessionID)
        let unconfirmed = unconfirmedCheckins.remove(source.id) != nil
        if conflictedCheckins.remove(source.id) != nil {
            guard let id = itemGroups[source.itemID], reconciledFilmIDs.contains(id) else { return nil }
            return Task { true }
        }
        let start = starting[source.itemID]
        let previous = start?.playback == playback ? start?.task :
            (progressReport?.playback == playback ? progressReport?.task : nil)
        let nonce = UUID()
        let pending = local.pending.firstIndex { $0.item == source.itemID && $0.field == "progress" }
        let sameSession = pending.map {
            local.pending[$0].source == source.mediaID && local.pending[$0].playback == playback
        } ?? true
        let history = local.pending.first { $0.item == source.itemID && $0.field == "history" }
        guard history?.playback != playback else { return nil }
        if sameSession, let user = row(for: source)?.movie.user {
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
        if localOnly { return nil }
        if (unconfirmed && start?.playback != playback) || history != nil || local.pending.contains(where: {
            $0.item == source.itemID && $0.field == "played"
        }) {
            return local.pending.contains { $0.nonce == nonce } ? Task { true } : nil
        }
        let sample = local.pending.first { $0.nonce == nonce }
        let task = Task {
            defer { stopping[nonce] = nil }
            if try await previous?.value == true { return }
            guard !erased else { throw CancellationError() }
            if local.pending.contains(where: { $0.item == source.itemID && $0.isManualPlaybackEdit }) {
                return
            }
            // If Progress failed above, this stop was never sent. A matching
            // position on another device must still count as a conflict.
            if let sample, let index = local.pending.firstIndex(where: {
                $0.item == sample.item && $0.field == "progress"
            }) {
                local.pending[index].previousStop = sample.target
                local.pending[index].stopDelivered = nil
                if local.pending[index].nonce != nonce || sample.target.position == 0 { try saveLocal() }
            }
            let initial = indexedUser(source.itemID)
            if let initial { reportReads[nonce] = ReportRead(item: source.itemID, initial: initial) }
            defer { reportReads[nonce] = nil }
            try await api.report(id:source.itemID,sourceID:source.mediaID,playback:playback,
                                 position:position,paused:true,event:.stop)
            if let sample, let index = local.pending.firstIndex(where: { $0.nonce == sample.nonce }) {
                local.pending[index].stopDelivered = true
                try saveLocal()
            }
            guard !erased, let sample else { return }
            let checked = try await recheckReport(sample, initial: initial)
            if let checked, checked.conflict { return }
            guard let next = local.pending.first(where: {
                $0.item == sample.item && ($0.field == "progress" || $0.replaces(sample))
            }),
                  var user = checked?.user ?? indexedUser(source.itemID) else { return }
            if next.field == "progress", next.nonce != nonce {
                let key = next.item + ":" + next.source
                if queuedStarts[key]?.playback == next.playback { queuedStarts[key]?.confirmedStop = true }
            }
            if checked == nil { sample.apply(to: &user) }
            try acknowledge(sample, user: user, refresh: checked != nil || user.favorite != initial?.favorite)
        }
        stopping[nonce] = (source.itemID, task)
        return Task {
            try? await task.value
            if let previous, case .failure = await previous.result {
                // No stop was sent. Ask the session to check for changes on another device.
                return !erased && local.pending.contains { $0.nonce == nonce }
            }
            guard !erased, let id = itemGroups[source.itemID] else { return false }
            return reconciledFilmIDs.contains(id)
        }
    }

    func apply(_ edit: DailyEdit, film: Film, playbackReport: EmbyPlaybackReport? = nil,
               startingSource: BeachSource? = nil, localOnly: Bool = false) throws -> Film {
        guard !erased else { throw CancellationError() }
        // A provider correction can split a card while its player is open.
        // Follow the original item, never a different item left on the old card.
        let selected = film.playbackSources.first { $0.id == film.sourceKey }
        let fallback = film.sourceKey == nil && film.explicitSource != true ? primary(film.id) : nil
        guard let source = startingSource ?? selected ?? fallback, let id = itemGroups[source.itemID],
              let row = row(for:source) else { throw BeachError("当前片源不可用") }
        let playbackReport = playbackReport ?? (startingSource == nil ? nil : .local())
        var pref = local.personal.films[id] ?? EmbyPreference()
        let before = row.movie.user
        var next = before
        var field: String?
        var verifyStop = false
        switch edit {
        case .favorite(let value):
            next.favorite = value
            field = "favorite"
            if value { pref.disliked = false }
        case .feedback(let value):
            let undoSeen = value.isEmpty && !pref.disliked
            pref.disliked = value == "dislike"
            if value == "seen" || undoSeen { next.played = value == "seen"; field = "played" }
        case .progress(let position,let duration,let session,let watched,_):
            // The first sample precedes begin(). Only reject reports that have
            // already finished, leaving queued stop retries and manual edits alone.
            if let playbackReport, finishedCheckins[source.id]?.contains(playbackReport.sessionID) == true {
                return cards[id] ?? film
            }
            guard position.isFinite, duration.isFinite, position >= 0, duration > 0 else { throw BeachError("进度无效") }
            pref.watched += max(0,watched ?? 0)
            next.position = min(position,duration)
            next.lastPlayed = ISO8601DateFormatter().string(from:Date())
            let report = playbackReport ?? checkins[source.id]
            if let session, let report {
                // A different version can start after a completed stop but
                // before an ambiguous date has been checked with Emby.
                if session == viewingID, let prior = viewingItems[source.itemID],
                   prior.verifyStop, prior.report != report {
                    verifyStop = prior.stopped?.matchesStop(before) == true
                }
                registerViewing(session, item: source.itemID, report: report)
            }
            // Keep local watch time, but don't let this session undo a remote edit.
            if !interrupted(item: source.itemID, report: report) && (!conflictedCheckins.contains(source.id) ||
                (playbackReport != nil && playbackReport != checkins[source.id])) {
                field = "progress"
            }
        case .history(let completed):
            next.position = 0
            next.played = completed
            if !completed {
                next.lastPlayed = nil
                next.playCount = 0
                next.playCountMissing = nil
                pref.watched = 0
            }
            field = "history"
        case .reason(let text): pref.reason = text
        case .rating(let rating): pref.rating = rating
        case .later(let value): pref.later = value
        }
        if let field {
            let matches: (SourceEdit) -> Bool = {
                $0.item == source.itemID && ($0.field == field ||
                    (field == "history" && ($0.field == "progress" || $0.field == "played")))
            }
            let previous = local.pending.first(where: matches)
            let playback: EmbyPlaybackReport?
            switch field {
            case "progress":
                playback = playbackReport ?? checkins[source.id]
                if let playback, checkins[source.id] != playback,
                   verifyStop || (previous != nil && previous?.playback != playback) {
                    queuedStarts[source.id] = QueuedStart(playback: playback, position: next.position,
                                                         paused: false, sample: next)
                }
            case "history":
                playback = local.pending.last(where: { matches($0) && $0.field != "played" })?.playback
                    ?? checkins[source.id]
            case "played": playback = checkins[source.id]
            default: playback = nil
            }
            local.pending.removeAll(where: matches)
            local.pending.append(SourceEdit(item:source.itemID,source:source.mediaID,field:field,
                                            before:previous?.before ?? before,target:next,playback:playback,
                                            previousStop:field == "progress" ? previous?.previousStop : nil,
                                            stopDelivered:field == "progress" ? previous?.stopDelivered : nil,
                                            stopConflict:field == "progress" ? previous?.stopConflict : nil,
                                            previousStart:field == "progress" ? previous?.previousStart : nil,
                                            previousProgress:field == "progress" ? previous?.previousProgress : nil,
                                            followsConfirmedStop: field == "progress" && (verifyStop ||
                                                (previous?.playback == playback && previous?.followsConfirmedStop == true)) ? true : nil))
        }
        local.personal.films[id] = pref
        try saveLocal()
        // Register the first sample before another flush can treat it as an offline stop.
        if let startingSource, let playbackReport, case .progress(_, let duration, _, _, _) = edit {
            enqueueBegin(startingSource, position: next.position, paused: next.position >= duration,
                         playback: playbackReport, localOnly: localOnly)
        }
        project(id)
        return cards[id] ?? film
    }

    func commit(_ user: EmbyUserData, item: String, field: String? = nil) {
        // A second toggle can return to the original value before an old GET finishes.
        recordUserChanges(user, item: item, field: field, fromDetail: false)
        updateItem(user, item: item)
    }

    func updateItem(_ user: EmbyUserData, item: String, sources: [EmbySource] = []) {
        guard let id = itemGroups[item], var rows = groups[id] else { return }
        rememberClear(user, item: item)
        observePlayback(user, item: item)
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

    private func favoriteRead(_ user: EmbyUserData, item: String, current: EmbyUserData,
                              echo: Bool) -> EmbyUserData {
        // A favorite read can echo the position before a stop, even after a reload.
        let incomplete = (user.lastPlayed ?? "").isEmpty && !user.played &&
            user.playCountMissing == true && user.position < current.position
        if echo || incomplete || hasOlderPlaybackDate(user, than: current) {
            var saved = current
            saved.favorite = user.favorite
            return saved
        }
        return preservePlayback(user, item: item, current: current)
    }

    func hasOlderPlaybackDate(_ user: EmbyUserData, than current: EmbyUserData) -> Bool {
        guard let date = current.confirmedZero == true ? current.lastPlayed : current.historyDate else { return false }
        return hasOlderPlaybackDate(user, than: date)
    }

    // Validate calendar dates separately so comparing Emby ticks never rounds through Date.
    func validPlaybackDate(_ stamp: String) -> Bool {
        // Match Android's nanosecond limit and reject malformed offsets such as +03:87.
        let suffix = #"^(?:\.[0-9]{1,9})?(?:Z|[+-](?:(?:0[0-9]|1[0-7]):[0-5][0-9]|18:00))\z"#
        guard stamp.dropFirst(19).range(of: suffix, options: .regularExpression) != nil else { return false }
        let seconds = String(stamp.prefix(19)) + "Z"
        guard let date = try? Date(seconds, strategy: .iso8601) else { return false }
        return date.formatted(.iso8601) == seconds
    }

    func hasOlderPlaybackDate(_ user: EmbyUserData, than saved: String) -> Bool {
        guard let incoming = user.historyDate else { return false }
        let incomingOrder = playbackOrder(incoming)
        let savedOrder = playbackOrder(saved)
        return incomingOrder < savedOrder && !incomingOrder.hasPrefix("!") && !savedOrder.hasPrefix("!") &&
            validPlaybackDate(incoming) && validPlaybackDate(saved)
    }

    func flush() async throws -> Int {
        var conflicts = 0
        try await flush(counting: &conflicts)
        return conflicts
    }

    // Conflicts already reconciled must survive a later retryable failure.
    func flush(counting conflicts: inout Int) async throws {
        guard !activeSync, !erased else { return }
        activeSync = true
        defer { activeSync = false }
        do {
            try await flushPending(counting: &conflicts)
        } catch {
            // URLSession can finish a cancelled request with URLError.cancelled.
            try Task.checkCancellation()
            throw error
        }
    }

    private func flushPending(counting conflicts: inout Int) async throws {
        var deferred: [String: EmbyClient.IncompleteRead] = [:]
        var awaitingStart = Set<String>()
        var beforeWrites: [String: EmbyUserData] = [:]
        func eligible(_ edit: SourceEdit) -> Bool {
            if awaitingStart.contains(edit.item), edit.field != "favorite" { return false }
            guard let missing = deferred[edit.item] else { return true }
            return missing == .playback && edit.field == "favorite"
        }
        while let first = local.pending.first(where: eligible) {
            guard !erased else { throw CancellationError() }
            try Task.checkCancellation()
            // A pending start or stop only orders playback edits to its own item.
            let blocked = starting[first.item] != nil || stopping[first.nonce] != nil
            let change = blocked && first.field != "favorite" ? local.pending.first { edit in
                eligible(edit) && starting[edit.item] == nil && !stopping.values.contains { $0.item == edit.item }
            } ?? first : first
            if change.field != "favorite", let start = starting[change.item] {
                if (try? await start.task.value) == true { conflicts += 1 }
                continue
            }
            if let stop = stopping[change.nonce] {
                do { try await stop.task.value }
                catch {
                    if local.pending.contains(where: { $0.nonce == change.nonce }) { throw error }
                }
                continue
            }
            if change.field != "favorite", let stop = stopping.values.first(where: { $0.item == change.item }) {
                // The old stop may already have reached Emby. Wait for its acknowledgement
                // before comparing a new session or manual edit with the server.
                _ = await stop.task.result
                continue
            }
            let key = change.item + ":" + change.source
            let active = checkins[key]
            let playback = change.playback
            // PlayedItems affects every media version of this item. Capture
            // the sessions now so a delayed read cannot block their replacements.
            let versions = change.isManualPlaybackEdit ? checkins.filter {
                $0.key.hasPrefix(change.item + ":")
            } : [:]
            let live = active != nil && active == playback && change.field == "progress"
            if change.field == "progress", let queued = queuedStarts[key], queued.playback == playback, !live {
                // The player has saved its first sample but has not called begin yet.
                awaitingStart.insert(change.item)
                continue
            }
            let initial = indexedUser(change.item)
            var remote = change.before
            let verify = !live || (unconfirmedCheckins.contains(key) && queuedStarts[key]?.confirmedStop != true)
            if verify {
                do {
                    // A recorded conflict already rules out retrying this zero stop.
                    // A favorite-only read can be merged with that observation below.
                    let displacedStop = change.field == "progress" && change.previousStop?.position == 0 &&
                        change.stopConflict != nil
                    remote = try await api.userData(id: change.item, fallbackFavorite: initial?.favorite ?? change.before.favorite,
                                                    verifying: change.field == "favorite" || displacedStop ? nil : change.before)
                } catch let missing as EmbyClient.IncompleteRead {
                    guard !erased else { throw CancellationError() }
                    try Task.checkCancellation()
                    // A sparse record only blocks this item's dependent fields for this pass.
                    deferred[change.item] = missing
                    continue
                }
            }
            guard !erased else { throw CancellationError() }
            try Task.checkCancellation()
            // A favorite reversal can read the same pre-write state twice.
            // Any different read or playback edit ends that protection.
            let echo = beforeWrites[change.item].map {
                change.field == "favorite" && (remote.lastPlayed ?? "").isEmpty && remote.hasHistory &&
                    remote.matchesStop($0) && remote.playCountMissing != true &&
                    $0.playCountMissing != true && remote.playCount == $0.playCount
            } ?? false
            if !echo { beforeWrites[change.item] = nil }
            guard let pending = local.pending.first(where: { $0.item == change.item && eligible($0) }),
                  pending.nonce == change.nonce else { continue }
            if live && checkins[key] != playback { continue }
            // A catalog or detail refresh can finish during this GET. Recheck
            // the field we are about to write before trusting the older read.
            if verify, let current = indexedUser(change.item) {
                if current != initial {
                    guard let initial else { continue }
                    let changes = UserChanges(current, replacing: initial, field: nil)
                    if change.field == "favorite" ? changes.favorite : changes.playback { continue }
                } else if change.field == "favorite" {
                    remote = favoriteRead(remote, item: change.item, current: current, echo: echo)
                }
                // A replica still showing the cleared stop cannot settle a new
                // PlayedItems edit. Leave that edit queued and allow favorites.
                if change.isManualPlaybackEdit, isStaleAfterClear(remote, item: change.item) {
                    deferred[change.item] = .playback
                    continue
                }
            }
            // A failed stop skipped recheckReport. The latest observation may
            // be from an incomplete page, even when the index is unavailable.
            if verify, change.field == "progress", let stop = pending.previousStop,
               let observed = pending.stopConflict ?? indexedUser(change.item),
               pending.stopConflict != nil || conflictsWithReport(observed, baseline: change.before, report: stop) {
                remote = preservingConflict(remote, observed: observed, baseline: change.before, report: stop)
            }
            let collision: Bool
            switch change.field {
            case "favorite": collision = remote.favorite != change.before.favorite
            case "progress" where change.previousStop.map({ matchesReport($0, remote) }) == true ||
                                  change.previousStart.map({ matchesReport($0, remote) }) == true ||
                                  change.previousProgress.map({ matchesReport($0, remote) }) == true:
                collision = false
            case "progress" where change.followsConfirmedStop == true:
                collision = !remote.matchesStop(change.before)
            // After a failed rewind to zero, a nearby position is not drift
            // from the old baseline. Only the exact baseline can still match.
            case "progress" where change.previousStop?.position == 0 && !remote.matchesStop(change.before):
                collision = true
            case "progress" where change.stopDelivered == true && remote.matchesStop(change.before) &&
                                  samePlaybackDate(remote.lastPlayed, change.before.lastPlayed):
                // The report already reached Emby. A stale replica can still
                // show the old position during this reconnect, so settle the
                // local stop without sending a second Stopped request.
                collision = false
            default: collision = !samePlaybackDate(remote.lastPlayed, change.before.lastPlayed) ||
                !remote.matchesPosition(change.before.position) || remote.played != change.before.played ||
                (change.isManualPlaybackEdit && remote.playCountMissing != true &&
                 change.before.playCountMissing != true && remote.playCount != change.before.playCount)
            }
            // Another field can change independently even when our write succeeds.
            let refresh = verify && remote != change.before
            if !collision {
                switch change.field {
                case "favorite":
                    try await api.favorite(id:change.item,value:change.target.favorite)
                    try Task.checkCancellation()
                case "played","history":
                    try await api.played(id:change.item,value:change.target.played)
                    try Task.checkCancellation()
                default:
                    if let initial { reportReads[change.nonce] = ReportRead(item: change.item, initial: initial) }
                    defer { reportReads[change.nonce] = nil }
                    if live, let playback {
                        let verified = verify ? remote : nil
                        let task = Task {
                            try await reportProgress(change, key: key, playback: playback,
                                                     initial: initial, verified: verified)
                        }
                        progressReport = (playback, task)
                        defer { progressReport = nil }
                        if try await task.value { conflicts += 1 }
                        continue
                    } else if change.stopDelivered != true {
                        try await api.report(id:change.item,sourceID:change.source,playback:playback ?? .local(),
                            position:change.target.position,paused:true,event:.stop)
                        if let index = local.pending.firstIndex(where: { $0.nonce == change.nonce }) {
                            local.pending[index].stopDelivered = true
                            try saveLocal()
                        }
                        guard !erased else { throw CancellationError() }
                        try Task.checkCancellation()
                        if let checked = try await recheckReport(change, initial: initial) {
                            if checked.conflict { conflicts += 1 }
                            else { try acknowledge(change, user: checked.user, refresh: true) }
                            continue
                        }
                    }
                }
                if change.field != "favorite" { beforeWrites[change.item] = remote }
                change.apply(to:&remote)
                // A later offline session was recorded against the pre-clear state.
                // Compare it with the result of our own write, then check Emby again.
                if change.isManualPlaybackEdit, let next = local.pending.firstIndex(where: {
                    $0.item == change.item && $0.field == "progress"
                }) {
                    local.pending[next].before = remote
                    local.pending[next].previousStop = nil
                    local.pending[next].stopDelivered = nil
                    local.pending[next].stopConflict = nil
                    local.pending[next].previousStart = nil
                    local.pending[next].previousProgress = nil
                    local.pending[next].followsConfirmedStop = nil
                    let sourceKey = change.item + ":" + local.pending[next].source
                    if change.field == "history", let active = checkins[sourceKey], active == local.pending[next].playback {
                        unconfirmedCheckins.insert(sourceKey)
                    }
                }
            } else {
                if change.field == "progress" {
                    interruptViewing(item: change.item, report: playback)
                }
                if live {
                    queuedStarts[key] = nil
                    conflictedCheckins.insert(key)
                }
                if change.isManualPlaybackEdit {
                    for (version, report) in versions where checkins[version] == report {
                        interruptViewing(item: change.item, report: report)
                        conflictedCheckins.insert(version)
                    }
                    local.pending.removeAll { edit in
                        guard edit.item == change.item, edit.field == "progress", let report = edit.playback else {
                            return false
                        }
                        return report == playback || versions.values.contains(report)
                    }
                }
                conflicts += 1
            }
            guard !erased else { throw CancellationError() }
            if let current = indexedUser(change.item), current != initial {
                // Keep independent updates confirmed during either the check or the write.
                if change.field == "favorite" {
                    let favorite = remote.favorite
                    remote = current
                    remote.favorite = favorite
                } else if current.favorite != initial?.favorite {
                    remote.favorite = current.favorite
                }
            }
            try acknowledge(change, user: remote, refresh: refresh, accepted: !collision)
        }
        if local.pending.contains(where: { deferred[$0.item] != nil && !eligible($0) }) {
            throw BeachError("无法确认当前播放记录，稍后再同步。")
        }
    }

    private func reportProgress(_ change: SourceEdit, key: String, playback: EmbyPlaybackReport,
                                initial: EmbyUserData?, verified: EmbyUserData?) async throws -> Bool {
        guard !erased else { throw CancellationError() }
        do {
            if let start = queuedStarts[key], start.playback == playback {
                queuedStarts[key] = nil
                try recordStart(start.sample, item: change.item, playback: playback)
                try await api.report(id:change.item,sourceID:change.source,playback:playback,
                                     position:start.position,paused:start.paused,event:.start)
                if let sample = start.sample {
                    var sent = change
                    sent.target = sample
                    if try await recheckReport(sent, initial: initial)?.conflict == true { return true }
                }
                guard !erased, checkins[key] == playback else { return false }
            }
            // Keep only a sample actually being sent. The next local save
            // persists it alongside the replacement, without an extra disk write.
            guard let index = local.pending.firstIndex(where: { $0.nonce == change.nonce }) else { return false }
            local.pending[index].previousProgress = change.target
            try await api.report(id:change.item,sourceID:change.source,playback:playback,
                                 position:change.target.position,paused:false,event:.progress)
        } catch {
            if checkins[key] == playback { unconfirmedCheckins.insert(key) }
            throw error
        }
        guard !erased else { throw CancellationError() }
        if checkins[key] == playback { unconfirmedCheckins.remove(key) }
        // A replacement may already have saved its final position. Only
        // advance its baseline if it inherited this exact in-flight sample.
        guard local.pending.contains(where: {
            $0.replaces(change) || ($0.item == change.item && $0.field == "progress" &&
            $0.previousProgress == change.target)
        }) else { return false }
        if let checked = try await recheckReport(change, initial: initial) {
            if !checked.conflict { try acknowledge(change, user: checked.user, refresh: true) }
            return checked.conflict
        }
        var user = indexedUser(change.item) ?? change.before
        if let verified, user == initial { user = verified }
        change.apply(to: &user)
        let refresh = user.favorite != initial?.favorite || verified.map { $0 != change.before } == true
        try acknowledge(change, user: user, refresh: refresh)
        return false
    }

    // Another device can resume at the exact position we left before a
    // rewind. Only a strictly newer valid timestamp distinguishes that read.
    func conflictsWithReport(_ user: EmbyUserData, baseline: EmbyUserData, report: EmbyUserData) -> Bool {
        !user.matchesStop(report) && (!user.matchesStop(baseline) ||
            (report.position == 0 && hasOlderPlaybackDate(baseline, than: user)))
    }

    // Emby returns no position with a report. Only re-read when a concurrent
    // catalog or detail response changed playback, never for a favorite alone.
    private func recheckReport(_ change: SourceEdit, initial: EmbyUserData?) async throws
        -> (user: EmbyUserData, conflict: Bool)? {
        guard !erased else { throw CancellationError() }
        let observed = reportReads[change.nonce]
        guard let initial, let current = indexedUser(change.item),
              observed?.changed != nil || observed?.needsVerification == true ||
              UserChanges(current, replacing: initial, field: nil).playback else { return nil }
        let checked = try? await api.userData(id: change.item, fallbackFavorite: current.favorite, verifying: current)
        guard !erased else { throw CancellationError() }
        try Task.checkCancellation()
        let latest = indexedUser(change.item) ?? current
        let changes = UserChanges(latest, replacing: current, field: nil)
        var saved = changes.playback ? latest : checked ?? reportReads[change.nonce]?.changed ?? latest
        if !changes.playback, let checked, let conflict = reportReads[change.nonce]?.changed,
           conflictsWithReport(conflict, baseline: initial, report: change.target) {
            saved = preservingConflict(checked, observed: conflict, baseline: initial, report: change.target)
        }
        if changes.favorite || checked == nil { saved.favorite = latest.favorite }
        let conflict = !saved.matchesPosition(change.target.position) || saved.played != change.target.played
        if conflict {
            interruptViewing(item: change.item, report: change.playback)
            // A later sample (including a queued version switch) inherited
            // the old baseline. Do not authorize it against the new position.
            if let pending = local.pending.first(where: {
                $0.item == change.item && $0.field == "progress" && ($0.nonce == change.nonce ||
                    $0.previousStart == change.target || $0.previousStop == change.target ||
                    $0.previousProgress == change.target)
            }) {
                let key = pending.item + ":" + pending.source
                if let playback = pending.playback {
                    interruptViewing(item: pending.item, report: playback)
                    if checkins[key] == playback { conflictedCheckins.insert(key) }
                    else if queuedStarts[key]?.playback == playback {
                        finishedCheckins[key, default: []].insert(playback.sessionID)
                    }
                    if queuedStarts[key]?.playback == playback { queuedStarts[key] = nil }
                }
                local.pending.removeAll { $0.nonce == pending.nonce }
                try saveLocal()
            }
            commit(saved, item: change.item, field: "progress")
            if let id = itemGroups[change.item] { reconciledFilmIDs.insert(id) }
        }
        return (saved, conflict)
    }

    private func acknowledge(_ change: SourceEdit, user: EmbyUserData, refresh: Bool, accepted: Bool = true) throws {
        var user = user
        if accepted && change.field == "progress" {
            user.confirmedZero = change.target.position == 0 && user.hasOnlyPlaybackDate ? true : nil
        } else if change.isManualPlaybackEdit {
            user.confirmedZero = nil
        }
        if accepted, change.field == "progress" || change.isManualPlaybackEdit {
            let key = change.item + ":" + change.source
            if let playback = change.playback, checkins[key] == playback {
                confirmedCheckins[key] = ConfirmedPlayback(item: change.item, user: user)
            } else if change.field == "progress", let playback = change.playback,
                      viewingItems[change.item]?.report == playback {
                viewingItems[change.item]?.stopped = user
            }
        }
        commit(user, item: change.item, field: change.field)
        // A queued seen toggle must compare with our own successful stop or
        // progress, without adopting another device's conflicting position.
        if accepted, change.field == "progress" || change.field == "history",
           let seen = local.pending.firstIndex(where: { $0.item == change.item && $0.field == "played" }) {
            local.pending[seen].before = user
        }
        if let index = local.pending.firstIndex(where: {
            $0.replaces(change) || ($0.item == change.item && $0.field == change.field)
        }) {
            if local.pending[index].nonce == change.nonce { local.pending.remove(at: index) }
            else {
                local.pending[index].before = user
                local.pending[index].previousStart = nil
                local.pending[index].previousProgress = nil
                local.pending[index].previousStop = nil
                local.pending[index].stopDelivered = nil
                local.pending[index].stopConflict = nil
                local.pending[index].followsConfirmedStop = nil
            }
            try saveLocal()
        }
        if let id = itemGroups[change.item] {
            project(id)
            if refresh { reconciledFilmIDs.insert(id) }
        }
    }

    private func matchesReport(_ sample: EmbyUserData, _ remote: EmbyUserData) -> Bool {
        sample.lastPlayed != nil && samePlaybackDate(sample.lastPlayed, remote.lastPlayed) &&
            sample.matchesStop(remote) &&
            (sample.playCountMissing == true || remote.playCountMissing == true || sample.playCount == remote.playCount)
    }

    private func samePlaybackDate(_ lhs: String?, _ rhs: String?) -> Bool {
        if lhs == rhs { return true }
        guard let lhs, let rhs else { return false }
        return playbackOrder(lhs) == playbackOrder(rhs)
    }

    func indexedUser(_ item: String) -> EmbyUserData? {
        guard let id = itemGroups[item] else { return nil }
        return groups[id]?.first { $0.movie.id == item }?.movie.user
    }
}

extension SourceEdit {
    fileprivate var isManualPlaybackEdit: Bool { field == "history" || field == "played" }

    fileprivate func replaces(_ edit: SourceEdit) -> Bool {
        guard field == "history", item == edit.item else { return false }
        return edit.field == "played" ||
            (edit.field == "progress" && playback != nil && playback == edit.playback)
    }

    func apply(to value: inout EmbyUserData) {
        switch field {
        case "favorite": value.favorite = target.favorite
        case "played": value.played = target.played
        case "history":
            value.played = target.played
            value.position = 0
            value.lastPlayed = target.lastPlayed
            if !target.played {
                value.playCount = 0
                value.playCountMissing = nil
            }
        default: value.position = target.position; value.lastPlayed = target.lastPlayed
        }
    }
}
