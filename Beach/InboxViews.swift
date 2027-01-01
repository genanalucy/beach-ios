import SwiftUI
import UIKit
import Observation

@MainActor
struct InboxSettingsView: View {
    @Environment(InboxCoordinator.self) private var inbox
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var token = ""
    @State private var testing = false
    @State private var success: String?
    @State private var failure: String?
    @State private var removing = false

    var body: some View {
        Form {
            Section {
                TextField("服务地址", text: $address)
                    .keyboardType(.URL)
                SecureField(inbox.client == nil ? "Bearer 口令" : "原地址留空沿用已存口令", text: $token)
                Button { Task { await test() } } label: {
                    HStack {
                        Label("测试连接", systemImage: "network")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                if let success { Label(success, systemImage: "checkmark.circle").foregroundStyle(.green) }
                if let failure { Text(failure).foregroundStyle(.red) }
            } footer: {
                Text("口令仅保存在此设备的钥匙串中。HTTP 会以明文传输口令和链接，公网建议使用 HTTPS。")
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            if !inbox.address.isEmpty {
                Button("移除本机配置", role: .destructive) { removing = true }
            }
        }
        .disabled(testing)
        .beachBackground(grouped: true)
        .navigationTitle("链接服务设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }.disabled(testing || address.isEmpty)
            }
        }
        .onAppear { address = inbox.address }
        .onChange(of: address) { _, _ in clearResult() }
        .onChange(of: token) { _, _ in clearResult() }
        .alert("移除本机配置？", isPresented: $removing) {
            Button("移除", role: .destructive) { save(remove: true) }
            Button("取消", role: .cancel) {}
        } message: { Text("服务器上的临时任务会保留。") }
    }

    private func clearResult() { success = nil; failure = nil }

    private func test() async {
        clearResult()
        testing = true
        defer { testing = false }
        do {
            let client = InboxClient(config: try inbox.configuration(address: address, token: token))
            let health = try await client.health()
            guard health.ok, health.service == "beach-inbox" else { throw BeachError("请核对临时导入服务地址。") }
            _ = try await client.tasks(limit: 1)
            success = "连接成功 · beach-inbox \(health.version)"
        } catch { failure = readableError(error) }
    }

    private func save(remove: Bool = false) {
        clearResult()
        do {
            try inbox.save(remove ? nil : inbox.configuration(address: address, token: token))
            dismiss()
        } catch { failure = readableError(error) }
    }
}

enum InboxRoute: Hashable {
    case task(String)
    case film(Film)

    // Film is Equatable. Keep the full snapshot for FilmDetail without hashing its mutable metadata.
    func hash(into hasher: inout Hasher) {
        switch self {
        case .task(let id): hasher.combine(id)
        case .film(let film): hasher.combine(film.id)
        }
    }
}

@MainActor
struct InboxView: View {
    @Environment(InboxCoordinator.self) private var inbox
    @Environment(BeachSession.self) private var session: BeachSession?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var text = ""
    @State private var submission: String?
    @State private var incomingPlayTaskID: String?
    @State private var playLinkID: UUID?
    @State private var pendingPlayID: String?
    @State private var quickPlay: InboxTask?
    @State private var localPlayback: InboxPlaybackRequest?
    @State private var opening: DetailRequest?
    @State private var settings = false
    @State private var options = InboxListOptions()
    @State private var items: [InboxTask] = []
    @State private var stats: InboxStats?
    @State private var total = 0
    @State private var loaded = false
    @State private var loading = false
    @State private var historyClientID: UUID?
    @State private var loadID = UUID()
    @State private var refreshNonce = 0
    @State private var historyError: String?
    @State private var importError: String?
    @State private var selecting = false
    @State private var selectedIDs = Set<String>()
    @State private var confirmation: InboxBatch?
    @State private var progress: String?
    @State private var result: String?
    @FocusState private var editing: Bool
    @Binding var path: [InboxRoute]
    var isSheet = false

    private struct DetailRequest {
        let id = UUID()
        let task: InboxTask
        let client: InboxClient
        let importID: UUID
    }

    private var busy: Bool { progress != nil || submission != nil || quickPlay != nil }

    private var listQuery: InboxListOptions {
        InboxListOptions(filter: options.filter, query: options.query.trimmingCharacters(in: .whitespacesAndNewlines),
                         sort: options.sort)
    }

    private var canPoll: Bool {
        phase == .active && localPlayback == nil && !settings && !busy && confirmation == nil
            && (inbox.playing == nil || session?.playerMode != .fullScreen)
            && inbox.client != nil && historyClientID == inbox.client?.id
    }

    private var shouldPollHistory: Bool {
        canPoll && (items.contains { $0.id != pendingPlayID && $0.needsRefresh }
                    || (stats?.counts.importing ?? 0) > 0 && pendingPlayID == nil)
    }

    var body: some View {
        content
            .beachBackground()
            .navigationTitle(selecting ? "已选 \(selectedIDs.count) 项" : "链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) { bottomBar }
            .interactiveDismissDisabled(progress != nil)
            .navigationDestination(for: InboxRoute.self) { route in
                switch route {
                case .film(let film):
                    FilmDetail(initial: film)
                case .task(let id):
                    if let client = inbox.client, client.id == historyClientID,
                       let task = items.first(where: { $0.id == id }) {
                        InboxDetailView(task: task, client: client, isSheet: isSheet,
                                        onEmbyPlay: dismissInbox, onFilm: { path.append(.film($0)) })
                    } else {
                        ContentUnavailableView("链接已失效", systemImage: "link")
                    }
                }
            }
            .sheet(isPresented: $settings) {
                NavigationStack {
                    InboxSettingsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("取消") { settings = false }
                            }
                        }
                }
            }
            .fullScreenCover(item: $localPlayback, onDismiss: { Task { await refresh() } }) { request in
                InboxPlayerView(item: request.item, stream: request.stream)
            }
            .onChange(of: inbox.playing?.id) { _, id in
                if id == nil, path.isEmpty { refreshNonce &+= 1 }
            }
            .onChange(of: inbox.playerID) { _, _ in cancelAutoplay() }
            .onChange(of: session?.playerID) { _, _ in cancelAutoplay() }
            .task(id: opening?.id) { [opening] in
                if let opening { await resolveDetail(opening) }
            }
            .confirmationDialog("确认操作", isPresented: Binding(
                get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
            ), presenting: confirmation) { batch in
                if batch.action == .delete {
                    Button("删除 \(batch.ids.count) 项", role: .destructive) { run(batch) }
                } else {
                    Button("转入 Emby") { run(batch) }
                }
                Button("取消", role: .cancel) {}
            } message: { batch in
                if batch.action == .delete {
                    Text("将删除选中的 \(batch.ids.count) 项及对应的临时文件。已转入 Emby 的影片受保护，不会受影响。")
                } else {
                    Text("将选中的 \(batch.ids.count) 部影片转入 Emby？入库后无法从链接中删除。")
                }
            }
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let client = inbox.client, client.id == historyClientID {
                    VStack(spacing: 14) {
                        input.disabled(selecting || busy)
                        if let stats { InboxResourceCard(stats: stats) }
                        InboxBrowseBar(options: $options, counts: stats?.counts)
                            .disabled(busy)
                    }
                    .padding(.horizontal)
                    history(client)
                } else if inbox.client == nil {
                    setupCard
                }
            }.padding(.vertical)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await refresh() }
        .onAppear { inbox.reloadIfNeeded() }
        .onChange(of: phase) { _, value in
            if value == .active { inbox.reloadIfNeeded() }
        }
        .onChange(of: inbox.client?.id, initial: true) { _, id in
            guard historyClientID != id else { return }
            historyClientID = id
            resetHistory()
            options = InboxListOptions()
            stats = nil
            importError = nil
            result = nil
            progress = nil
            cancelAutoplay()
            quickPlay = nil
            submission = nil
            text = ""
        }
        .onChange(of: listQuery) { _, _ in resetHistory() }
        .task(id: inbox.importID) { acceptIncomingAction() }
        .task(id: historyClientID) { acceptIncomingAction() }
        .task(id: ListRequest(client: historyClientID, options: listQuery, nonce: refreshNonce)) {
            if !listQuery.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            await refresh()
        }
        .task(id: submission) {
            if let submission { await importLink(submission) }
        }
        .task(id: incomingPlayTaskID == nil ? nil : playLinkID) { [incomingPlayTaskID, playLinkID] in
            if let incomingPlayTaskID, let playLinkID, let client = inbox.client {
                await playIncomingTask(id: incomingPlayTaskID, linkID: playLinkID, client: client)
            }
        }
        .task(id: quickPlay?.id) {
            if let quickPlay, let client = inbox.client { await playNow(quickPlay, client: client) }
        }
        .task(id: canPoll ? pendingPlayID : nil) {
            guard canPoll, let id = pendingPlayID, let client = inbox.client else { return }
            await pollAutoplay(id: id, client: client)
        }
        .task(id: shouldPollHistory) {
            guard shouldPollHistory else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                if !loading { await refresh() }
            }
        }
        .onDisappear {
            opening = nil
            cancelAutoplay()
            submission = nil
            quickPlay = nil
        }
    }

    private struct ListRequest: Equatable {
        let client: UUID?
        let options: InboxListOptions
        let nonce: Int
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                let all = !items.isEmpty && selectedIDs.count == items.count
                Button(all ? "取消全选" : "全选") {
                    selectedIDs = all ? [] : Set(items.map(\.id))
                }.disabled(progress != nil || items.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成", action: endSelection).disabled(progress != nil)
            }
        } else {
            if isSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.disabled(progress != nil)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("选择") { select() }.disabled(items.isEmpty || busy)
                Button("链接服务设置", systemImage: "gearshape") {
                    opening = nil
                    cancelAutoplay()
                    settings = true
                }.disabled(busy)
            }
        }
    }

    private var setupCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "link").font(.title).foregroundStyle(Color.beachAccent)
            if let error = inbox.loadError { Text(error).font(.footnote).foregroundStyle(.secondary) }
            if inbox.pendingImportText != nil { Text("有一条链接待导入").font(.subheadline) }
            if inbox.pendingPlayTaskID != nil { Text("有一项任务待播放").font(.subheadline) }
            Button("配置链接服务") { settings = true }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 28)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("粘贴磁力或 ed2k 链接", text: $text)
                    .lineLimit(1).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().focused($editing)
                    .submitLabel(.go).onSubmit { submit() }
                PasteButton(payloadType: String.self) { values in
                    text = values.joined(separator: "\n")
                    submit()
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                Button(action: submit) {
                    if submission != nil { ProgressView().controlSize(.small) }
                    else { Text("导入").fontWeight(.semibold) }
                }
                .tint(Color.beachAccent).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                .disabled(!InboxImportLink.containsSupportedLink(text))
            }
            .font(.subheadline).padding(.leading, 15).padding(.trailing, 6).padding(.vertical, 6)
            .background(.primary.opacity(0.06), in: Capsule())
            if let importError { Text(importError).font(.footnote).foregroundStyle(.red) }
            if pendingPlayID != nil || incomingPlayTaskID != nil {
                Button("取消自动播放", systemImage: "xmark.circle", action: cancelAutoplay)
                    .font(.footnote).buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func history(_ client: InboxClient) -> some View {
        if let historyError {
            RetryStrip(message: historyError) { await refresh() }.padding(.horizontal)
        } else if items.isEmpty {
            if loaded {
                let empty = listQuery.filter == .all && listQuery.query.isEmpty
                ContentUnavailableView(empty ? "还没有链接" : "没有符合条件的链接",
                                       systemImage: empty ? "link" : "magnifyingglass")
            } else { ProgressView().frame(maxWidth: .infinity) }
        }
        LazyVGrid(columns: homePosterColumns(widthClass: widthClass, typeSize: typeSize),
                  alignment: .leading, spacing: 18) {
            ForEach(items) { task in
                let selected = selectedIDs.contains(task.id)
                let poster = InboxPosterCard(task: task, client: client, selecting: selecting, selected: selected)
                if selecting {
                    Button {
                        if !selectedIDs.insert(task.id).inserted { selectedIDs.remove(task.id) }
                    } label: { poster }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                } else {
                    Button { openDetail(task, client: client) } label: { poster }
                        .overlay {
                            if opening?.task.id == task.id {
                                ProgressView().tint(.white).padding(10)
                                    .background(.black.opacity(0.65), in: Circle())
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if task.canQuickPlay { playButton(task) }
                        }
                        .contextMenu { menu(task, client: client) }
                }
            }
        }
        .buttonStyle(.plain).padding(.horizontal).disabled(busy)
        if items.count < total {
            Button("加载更多") { Task { await refresh(more: true) } }
                .disabled(loading || busy)
        }
    }

    private func openDetail(_ task: InboxTask, client: InboxClient) {
        guard !busy, path.isEmpty, opening?.task.id != task.id else { return }
        cancelAutoplay()
        guard task.isInLibrary, session?.client.emby != nil else {
            opening = nil
            path.append(.task(task.id))
            return
        }
        opening = DetailRequest(task: task, client: client, importID: inbox.importID)
    }

    private func resolveDetail(_ request: DetailRequest) async {
        guard !Task.isCancelled, opening?.id == request.id else { return }
        defer { if opening?.id == request.id { opening = nil } }
        let task = request.task
        let match = try? await inbox.resolveEmbyFilm(for: task, client: request.client, session: session)
        guard !Task.isCancelled, opening?.id == request.id, inbox.importID == request.importID,
              inbox.client === request.client, session?.erased == false, path.isEmpty,
              !selecting, !settings, !busy, confirmation == nil,
              let index = items.firstIndex(where: { $0.id == task.id }),
              items[index].isInLibrary,
              items[index].embyItemId == task.embyItemId || items[index].embyItemId == match?.task.embyItemId else { return }
        if let match, !match.task.embyItemId.isEmpty, task.embyItemId.isEmpty { items[index] = match.task }
        if let film = match?.film { path.append(.film(film)) }
        else { path.append(.task(task.id)) }
    }

    private func playButton(_ task: InboxTask) -> some View {
        Button { startPlayback(task) } label: {
            Group {
                if quickPlay?.id == task.id { ProgressView().controlSize(.small).tint(.white) }
                else { Image(systemName: "play.fill").font(.caption.bold()).foregroundStyle(.white) }
            }
            .frame(width: 29, height: 29)
            .background(.black.opacity(0.56), in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("播放 \(task.title)")
    }

    @ViewBuilder
    private func menu(_ task: InboxTask, client: InboxClient) -> some View {
        if task.isInLibrary {
            Button("查看 Emby 详情", systemImage: "film") { openDetail(task, client: client) }
        }
        if task.canQuickPlay {
            Button(task.isInLibrary ? "在 Emby 播放" : "播放", systemImage: "play.fill") { startPlayback(task) }
        }
        if InboxTaskAction.promote.allows(task) {
            Button("转入 Emby", systemImage: "square.and.arrow.down.on.square") {
                confirmation = InboxBatch(.promote, tasks: [task], client: client)
            }
        }
        if InboxTaskAction.rescrape.allows(task) {
            Button("重新刮削", systemImage: "arrow.clockwise") {
                run(InboxBatch(.rescrape, tasks: [task], client: client))
            }
        }
        Button("多选", systemImage: "checkmark.circle") { select(task.id) }
        if InboxTaskAction.delete.allows(task) {
            Button("删除", systemImage: "trash", role: .destructive) {
                confirmation = InboxBatch(.delete, tasks: [task], client: client)
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if progress != nil || selecting || result != nil {
            Group {
                if let progress {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(progress).monospacedDigit()
                    }
                } else if selecting, let client = inbox.client {
                    let tasks = items.filter { selectedIDs.contains($0.id) }
                    InboxSelectionBar(tasks: tasks, client: client) { batch in
                        if batch.action == .rescrape { run(batch) }
                        else { confirmation = batch }
                    }
                } else if let result {
                    Text(result).task(id: result) {
                        do { try await Task.sleep(for: .seconds(5)) } catch { return }
                        self.result = nil
                    }
                }
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).frame(minHeight: 50)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    private func select(_ id: String? = nil) {
        opening = nil
        editing = false
        cancelAutoplay()
        result = nil
        selectedIDs = Set([id].compactMap { $0 })
        selecting = true
    }

    private func endSelection() {
        selecting = false
        selectedIDs.removeAll()
        confirmation = nil
    }

    private func run(_ batch: InboxBatch) {
        guard !busy, inbox.client === batch.client, !batch.ids.isEmpty else { return }
        opening = nil
        loadID = UUID()
        loading = false
        cancelAutoplay()
        result = nil
        progress = "正在处理 0/\(batch.ids.count)…"
        Task {
            var completed = 0
            for (index, id) in batch.ids.enumerated() {
                guard inbox.client === batch.client, session?.erased != true else { return }
                progress = "正在处理 \(index + 1)/\(batch.ids.count)…"
                guard let item = items.first(where: { $0.id == id }), batch.action.allows(item) else { continue }
                do {
                    let updated = try await batch.action.apply(id: id, client: batch.client)
                    guard inbox.client === batch.client else { return }
                    if let updated {
                        replace(updated)
                    } else {
                        items.removeAll { $0.id == id }
                        selectedIDs.remove(id)
                        total = max(0, total - 1)
                    }
                    completed += 1
                } catch {
                    guard inbox.client === batch.client else { return }
                }
            }
            endSelection()
            progress = nil
            result = batch.summary(completed: completed)
            acceptIncomingAction()
            await refresh()
        }
    }

    private func acceptIncomingAction() {
        guard !Task.isCancelled, session?.erased != true else { return }
        acceptImport()
        acceptPlayTask()
    }

    private func acceptImport() {
        guard let incoming = inbox.pendingImportText, let client = inbox.client,
              client.id == historyClientID, progress == nil else { return }
        inbox.pendingImportText = nil
        settings = false
        endSelection()
        quickPlay = nil
        text = incoming
        submit()
    }

    private func cancelAutoplay() {
        incomingPlayTaskID = nil
        playLinkID = nil
        pendingPlayID = nil
    }

    private func acceptPlayTask() {
        guard let taskID = inbox.pendingPlayTaskID, let client = inbox.client,
              client.id == historyClientID, progress == nil else { return }
        inbox.pendingPlayTaskID = nil
        settings = false
        editing = false
        opening = nil
        endSelection()
        submission = nil
        quickPlay = nil
        pendingPlayID = nil
        importError = nil
        options = InboxListOptions()
        // A second shortcut can target the same task while the first one is resolving.
        playLinkID = inbox.importID
        incomingPlayTaskID = taskID
    }

    private func playIncomingTask(id: String, linkID: UUID, client: InboxClient) async {
        let previous = session?.playerID
        let previousInbox = inbox.playerID
        func isCurrent() -> Bool {
            !Task.isCancelled && inbox.client === client && client.id == historyClientID
                && inbox.importID == linkID && playLinkID == linkID && incomingPlayTaskID == id
                && session?.erased != true && session?.playerID == previous && inbox.playerID == previousInbox
        }
        defer {
            if playLinkID == linkID {
                incomingPlayTaskID = nil
                if pendingPlayID == nil { playLinkID = nil }
            }
        }
        guard isCurrent() else { return }
        do {
            var task = try await client.task(id: id)
            guard isCurrent() else { return }
            guard task.id == id else { throw BeachError("返回的任务标识不匹配。") }
            task.stream = nil
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index] = task
            } else if task.matches(filter: listQuery.filter, query: listQuery.query) {
                items.insert(task, at: 0)
            }
            if task.isInLibrary {
                try await inbox.playInEmby(task, client: client, session: session, automatic: false,
                                           shouldContinue: isCurrent, dismissInbox: dismissInbox)
            } else if task.playable {
                try await play(task, stream: nil, client: client, shouldContinue: isCurrent)
            } else if task.importing {
                pendingPlayID = id
            } else if task.status == "failed" {
                importError = task.errorMessage.isEmpty ? "导入失败，请稍后重试。" : task.errorMessage
            } else if !task.errorMessage.isEmpty {
                importError = task.errorMessage
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            importError = readableError(error)
        }
    }

    private func submit() {
        opening = nil
        cancelAutoplay()
        guard InboxImportLink.containsSupportedLink(text) else {
            importError = "没有找到磁力或 ed2k 链接。"
            return
        }
        editing = false
        importError = nil
        options = InboxListOptions()
        submission = text
    }

    private func startPlayback(_ task: InboxTask) {
        guard !busy else { return }
        opening = nil
        cancelAutoplay()
        importError = nil
        quickPlay = task
    }

    private func playNow(_ task: InboxTask, client: InboxClient) async {
        guard quickPlay?.id == task.id, !Task.isCancelled else { return }
        defer { if !Task.isCancelled { quickPlay = nil } }
        do {
            if task.isInLibrary {
                try await inbox.playInEmby(task, client: client, session: session,
                                           shouldContinue: { quickPlay?.id == task.id }, dismissInbox: dismissInbox)
            } else {
                try await play(task, stream: nil, client: client, shouldContinue: { quickPlay?.id == task.id })
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, inbox.client === client else { return }
            result = readableError(error)
        }
    }

    private func dismissInbox() {
        if isSheet { inbox.showingInbox = false }
    }

    private func autoplayEmby(_ task: InboxTask, client: InboxClient, pendingID: String? = nil) async {
        let linkID = playLinkID
        func isCurrent() -> Bool {
            pendingPlayID == pendingID && playLinkID == linkID && (linkID == nil || inbox.importID == linkID)
        }
        do {
            try await inbox.playInEmby(task, client: client, session: session, automatic: linkID == nil,
                                       shouldContinue: isCurrent, dismissInbox: dismissInbox)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, inbox.client === client, isCurrent() else { return }
            importError = readableError(error)
        }
    }

    private func importLink(_ value: String) async {
        guard let client = inbox.client else { return }
        let previous = session?.playerID
        defer { if !Task.isCancelled { submission = nil } }
        do {
            var task = try await client.importLink(value)
            guard !Task.isCancelled, inbox.client === client, submission == value else { return }
            guard session?.playerID == previous else { await refresh(); return }
            let stream = task.stream
            task.stream = nil
            text = ""
            loadID = UUID()
            loading = false
            items.removeAll { $0.id == task.id }
            items.insert(task, at: 0)
            if task.isInLibrary {
                await autoplayEmby(task, client: client)
            } else if task.playable {
                try await play(task, stream: stream, client: client, shouldContinue: { submission == value })
            } else if task.importing {
                pendingPlayID = task.id
            }
            await refresh()
        } catch {
            guard !Task.isCancelled, inbox.client === client else { return }
            importError = readableError(error)
            await refresh()
        }
    }

    private func play(_ task: InboxTask, stream: InboxStream?, client: InboxClient,
                      shouldContinue: () -> Bool = { true }) async throws {
        let previous = session?.playerID
        let resolved: InboxStream
        if let stream { resolved = stream }
        else { resolved = try await client.stream(id: task.id) }
        guard !Task.isCancelled, inbox.client === client, session?.playerID == previous, shouldContinue() else { return }
        let request = InboxPlaybackRequest(item: InboxItem(task: task, client: client), stream: resolved)
        if isSheet { localPlayback = request }
        else { await inbox.play(request, session: session, shouldContinue: shouldContinue) }
    }

    private func pollAutoplay(id: String, client: InboxClient) async {
        let linkID = playLinkID
        let previous = session?.playerID
        let previousInbox = inbox.playerID
        func stillPending() -> Bool {
            guard pendingPlayID == id, inbox.client === client, playLinkID == linkID,
                  linkID == nil || inbox.importID == linkID else { return false }
            guard session?.playerID == previous, inbox.playerID == previousInbox else {
                cancelAutoplay()
                return false
            }
            return !Task.isCancelled
        }
        while pendingPlayID == id && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard stillPending() else { return }
            do {
                let task = try await client.task(id: id)
                guard stillPending() else { return }
                guard task.id == id else { throw BeachError("返回的任务标识不匹配。") }
                replace(task)
                if task.isInLibrary {
                    await autoplayEmby(task, client: client, pendingID: id)
                } else if task.playable {
                    let stream = try await client.stream(id: id)
                    guard stillPending() else { return }
                    try await play(task, stream: stream, client: client, shouldContinue: stillPending)
                } else if task.importing {
                    continue
                } else if task.status == "failed" {
                    importError = task.errorMessage.isEmpty ? "导入失败，请稍后重试。" : task.errorMessage
                } else if !task.errorMessage.isEmpty {
                    importError = task.errorMessage
                }
            } catch {
                guard stillPending() else { return }
                importError = readableError(error)
            }
            guard !Task.isCancelled, pendingPlayID == id, inbox.client === client, playLinkID == linkID else { return }
            cancelAutoplay()
            // Clearing pendingPlayID cancels this task. Let the list own the refresh.
            refreshNonce &+= 1
        }
    }

    private func resetHistory() {
        opening = nil
        loadID = UUID()
        items = []
        total = 0
        loaded = false
        loading = false
        historyError = nil
        endSelection()
    }

    private func replace(_ task: InboxTask) {
        guard let index = items.firstIndex(where: { $0.id == task.id }) else { return }
        let requested = listQuery
        if task.matches(filter: requested.filter, query: requested.query) {
            items[index] = task
        } else {
            items.remove(at: index)
            selectedIDs.remove(task.id)
            total = max(0, total - 1)
        }
    }

    private func refresh(more: Bool = false) async {
        guard !Task.isCancelled, let client = inbox.client, historyClientID == client.id, progress == nil else { return }
        let requested = listQuery
        let revision = UUID()
        loadID = revision
        loading = true
        defer { if loadID == revision { loading = false } }
        do {
            try InboxListOptions.validateTrimmedQuery(requested.query)
            let limit = max(50, items.count + (more ? 50 : 0))
            let page = try await client.history(limit: limit, options: requested)
            guard !Task.isCancelled, inbox.client === client, loadID == revision, listQuery == requested else { return }
            items = page.items
            total = page.total
            stats = page.stats
            selectedIDs.formIntersection(items.map(\.id))
            historyError = nil
            loaded = true
        } catch {
            guard !Task.isCancelled, inbox.client === client, loadID == revision, listQuery == requested else { return }
            historyError = readableError(error)
        }
    }
}

private struct InboxBatch {
    let action: InboxTaskAction
    let ids: [String]
    let client: InboxClient

    init(_ action: InboxTaskAction, tasks: [InboxTask], client: InboxClient) {
        self.action = action
        self.ids = tasks.filter(action.allows).map(\.id)
        self.client = client
    }

    func summary(completed: Int) -> String {
        let summary: String
        switch action {
        case .promote: summary = "已提交 \(completed) 部入库"
        case .rescrape: summary = "已提交 \(completed) 部重刮"
        case .delete: summary = "已删除 \(completed) 项"
        }
        return completed == ids.count ? summary : "\(summary) · \(ids.count - completed) 项未完成"
    }
}

private struct InboxSelectionBar: View {
    let tasks: [InboxTask]
    let client: InboxClient
    let perform: (InboxBatch) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("已选 \(tasks.count) 项").foregroundStyle(.secondary)
            Spacer(minLength: 0)
            action(.promote, label: "入库", icon: "square.and.arrow.down.on.square")
            if tasks.contains(where: InboxTaskAction.rescrape.allows) {
                action(.rescrape, label: "重刮", icon: "arrow.clockwise")
            }
            action(.delete, label: "删除", icon: "trash")
        }
        .font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
    }

    private func action(_ action: InboxTaskAction, label: String, icon: String) -> some View {
        let batch = InboxBatch(action, tasks: tasks, client: client)
        return Button(role: action == .delete ? .destructive : nil) {
            perform(batch)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.body)
                Text("\(label) (\(batch.ids.count))").monospacedDigit()
            }.frame(minHeight: 44)
        }
        .tint(action == .delete ? .red : Color.beachAccent)
        .disabled(batch.ids.isEmpty)
    }
}

@MainActor
private struct InboxImage: View {
    @Environment(BeachSession.self) private var session: BeachSession?
    let client: InboxClient
    let path: String?
    var edge: CGFloat = 420
    var placeholder: String?
    var libraryTask: InboxTask? = nil
    @State private var image: UIImage?
    private static let cache = NSCache<NSString, UIImage>()

    var body: some View {
        let path = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artworkKey = "\(client.id)/\(edge)/\(path)"
        let lookupKey = libraryTask.map {
            "\(session?.id.uuidString ?? "")/\($0.id)/\($0.embyItemId)/\($0.lookupCode)/\($0.updatedAt)"
        } ?? ""
        Color.secondary.opacity(0.1)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else {
                    VStack(spacing: 6) {
                        Image(systemName: "film").font(.title2)
                        if let placeholder {
                            Text(placeholder).font(.caption2.weight(.medium))
                                .lineLimit(1).padding(.horizontal, 6)
                        }
                    }.foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: [artworkKey, lookupKey]) {
                image = nil
                if !path.isEmpty, await load(key: artworkKey, fetch: {
                    try await client.artworkData(relativePath: path)
                }) { return }
                guard !Task.isCancelled, let libraryTask, let session, let emby = session.client.emby,
                      let itemID = await session.inboxPosterItemID(for: libraryTask, client: client),
                      !itemID.isEmpty, !session.erased, !Task.isCancelled else { return }
                let embyKey = "emby/\(session.id.uuidString)/\(itemID)/\(edge)"
                _ = await load(key: embyKey) { try await emby.inboxPoster(id: itemID) }
            }
    }

    private func load(key: String, fetch: () async throws -> Data) async -> Bool {
        guard !Task.isCancelled else { return false }
        if let cached = Self.cache.object(forKey: key as NSString) {
            image = cached
            return true
        }
        guard let data = try? await fetch(), !Task.isCancelled, let original = UIImage(data: data),
              let thumbnail = await original.byPreparingThumbnail(ofSize: CGSize(width: edge, height: edge)),
              !Task.isCancelled else { return false }
        Self.cache.totalCostLimit = 32 * 1024 * 1024
        Self.cache.setObject(thumbnail, forKey: key as NSString,
                             cost: Int(thumbnail.size.width * thumbnail.size.height * 4))
        image = thumbnail
        return true
    }
}

private struct InboxResourceCard: View {
    let stats: InboxStats
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        let local = InboxBytes.format(stats.localCacheBytes)
        VStack(alignment: .leading, spacing: 10) {
            layout {
                metric("临时占用", InboxBytes.format(stats.tempCloudBytes), "\(stats.counts.pending) 部待整理")
                if let space = stats.cloudSpace {
                    let usage = InboxBytes.format(space.usedBytes, compact: true)
                        + "/" + InboxBytes.format(space.totalBytes, compact: true)
                    metric("115 空间", "剩 " + InboxBytes.format(space.freeBytes), usage,
                           fraction: Double(space.usedBytes) / Double(max(1, space.totalBytes)))
                }
                if let quota = stats.offlineQuota {
                    metric("离线配额", "剩 \(quota.left)", "共 \(quota.total)")
                } else {
                    metric("本机缓存", local, "共 \(stats.counts.total) 条")
                }
            }
            if stats.offlineQuota != nil {
                Text("本机缓存 \(local) · 共 \(stats.counts.total) 条")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.09), lineWidth: 0.5) }
    }

    private func metric(_ title: String, _ value: String, _ detail: String, fraction: Double? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold))
            Text(detail).font(.caption2).foregroundStyle(.secondary)
            if let fraction {
                GeometryReader { proxy in
                    Capsule().fill(.primary.opacity(0.08))
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.beachAccent)
                                .frame(width: proxy.size.width * CGFloat(min(1, max(0, fraction))))
                        }
                }.frame(height: 3)
            }
        }
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct InboxBrowseBar: View {
    @Binding var options: InboxListOptions
    let counts: InboxCounts?
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(InboxFilter.allCases) { filter in
                            pill(filter)
                        }
                    }
                }
                Menu {
                    Picker("排序", selection: $options.sort) {
                        ForEach(InboxSort.allCases) { sort in Text(sort.label).tag(sort) }
                    }
                } label: {
                    Label(options.sort.label, systemImage: "arrow.up.arrow.down")
                        .font(.caption.weight(.medium)).lineLimit(1).fixedSize()
                }
                Button("搜索", systemImage: "magnifyingglass") {
                    searching.toggle()
                    if !searching { options.query = "" }
                    searchFocused = searching
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(searching ? Color.beachAccent : .secondary)
            }
            if searching || !options.query.isEmpty {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索番号或片名", text: $options.query)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($searchFocused).submitLabel(.search)
                    Button("关闭搜索", systemImage: "xmark.circle.fill") {
                        options.query = ""
                        searching = false
                    }.labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
                .font(.subheadline).padding(10)
                .background(.primary.opacity(0.06), in: Capsule())
            }
        }
    }

    private func pill(_ filter: InboxFilter) -> some View {
        let active = options.filter == filter
        let contrast = scheme == .dark ? Color.black : .white
        return Button { options.filter = filter } label: {
            HStack(spacing: 5) {
                Text(filter.label).font(.subheadline.weight(.medium))
                if let counts {
                    Text("\(counts[filter])").font(.caption2.bold()).monospacedDigit()
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background((active ? contrast : .primary).opacity(0.12), in: Capsule())
                }
            }
            .foregroundStyle(active ? contrast : .primary)
            .padding(.horizontal, 11).frame(minHeight: 32)
            .background(active ? Color.beachAccent : .primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct InboxPosterCard: View {
    let task: InboxTask
    let client: InboxClient
    let selecting: Bool
    let selected: Bool

    private var subtitle: String {
        if let code = task.metadata.code?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty { return code }
        if !task.embyCode.isEmpty { return task.embyCode }
        if task.playable && task.scrapeStatus == "failed" { return "刮削失败" }
        return task.linkKind == "magnet" ? "磁力链接" : "ed2k"
    }

    private var status: (label: String, color: Color) {
        if task.isInEmby { return ("Emby", .beachAccent) }
        if task.status == "promoted" { return ("已入库", .white.opacity(0.9)) }
        if task.status == "failed" || task.promotionFailed { return ("失败", .red) }
        if task.status == "offlining" { return ("离线 \(Int(progress))%", .white) }
        if task.playable && task.scrapeStatus == "failed" { return ("刮削失败", .red) }
        if task.scrapeStatus == "scraping" { return ("刮削中", .white) }
        if task.playable { return ("可播", .sea) }
        return (task.statusLabel, .white)
    }

    private var progress: Double { min(100, max(0, task.offlineProgress)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            cover
            Text(task.title)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.leading).lineLimit(2, reservesSpace: true)
            Text(subtitle).font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.beachAccent).lineLimit(1)
        }
        .contentShape(Rectangle())
    }

    private var cover: some View {
        RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                InboxImage(client: client, path: task.metadata.artwork?.poster, placeholder: subtitle,
                           libraryTask: task.isInLibrary ? task : nil)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 2) {
                    Text(status.label).foregroundStyle(status.color)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(.black.opacity(0.35), in: Capsule())
                    Spacer(minLength: 0)
                    if task.videoSize > 0 {
                        Text(InboxBytes.format(task.videoSize, compact: true))
                    } else if let seconds = task.metadata.runtimeSeconds, seconds > 0 {
                        Text(PlaybackGeometry.timestamp(Double(seconds)))
                    }
                }
                .font(.caption2.bold()).monospacedDigit().foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(7).padding(.top, 12)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .bottomLeading) {
                if task.status == "offlining" {
                    GeometryReader { proxy in
                        Color.sea.frame(width: proxy.size.width * CGFloat(progress / 100))
                    }.frame(height: 3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                if selecting {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(selected ? Color.beachAccent : .white)
                        .background(.black.opacity(0.48), in: Circle())
                        .frame(width: 44, height: 44).accessibilityHidden(true)
                }
            }
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.beachAccent, lineWidth: 2) }
            }
    }
}

