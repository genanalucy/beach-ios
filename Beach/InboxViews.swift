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
        .navigationTitle("临时导入服务")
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

@MainActor
struct InboxView: View {
    @Environment(InboxCoordinator.self) private var inbox
    @Environment(BeachSession.self) private var session: BeachSession?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var text = ""
    @State private var submission: String?
    @State private var pendingPlayID: String?
    @State private var closeAfterDetail = false
    @State private var items: [InboxTask] = []
    @State private var total = 0
    @State private var loaded = false
    @State private var historyClientID: UUID?
    @State private var loadID = UUID()
    @State private var historyError: String?
    @State private var importError: String?
    @State private var playback: InboxPlaybackRequest?
    @FocusState private var editing: Bool
    var isSheet = false

    private var canPoll: Bool {
        phase == .active && playback == nil && inbox.client != nil && historyClientID == inbox.client?.id
    }

    private var shouldPollHistory: Bool {
        canPoll && items.contains { $0.id != pendingPlayID && $0.needsRefresh }
    }

    var body: some View {
        List {
            if inbox.client == nil {
                Section {
                    NavigationLink { InboxSettingsView() } label: {
                        Label(inbox.loadError ?? "配置临时导入服务", systemImage: "bolt.horizontal.circle")
                    }
                }
            }
            Section { input }
            if let client = inbox.client, historyClientID == client.id {
                Section("临时历史") { history(client) }
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("磁力 / 临时导入")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { InboxSettingsView() } label: { Label("临时导入服务", systemImage: "gearshape") }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            if closeAfterDetail { dismissInbox() }
            else { inbox.reloadIfNeeded() }
        }
        .onChange(of: phase) { _, value in
            if value == .active { inbox.reloadIfNeeded() }
        }
        .task(id: inbox.client?.id) {
            if historyClientID != inbox.client?.id {
                historyClientID = inbox.client?.id
                items = []
                total = 0
                loaded = false
                historyError = nil
                importError = nil
                pendingPlayID = nil
                submission = nil
            }
            if isSheet, let incoming = inbox.pendingImportText {
                text = incoming
                if inbox.client != nil {
                    inbox.pendingImportText = nil
                    submit()
                }
            }
            await refresh()
        }
        .task(id: submission) {
            if let submission { await importLink(submission) }
        }
        .task(id: canPoll ? pendingPlayID : nil) {
            guard canPoll, let id = pendingPlayID, let client = inbox.client else { return }
            await pollAutoplay(id: id, client: client)
        }
        .task(id: shouldPollHistory) {
            guard shouldPollHistory else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await refresh()
            }
        }
        .refreshable { await refresh() }
        .fullScreenCover(item: $playback, onDismiss: { Task { await refresh() } }) { request in
            InboxPlayerView(item: request.item, stream: request.stream)
        }
        .onDisappear {
            pendingPlayID = nil
            submission = nil
        }
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("magnet:?、ed2k:// 或分享文字", text: $text, axis: .vertical)
                .lineLimit(2...5)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($editing)
            HStack {
                PasteButton(payloadType: String.self) { values in
                    text = values.joined(separator: "\n")
                    guard InboxImportLink.containsSupportedLink(text) else {
                        importError = "剪贴板中没有可用的链接。"
                        return
                    }
                    importError = nil
                    if inbox.client != nil { submit() }
                }
                .buttonStyle(.borderless)
                Spacer()
                Button(action: submit) {
                    if submission != nil { ProgressView().controlSize(.small) }
                    else { Label("导入并播放", systemImage: "play.fill") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(inbox.client == nil || !InboxImportLink.containsSupportedLink(text))
            }
            .font(.subheadline)
            if let importError { Text(importError).font(.footnote).foregroundStyle(.red) }
            if pendingPlayID != nil {
                Button("取消自动播放", systemImage: "xmark.circle") { pendingPlayID = nil }
                    .font(.footnote).buttonStyle(.borderless)
            }
        }
        .disabled(submission != nil)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func history(_ client: InboxClient) -> some View {
        if let historyError {
            RetryStrip(message: historyError) { await refresh() }
        } else if items.isEmpty {
            if loaded {
                ContentUnavailableView("还没有临时任务", systemImage: "tray")
            } else { ProgressView().frame(maxWidth: .infinity) }
        }
        ForEach(items) { task in
            NavigationLink {
                InboxDetailView(task: task, client: client, onEmbyPlay: { closeAfterDetail = true })
            } label: {
                InboxRow(task: task, client: client)
            }
            if task.isInEmby {
                InboxEmbyActions(item: InboxItem(task: task, client: client), onPlay: dismissInbox) {
                    loadID = UUID()
                    items.removeAll { $0.id == task.id }
                    total = max(0, total - 1)
                }
                .id(task.updatedAt)
                .disabled(submission != nil || pendingPlayID == task.id)
            }
        }
        if items.count < total {
            Button("加载更多") { Task { await refresh(more: true) } }.buttonStyle(.borderless)
        }
    }

    private func submit() {
        editing = false
        pendingPlayID = nil
        importError = nil
        submission = text
    }

    private func dismissInbox() {
        if isSheet { inbox.showingInbox = false }
        else { dismiss() }
    }

    private func autoplayEmby(_ task: InboxTask, client: InboxClient) async {
        do {
            try await inbox.playInEmby(task, client: client, session: session, automatic: true, dismissInbox: dismissInbox)
        } catch is CancellationError {
            return
        } catch {
            importError = readableError(error)
        }
    }

    private func importLink(_ value: String) async {
        guard let client = inbox.client else { return }
        defer { if !Task.isCancelled { submission = nil } }
        do {
            var task = try await client.importLink(value)
            guard !Task.isCancelled, inbox.client === client else { return }
            let stream = task.stream
            task.stream = nil
            text = ""
            loadID = UUID()
            items.removeAll { $0.id == task.id }
            items.insert(task, at: 0)
            if task.isInEmby {
                await autoplayEmby(task, client: client)
            } else if task.playable {
                try await play(task, stream: stream, client: client)
            } else if task.importing {
                pendingPlayID = task.id
            }
        } catch {
            guard !Task.isCancelled, inbox.client === client else { return }
            importError = readableError(error)
            await refresh()
        }
    }

    private func play(_ task: InboxTask, stream: InboxStream?, client: InboxClient) async throws {
        let resolved: InboxStream
        if let stream { resolved = stream }
        else { resolved = try await client.stream(id: task.id) }
        guard !Task.isCancelled, inbox.client === client else { return }
        playback = InboxPlaybackRequest(item: InboxItem(task: task, client: client), stream: resolved)
    }

    private func pollAutoplay(id: String, client: InboxClient) async {
        while pendingPlayID == id && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard pendingPlayID == id, inbox.client === client else { return }
            do {
                let task = try await client.task(id: id)
                guard !Task.isCancelled, pendingPlayID == id, inbox.client === client else { return }
                if let index = items.firstIndex(where: { $0.id == id }) { items[index] = task }
                if task.isInEmby {
                    await autoplayEmby(task, client: client)
                } else if task.playable {
                    let stream = try await client.stream(id: id)
                    guard !Task.isCancelled, pendingPlayID == id, inbox.client === client else { return }
                    try await play(task, stream: stream, client: client)
                } else if task.importing {
                    continue
                } else if !task.errorMessage.isEmpty {
                    importError = task.errorMessage
                }
            } catch {
                guard !Task.isCancelled, pendingPlayID == id, inbox.client === client else { return }
                importError = readableError(error)
            }
            pendingPlayID = nil
        }
    }

    private func refresh(more: Bool = false) async {
        guard let client = inbox.client else { return }
        let revision = UUID()
        loadID = revision
        do {
            var rows: [InboxTask] = []
            var count = 0
            let limit = max(50, items.count + (more ? 50 : 0))
            repeat {
                let page = try await client.tasks(limit: min(200, limit - rows.count), offset: rows.count)
                guard !Task.isCancelled, inbox.client === client, loadID == revision else { return }
                rows += page.items
                count = page.total
                if page.items.isEmpty { break }
            } while rows.count < min(count, limit)
            var seen = Set<String>()
            items = rows.filter { seen.insert($0.id).inserted }
            total = count
            historyError = nil
            loaded = true
        } catch {
            guard !Task.isCancelled, inbox.client === client, loadID == revision else { return }
            historyError = readableError(error)
        }
    }
}

@MainActor
private struct InboxImage: View {
    let client: InboxClient
    let path: String?
    var edge: CGFloat = 420
    @State private var image: UIImage?
    private static let cache = NSCache<NSString, UIImage>()

