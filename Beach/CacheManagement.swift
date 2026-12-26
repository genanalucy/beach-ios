import SwiftUI

private func cacheSize(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
}

private extension CacheSection.Kind {
    var title: String {
        switch self {
        case .home: return "首页资料"
        case .recent: return "最近浏览"
        case .covers: return "海报缩略图"
        case .video: return "视频缓存"
        case .index: return "Emby 媒体索引"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .recent: return "clock.fill"
        case .covers: return "photo.on.rectangle.angled"
        case .video: return "film.fill"
        case .index: return "rectangle.stack.fill"
        }
    }

    var tint: Color {
        switch self {
        case .home: return .orange
        case .recent: return .indigo
        case .covers: return .beachAccent
        case .video: return .teal
        case .index: return .blue
        }
    }

    var policy: String {
        switch self {
        case .home: return "上次首页快照，包含继续观看、最近入库和推荐。"
        case .recent: return "最多保留最近打开的 200 部影片详情。"
        case .covers: return "上限 128 MB，超出后优先移除最久未使用的海报。"
        case .video:
            return "每个账号保留最近播放的影片。另一部影片出画后清理上一部。所有账号合计最多 \(cacheSize(VideoDisk.capacity))，为设备预留 \(cacheSize(VideoDisk.reserve))。空间不足时优先清理离播放位置较远的已播片段。"
        case .index: return "当前账号所选媒体库的本机索引，包含不同片源。"
        }
    }
}

private extension CacheSection {
    var countLabel: String {
        let unit = id == .covers ? "张" : id == .index ? "条" : id == .video ? "个片源" : "部"
        return "\(entries.count.formatted()) \(unit)"
    }
}

struct CacheManagement: View {
    @Environment(BeachSession.self) private var session
    @AppStorage("beach.play.cacheMS") private var bufferMS = 1000
    @State private var sections: [CacheSection] = []
    @State private var loading = false
    @State private var confirm = false
    @State private var failure: String?
    @State private var revision = UUID()

    private var total: Int64 { sections.reduce(0) { $0 + $1.bytes } }
    private var regular: Int64 {
        sections.filter { $0.id != .index && $0.id != .video }.reduce(0) { $0 + $1.bytes }
    }