private struct InboxCode: View {
    let code: String?

    var body: some View {
        if let code, !code.isEmpty {
            Text(code).font(.caption.bold()).lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .overlay { RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.5)) }
        }
    }
}

struct InboxStatus: View {
    let task: InboxTask
    var compact = false

    private var color: Color {
        if task.isInEmby { return .beachAccent }
        if task.status == "failed" || task.promotionFailed { return .red }
        if task.importing || task.status == "promoting" { return .orange }
        return .beachAccent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(task.statusLabel)
                .font(compact ? .caption2.weight(.medium) : .caption.weight(.medium))
                .foregroundStyle(color)
                .padding(.vertical, compact ? 2 : 3).padding(.horizontal, compact ? 6 : 8)
                .background(color.opacity(0.12), in: Capsule())
            if !task.isInEmby && task.status == "offlining" {
                ProgressView(value: task.offlineProgress, total: 100).tint(color)
            }
        }
    }
}

struct InboxPlaybackRequest: Identifiable {
    let id = UUID()
    let item: InboxItem
    let stream: InboxStream
}

@Observable @MainActor
final class InboxItem {
    let client: InboxClient
    private(set) var task: InboxTask
    private(set) var busy = false
    private(set) var deleted = false
    var failure: String?
    private var revision = UUID()