    var body: some View {
        let key = "\(client.id)/\(edge)/\(path ?? "")"
        Color.secondary.opacity(0.1)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: "film").foregroundStyle(.secondary) }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: key) {
                image = Self.cache.object(forKey: key as NSString)
                guard image == nil, let path,
                      let data = try? await client.artworkData(relativePath: path),
                      !Task.isCancelled, let original = UIImage(data: data),
                      let thumbnail = await original.byPreparingThumbnail(ofSize: CGSize(width: edge, height: edge)),
                      !Task.isCancelled else { return }
                Self.cache.totalCostLimit = 32 * 1024 * 1024
                Self.cache.setObject(thumbnail, forKey: key as NSString,
                                     cost: Int(thumbnail.size.width * thumbnail.size.height * 4))
                image = thumbnail
            }
    }
}

private struct InboxRow: View {
    let task: InboxTask
    let client: InboxClient

    var body: some View {
        HStack(spacing: 12) {
            InboxImage(client: client, path: task.metadata.artwork?.poster)
                .frame(width: 60, height: 88).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 6) {
                Text(task.title).font(.headline).lineLimit(2)
                HStack {
                    InboxCode(code: task.metadata.code ?? task.embyCode)
                    if task.videoSize > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: task.videoSize, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                InboxStatus(task: task)
            }
        }.padding(.vertical, 4)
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

    private var color: Color {
        if task.isInEmby { return .beachAccent }
        if task.status == "failed" || task.promotionFailed { return .red }
        if task.importing || task.status == "promoting" { return .orange }
        return .beachAccent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(task.statusLabel).font(.caption.weight(.medium)).foregroundStyle(color)
                .padding(.vertical, 3).padding(.horizontal, 8).background(color.opacity(0.12), in: Capsule())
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

    enum Action { case promote, delete, rescrape }

    func perform(_ action: Action) async {
        guard !busy, !deleted else { return }
        busy = true
        revision = UUID()
        failure = nil
        defer { busy = false }
        do {
            switch action {
            case .promote: task = try await client.promote(id: task.id)
            case .rescrape: task = try await client.rescrape(id: task.id)
            case .delete:
                guard task.canDelete else { return }
                try await client.delete(id: task.id)
                deleted = true
            }
        } catch { failure = readableError(error) }
    }
}

@MainActor
struct InboxTaskActions: View {
    let item: InboxItem
    var beforeDelete: () -> Void = {}
    let onDeleted: () -> Void
    @State private var promoting = false
    @State private var deleting = false

    private var promotionLabel: String { item.task.promotionFailed ? "重试转入 Emby" : "转入 Emby" }
    private var canPromote: Bool { !item.task.isInEmby && (item.task.canPromote || item.task.promotionFailed) }

    var body: some View {
        HStack(spacing: 14) {
            if item.busy { ProgressView().controlSize(.small) }
            if canPromote {
                Button(promotionLabel) { promoting = true }
            } else if !item.task.isInEmby && ["promoting", "promoted"].contains(item.task.status) {
                InboxStatus(task: item.task)
            }
            if item.task.canDelete {
                Button("删除", role: .destructive) { deleting = true }.tint(.red)
            }
        }
        .font(.subheadline.weight(.medium))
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
                guard item.task.canDelete, !item.busy else { return }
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
    @State var item: InboxItem
    let onPlay: () -> Void
    let onDeleted: () -> Void
    @State private var resolving = false
    @State private var lookupError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Button {
                    lookupError = nil
                    resolving = true
                } label: {
                    if resolving { ProgressView() }
                    else { Label("在 Emby 播放", systemImage: "play.fill") }
                }
                .buttonStyle(.borderedProminent)
                InboxTaskActions(item: item, onDeleted: onDeleted)
                    .buttonStyle(.bordered)
            }
            .disabled(resolving || item.busy || item.deleted)
            if let failure = lookupError ?? item.failure {
                Text(failure).font(.callout).foregroundStyle(.red)
            }
        }
        .task(id: resolving) {
            guard resolving else { return }
            defer { resolving = false }
            do {
                try await inbox.playInEmby(item.task, client: item.client, session: session, dismissInbox: onPlay)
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var item: InboxItem
    @State private var playback: InboxPlaybackRequest?
    @State private var resolving = false
    let onEmbyPlay: () -> Void

    init(task: InboxTask, client: InboxClient, onEmbyPlay: @escaping () -> Void) {
        _item = State(initialValue: InboxItem(task: task, client: client))
        self.onEmbyPlay = onEmbyPlay
    }

    private var task: InboxTask { item.task }
    private var metadata: InboxMetadata { task.metadata }
    private var polling: Bool { task.needsRefresh && phase == .active && playback == nil }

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
                    if !task.isInEmby, let failure = item.failure { Text(failure).foregroundStyle(.red).font(.callout) }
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
        .fullScreenCover(item: $playback, onDismiss: {
            if item.deleted { dismiss() }
        }) { request in
            InboxPlayerView(item: item, stream: request.stream)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            InboxImage(client: item.client, path: metadata.artwork?.poster)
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
            if task.isInEmby {
                InboxEmbyActions(item: item, onPlay: {
                    onEmbyPlay()
                    dismiss()
                }, onDeleted: { dismiss() })
            } else if task.playable {
                Button {
                    resolving = true
                    Task {
                        defer { resolving = false }
                        do {
                            let stream = try await item.client.stream(id: task.id)
                            guard item.task.playable, !item.deleted else { return }
                            playback = InboxPlaybackRequest(item: item, stream: stream)
                        } catch { item.failure = readableError(error) }
                    }
                } label: {
                    HStack {
                        if resolving { ProgressView() }
                        else { Label("立即播放", systemImage: "play.fill") }
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            if !task.isInEmby {
                InboxTaskActions(item: item, onDeleted: { dismiss() })
                    .buttonStyle(.bordered)
            }
            if !task.isInEmby && task.playable && task.scrapeStatus == "failed" {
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