    var body: some View {
        List {
            if let failure { RetryStrip(message: failure, retry: load) }
            if sections.isEmpty && loading {
                ProgressView("正在统计缓存…")
            } else if !sections.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("当前账号 · 本机缓存").font(.subheadline).foregroundStyle(.secondary)
                        Text(cacheSize(total)).font(.title.bold()).monospacedDigit()
                        GeometryReader { proxy in
                            HStack(spacing: 0) {
                                ForEach(sections) { section in
                                    section.id.tint.frame(width: proxy.size.width * CGFloat(section.bytes) / CGFloat(max(total, 1)))
                                }
                            }
                        }
                        .frame(height: 8).background(.quaternary).clipShape(Capsule()).accessibilityHidden(true)
                    }.padding(.vertical, 6)
                    ForEach(sections) { section in
                        NavigationLink {
                            CacheContents(original: section, removeVideo: removeVideo) {
                                try await clear(section.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: section.id.symbol).foregroundStyle(section.id.tint).frame(width: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(section.id.title)
                                    Text(section.countLabel).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(cacheSize(section.bytes)).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section {
                    Button(role: .destructive) { confirm = true } label: {
                        HStack {
                            Label("清除常规缓存", systemImage: "trash")
                            Spacer()
                            Text(cacheSize(regular)).monospacedDigit()
                        }
                    }.disabled(regular == 0 || loading)
                } footer: {
                    Text("包括首页、最近浏览和海报。保留视频缓存、媒体索引、片单、观看进度和待同步记录。")
                }
            }
            Section("播放内存") {
                LabeledContent("网络缓冲设置", value: "\((Double(bufferMS) / 1000).formatted()) 秒")
                LabeledContent("播放缓冲与预览帧", value: "退出播放后释放")
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("清除缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("清除首页、最近浏览和海报缓存？", isPresented: $confirm, titleVisibility: .visible) {
            Button("清除常规缓存", role: .destructive) {
                Task {
                    do { try await clear(nil) }
                    catch { failure = readableError(error) }
                }
            }
        }
    }

    private func load() async {
        let token = UUID()
        revision = token
        loading = true
        defer { if revision == token { loading = false } }
        do {
            var rows = try await session.cache.cacheSections()
            rows.append(try await VideoDisk.shared.section(namespace: session.videoNamespace))
            if let store = session.client.emby { rows.append(try await store.indexCacheSection()) }
            guard token == revision, !Task.isCancelled else { return }
            sections = rows
            failure = nil
        } catch { if token == revision, !Task.isCancelled { failure = readableError(error) } }
    }

    private func clear(_ kind: CacheSection.Kind?) async throws {
        if kind == .video {
            let account = session.videoNamespace
            await session.videos.cancel()
            try await VideoDisk.shared.clear(namespace: account)
        } else if kind == .index, let store = session.client.emby {
            try await store.clearIndexCache()
        } else {
            try await session.cache.clearCache(kind)
        }
        await load()
    }

    private func removeVideo(_ key: String) async throws -> CacheSection {
        let account = session.videoNamespace
        await session.videos.cancel()
        try await VideoDisk.shared.remove(namespace: account, key: key)
        let updated = try await VideoDisk.shared.section(namespace: account)
        guard session.videoNamespace == account else { throw CancellationError() }
        if let index = sections.firstIndex(where: { $0.id == .video }) {
            sections[index] = updated
        }
        return updated
    }
}

private struct CacheContents: View {
    @Environment(\.dismiss) private var dismiss
    let original: CacheSection
    let removeVideo: (String) async throws -> CacheSection
    let clear: () async throws -> Void
    @State private var updated: CacheSection?
    @State private var selected: CacheSection.Entry?
    @State private var query = ""
    @State private var confirm = false
    @State private var deleting = false
    @State private var failure: String?

    private var section: CacheSection { updated ?? original }

    private var matches: [CacheSection.Entry] {
        guard !query.isEmpty else { return section.entries }
        return section.entries.filter {
            $0.title.localizedStandardContains(query) || $0.subtitle?.localizedStandardContains(query) == true
        }
    }

    private var consequence: String {
        switch section.id {
        case .index: return "保留选库和个人记录。下次刷新会重新下载索引，重建前离线浏览可能受限。"
        case .recent, .home: return "同时移除不再使用的海报，保留观看进度和待同步记录。"
        case .covers: return "再次浏览时会按需下载。"
        case .video: return "移除当前账号的全部本机视频分片，保留观看进度和源文件。"
        }
    }

    var body: some View {
        List {
            Section {
                LabeledContent(section.countLabel, value: cacheSize(section.bytes))
                Button("清除" + section.id.title, systemImage: "trash", role: .destructive) { confirm = true }
                    .disabled(deleting || section.bytes == 0 || !query.isEmpty)
                if let failure { Text(failure).foregroundStyle(.orange).font(.footnote) }
            } footer: { Text(section.id.policy) }
            let entries = matches
            if entries.isEmpty {
                Text(!query.isEmpty ? "没有匹配的影片" : section.bytes == 0 ? "暂无缓存" : "没有可显示的条目")
                    .foregroundStyle(.secondary)
            } else {
                Section(section.id == .covers || section.id == .video ? "按大小排序" : "影片明细 · 合并存储") {
                    ForEach(entries) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.title).lineLimit(2)
                                if let subtitle = entry.subtitle {
                                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let bytes = entry.bytes {
                                Spacer()
                                Text(cacheSize(bytes)).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if section.id == .video {
                                Button("删除", systemImage: "trash") { selected = entry }
                                    .tint(.red).disabled(deleting)
                            }
                        }
                    }
                }
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle(section.id.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索影片")
        .alert("删除此片源的视频缓存？", isPresented: Binding(
            get: { selected != nil }, set: { if !$0 { selected = nil } }
        ), presenting: selected) { entry in
            Button("删除", role: .destructive) {
                deleting = true
                Task {
                    defer { deleting = false }
                    do {
                        updated = try await removeVideo(entry.id)
                        failure = nil
                    } catch { failure = readableError(error) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text("\(entry.title) · \(cacheSize(entry.bytes ?? 0))\n保留观看进度和源文件。")
        }
        .confirmationDialog("清除" + section.id.title + "？", isPresented: $confirm, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                deleting = true
                Task {
                    defer { deleting = false }
                    do { try await clear(); dismiss() }
                    catch { failure = readableError(error) }
                }
            }
        } message: { Text(consequence) }
    }
}