    init(task: InboxTask, client: InboxClient) {
        self.task = task
        self.client = client
    }

    func refresh() async {
        guard !busy, !deleted else { return }
        let request = UUID()
        revision = request
        do {
            let updated = try await client.task(id: task.id)
            guard !Task.isCancelled, revision == request else { return }
            task = updated
            failure = nil
        } catch {
            if !Task.isCancelled, revision == request { failure = readableError(error) }
        }
    }

    func poll() async {
        while task.needsRefresh && !Task.isCancelled && !deleted {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await refresh()
        }
    }

    func perform(_ action: InboxTaskAction) async {
        guard !busy, !deleted else { return }
        guard action.allows(task) || (action == .promote && task.promotionFailed) else { return }
        busy = true
        revision = UUID()
        failure = nil
        defer { busy = false }
        do {
            if let updated = try await action.apply(id: task.id, client: client) { task = updated }
            else { deleted = true }
        } catch { failure = readableError(error) }
    }
}

@MainActor
struct InboxTaskActions: View {
    let item: InboxItem
    var compact = false
    var beforeDelete: () -> Void = {}
    let onDeleted: () -> Void
    @State private var promoting = false
    @State private var deleting = false

    private var promotionLabel: String { item.task.promotionFailed ? "重试转入 Emby" : "转入 Emby" }
    private var canPromote: Bool { InboxTaskAction.promote.allows(item.task) || item.task.promotionFailed }

    var body: some View {
        HStack(spacing: compact ? 8 : 14) {
            if item.busy { ProgressView().controlSize(compact ? .mini : .small) }
            if canPromote {
                Button(promotionLabel) { promoting = true }
            } else if !item.task.isInEmby && ["promoting", "promoted"].contains(item.task.status) {
                InboxStatus(task: item.task, compact: compact)
            }
            if InboxTaskAction.delete.allows(item.task) {
                Button("删除", role: .destructive) { deleting = true }.tint(.red)
            }
        }
        .font(compact ? .caption.weight(.medium) : .subheadline.weight(.medium))
        .controlSize(compact ? .mini : .regular)
        .disabled(item.busy || item.deleted)
        .alert("\(promotionLabel)？", isPresented: $promoting) {
            Button(promotionLabel) {
                guard canPromote else { return }
                Task { await item.perform(.promote) }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("转入后，影片将由 Emby 媒体库管理，无法在临时历史中删除。") }
        .alert("删除临时任务？", isPresented: $deleting) {
            Button("删除", role: .destructive) {
                guard InboxTaskAction.delete.allows(item.task), !item.busy else { return }
                beforeDelete()
                Task {
                    await item.perform(.delete)
                    if item.deleted { onDeleted() }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(item.task.isInEmby ? "将清除这条临时历史，Emby 中的影片会保留。"
                 : "将删除临时 STRM、刮削缓存及 115 临时目录中的文件，是否确认？")
        }
    }
}

@MainActor
private struct InboxEmbyActions: View {
    @Environment(InboxCoordinator.self) private var inbox
    @Environment(BeachSession.self) private var session: BeachSession?
    let item: InboxItem
    let onPlay: () -> Void
    let onFilm: (Film) -> Void
    let onDeleted: () -> Void
    private enum Action { case detail, play }
    @State private var resolving: Action?
    @State private var lookupError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                lookupError = nil
                resolving = .detail
            } label: {
                if resolving == .detail { ProgressView() }
                else { Label("打开 Emby 详情", systemImage: "film") }
            }
            .buttonStyle(.bordered)
            HStack(spacing: 14) {
                Button {
                    lookupError = nil
                    resolving = .play
                } label: {
                    if resolving == .play { ProgressView() }
                    else { Label("在 Emby 播放", systemImage: "play.fill") }
                }
                .buttonStyle(.borderedProminent)
                InboxTaskActions(item: item, onDeleted: onDeleted)
                    .buttonStyle(.bordered)
            }
            if let failure = lookupError ?? item.failure {
                Text(failure).font(.callout).foregroundStyle(.red)
            }
        }
        .disabled(resolving != nil || item.busy || item.deleted)
        .task(id: resolving) {
            guard let action = resolving else { return }
            defer { resolving = nil }
            do {
                guard session?.client.emby != nil else { throw BeachError("请先连接 Emby 媒体库。") }
                switch action {
                case .play:
                    try await inbox.playInEmby(item.task, client: item.client, session: session, dismissInbox: onPlay)
                case .detail:
                    let match = try await inbox.resolveEmbyFilm(for: item.task, client: item.client, session: session)
                    guard let film = match.film else { throw BeachError("当前 Emby 库未找到对应影片，请在扫描完成后重试。") }
                    onFilm(film)
                }
            } catch is CancellationError {
                return
            } catch {
                lookupError = readableError(error)
            }
        }
    }
}

@MainActor
struct InboxDetailView: View {
    @Environment(InboxCoordinator.self) private var inbox
    @Environment(BeachSession.self) private var session: BeachSession?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var item: InboxItem
    @State private var localPlayback: InboxPlaybackRequest?
    @State private var resolving = false
    let isSheet: Bool
    let onEmbyPlay: () -> Void
    let onFilm: (Film) -> Void

    init(task: InboxTask, client: InboxClient, isSheet: Bool,
         onEmbyPlay: @escaping () -> Void, onFilm: @escaping (Film) -> Void) {
        _item = State(initialValue: InboxItem(task: task, client: client))
        self.isSheet = isSheet
        self.onEmbyPlay = onEmbyPlay
        self.onFilm = onFilm
    }

    private var task: InboxTask { item.task }
    private var metadata: InboxMetadata { task.metadata }
    private var polling: Bool {
        task.needsRefresh && phase == .active && localPlayback == nil && inbox.playing?.item !== item
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let fanart = metadata.artwork?.fanart {
                    InboxImage(client: item.client, path: fanart, edge: 1280)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                }
                VStack(alignment: .leading, spacing: 18) {
                    header
                    actions
                    if !task.isInLibrary, let failure = item.failure { Text(failure).foregroundStyle(.red).font(.callout) }
                    if !task.errorMessage.isEmpty { Text(task.errorMessage).foregroundStyle(.red).font(.callout) }
                    if task.scrapeStatus == "failed", !task.scrapeError.isEmpty {
                        Text(task.scrapeError).foregroundStyle(.secondary).font(.callout)
                    }
                    details
                }.padding(.horizontal)
            }.padding(.vertical)
        }
        .beachBackground()
        .navigationTitle("临时详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { await item.refresh() }
        .task(id: polling) { if polling { await item.poll() } }
        .refreshable { await item.refresh() }
        .onChange(of: item.deleted) { _, deleted in
            if deleted && !isSheet { dismiss() }
        }
        .task(id: resolving) {
            guard resolving else { return }
            defer { resolving = false }
            let previous = session?.playerID
            do {
                let stream = try await item.client.stream(id: task.id)
                guard !Task.isCancelled, session?.playerID == previous, item.task.playable,
                      !item.task.isInLibrary, !item.deleted, inbox.client === item.client else { return }
                let request = InboxPlaybackRequest(item: item, stream: stream)
                if isSheet { localPlayback = request }
                else { await inbox.play(request, session: session) }
            } catch {
                if !Task.isCancelled { item.failure = readableError(error) }
            }
        }
        .fullScreenCover(item: $localPlayback, onDismiss: {
            if item.deleted { dismiss() }
        }) { request in
            InboxPlayerView(item: item, stream: request.stream)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            InboxImage(client: item.client, path: metadata.artwork?.poster,
                       libraryTask: task.isInLibrary ? task : nil)
                .frame(width: 104, height: 154).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 8) {
                Text(task.title).font(.title3.bold())
                if let original = metadata.originalTitle, !original.isEmpty, original != task.title {
                    Text(original).font(.subheadline).foregroundStyle(.secondary)
                }
                InboxCode(code: metadata.code ?? task.embyCode)
                if !facts.isEmpty { Text(facts).font(.subheadline).foregroundStyle(.secondary) }
                if task.isInEmby || !["promoting", "promoted"].contains(task.status) { InboxStatus(task: task) }
            }
        }
    }

    private var facts: String {
        var values: [String] = []
        if let year = metadata.year, !year.isEmpty { values.append(year) }
        if let runtime = metadata.runtimeSeconds, runtime > 0 {
            values.append(PlaybackGeometry.timestamp(Double(runtime)))
        }
        if let rating = metadata.rating, rating > 0 { values.append(String(format: "%.1f 分", rating)) }
        return values.joined(separator: " · ")
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if task.isInLibrary {
                InboxEmbyActions(item: item, onPlay: {
                    onEmbyPlay()
                    dismiss()
                }, onFilm: onFilm, onDeleted: { if isSheet { dismiss() } })
            } else if task.playable {
                Button {
                    resolving = true
                } label: {
                    HStack {
                        if resolving { ProgressView() }
                        else { Label("立即播放", systemImage: "play.fill") }
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            if !task.isInLibrary {
                InboxTaskActions(item: item, onDeleted: { if isSheet { dismiss() } })
                    .buttonStyle(.bordered)
            }
            if InboxTaskAction.rescrape.allows(task) {
                Button("重新刮削", systemImage: "arrow.clockwise") { Task { await item.perform(.rescrape) } }
            }
        }.disabled(resolving || item.busy)
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let studio = metadata.studio, !studio.isEmpty { LabeledContent("片商", value: studio) }
            if let series = metadata.series, !series.isEmpty { LabeledContent("系列", value: series) }
            if let date = metadata.releaseDate, !date.isEmpty { LabeledContent("发行日期", value: date) }
            if task.videoSize > 0 {
                LabeledContent("文件大小", value: ByteCountFormatter.string(fromByteCount: task.videoSize, countStyle: .file))
            }
            if !task.videoFilename.isEmpty { Text(task.videoFilename).font(.caption).foregroundStyle(.secondary) }
        }.font(.subheadline)
        chips("演员", values: metadata.actors)
        chips("标签", values: metadata.tags)
        if let summary = metadata.summary, !summary.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("简介").font(.headline)
                Text(summary).font(.body).textSelection(.enabled)
            }
        }
        if let stills = metadata.artwork?.stills, !stills.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("剧照").font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(stills, id: \.self) { path in
                            InboxImage(client: item.client, path: path, edge: 800)
                                .frame(width: 232, height: 142).clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func chips(_ title: String, values: [String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(values.indices, id: \.self) { index in
                            Text(values[index]).font(.subheadline)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                }
            }
        }
    }
}
