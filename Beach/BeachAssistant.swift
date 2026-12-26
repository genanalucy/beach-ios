import SwiftUI

struct BeachAssistant: View {
    @Environment(BeachSession.self) private var session
    private let film: Film?
    @State private var enabledTasks: Set<String>?
    @State private var mode = "model"
    @State private var providers: [PhoneProvider] = []
    @State private var editedTitle = ""
    @State private var newTag = ""
    @State private var savingList = false
    @State private var listName = ""
    @State private var query = ""
    @State private var prompt = ""
    @State private var answer = ""
    @State private var filters: [String: String] = [:]
    @State private var items: [Film] = []
    @State private var more = false
    @State private var offset = 0
    @State private var review: AssistantReview?
    @State private var selected = Set<String>()
    @State private var failure: String?
    @State private var request: Task<Void, Never>?
    @State private var proposed: AssistantTurn?
    @FocusState private var focus: Bool

    init(film: Film? = nil) { self.film = film }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                Picker("助手模式", selection: $mode) {
                    Text("智能筛选").tag("model")
                    Text("关键词").tag("search")
                    Text("使用帮助").tag("help")
                }.pickerStyle(.segmented).padding(.horizontal).disabled(request != nil)
                if let film {
                    filmTools(film).padding(.horizontal)
                }
                if mode == "model" {
                    let provider = engine(for: "search")
                    Label(provider?.label ?? "本地筛选", systemImage: provider == nil ? "iphone" : "sparkles")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    if prompt.isEmpty {
                        ForEach(["最近两年没看过的，1080P 以上，优先关注的演员", "按我的偏好推荐影片", "收藏里有字幕的影片"], id: \.self) { text in
                            Button { query = text; send() } label: {
                                Label(text, systemImage: "magnifyingglass").frame(minHeight: 38)
                            }.padding(.horizontal)
                        }
                    }
                }
                if prompt.isEmpty && mode == "help" {
                    ForEach(["如何设置媒体库？", "视频无法播放怎么办？", "如何配置刮削？", "如何设置 AI 助手？"], id: \.self) { text in
                        Button { query = text; send() } label: {
                            Label(text, systemImage: "questionmark.circle").frame(minHeight: 36)
                        }.padding(.horizontal)
                    }
                }
                if !prompt.isEmpty {
                    Text(prompt).font(.headline).textSelection(.enabled).padding(.horizontal)
                }
                if request != nil {
                    HStack {
                        ProgressView()
                        Text("正在处理").foregroundStyle(.secondary)
                        Spacer()
                        Button("取消") { cancel() }
                    }.padding(.horizontal)
                }
                if let failure {
                    Text(failure).font(.subheadline).foregroundStyle(.orange).padding(.horizontal)
                }
                if !answer.isEmpty {
                    Text(answer).textSelection(.enabled).lineSpacing(4).padding(.horizontal)
                }
                if let review { reviewBody(review).padding(.horizontal) }
                if !items.isEmpty {
                    Button("保存当前 \(items.count) 部为片单", systemImage: "text.badge.plus") {
                        listName = String(prompt.prefix(36))
                        savingList = true
                    }.padding(.horizontal)
                    FilmGrid(films: items)
                    if more && request == nil {
                        Button("载入更多") { run(AssistantTurn(action: "page", previous: filters, offset: offset)) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            }.padding(.vertical)
        }
        .navigationTitle("Beach 助手")
        .navigationBarTitleDisplayMode(.inline)
        .beachBackground()
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { composer }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { MobileAISettings() } label: {
                    Label("AI 服务设置", systemImage: "gearshape")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("新对话", systemImage: "square.and.pencil") {
                    cancel()
                    clear()
                    query = ""
                    filters = [:]
                    focus = true
                }
            }
        }
        .confirmationDialog("交给已配置的模型处理？",
            isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
            titleVisibility: .visible, presenting: proposed) { action in
            Button("继续") { run(action) }
        } message: { action in
            Text(disclosure(action))
        }
        .alert("新建片单", isPresented: $savingList) {
            TextField("片单名称", text: $listName)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let list = BeachPlaylist(name: listName.trimmingCharacters(in: .whitespacesAndNewlines),
                                         assetIDs: items.map(\.id))
                Task {
                    do {
                        try await session.save(list)
                        answer = "已保存到片单「\(list.name)」"
                    } catch { failure = readableError(error) }
                }
            }.disabled(listName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .task { await check() }
        .refreshable { await check() }
        .onDisappear { cancel() }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField(mode == "search" ? "片名、编号、演员或标签" : mode == "help" ? "咨询 Beach 的用法" : "描述想看的影片，或继续添加条件",
                      text: $query, axis: .vertical)
                .focused($focus).lineLimit(1...4).textFieldStyle(.plain)
                .padding(.horizontal, 12).padding(.vertical, 11)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .onSubmit { send() }
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 34)).frame(width: 44, height: 44)
            }.accessibilityLabel("发送").disabled(request != nil || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.padding(.horizontal).padding(.vertical, 10).background(.bar)
    }

    private func filmTools(_ film: Film) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Poster(client: session.client, cache: session.cache, film: film)
                    .frame(width: 56, height: 78).clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 5) {
                    Text(film.title).font(.headline).lineLimit(2)
                    if let code = film.code { Text(code).font(.caption).foregroundStyle(.secondary) }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    if let actor = film.performers.first {
                        Button("同演员", systemImage: "person.2") { mode = "search"; query = actor; send() }
                    }
                    if let studio = film.studio {
                        Button("同厂牌", systemImage: "building.2") { mode = "search"; query = studio; send() }
                    }
                    Menu {
                        Button("简体中文") { suggest("translate", film, "zh-CN") }
                        Button("繁體中文") { suggest("translate", film, "zh-TW") }
                        Button("English") { suggest("translate", film, "en") }
                    } label: { Label("翻译", systemImage: "translate") }.disabled(enabledTasks?.contains("translate") != true)
                    Button("文字标签", systemImage: "tag") { suggest("tags", film) }.disabled(enabledTasks?.contains("tags") != true)
                    Button("图片标签", systemImage: "photo") { suggest("vision", film) }.disabled(enabledTasks?.contains("vision") != true)
                }.font(.subheadline).frame(minHeight: 44).disabled(request != nil)
            }
        }
    }

    private func suggest(_ task: String, _ film: Film, _ lang: String = "zh-CN") {
        submit(AssistantTurn(action: task, id: film.id, language: lang))
    }

    private func engine(for task: String) -> PhoneProvider? {
        providers.first { $0.tasks.contains(task) }
    }

    private func disclosure(_ turn: AssistantTurn) -> String {
        let provider = providers.first { $0.id == turn.providerID }
        let host = provider.flatMap { URL(string: $0.baseUrl)?.host } ?? "模型服务"
        switch turn.action {
        case "vision": return "将把这部影片的封面发给 \(host)。"
        case "model": return "只将本次输入的文字发给 \(host)，历史记录和媒体库留在本机。"
        case "translate": return "将把这部影片的标题发给 \(host)。"
        default: return "将把这部影片的标题和标签发给 \(host)。"
        }
    }

    private func submit(_ input: AssistantTurn) {
        var turn = input
        let task = turn.action == "model" ? "search" : turn.action
        if let provider = engine(for: task) {
            turn.providerID = provider.id
            if provider.id != "apple" { proposed = turn; return }
        }
        run(turn)
    }

    private func reviewBody(_ result: AssistantReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if result.title != nil {
                TextField("建议标题", text: $editedTitle, axis: .vertical).textFieldStyle(.roundedBorder)
            }
            if let summary = result.summary, !summary.isEmpty { Text(summary).textSelection(.enabled) }
            ForEach(result.tags ?? [], id: \.tag) { option in
                Button {
                    if !selected.insert(option.tag).inserted { selected.remove(option.tag) }
                } label: {
                    HStack {
                        Image(systemName: selected.contains(option.tag) ? "checkmark.circle.fill" : "circle")
                        VStack(alignment: .leading) {
                            Text(option.tag)
                            if let evidence = option.evidence { Text(evidence).font(.footnote).foregroundStyle(.secondary) }
                        }
                    }.frame(minHeight: 44)
                }
            }
            if result.tags != nil {
                TextField("补充标签，用逗号分隔", text: $newTag).textFieldStyle(.roundedBorder)
            }
            HStack {
                Button("确认保存") {
                    let added = newTag.components(separatedBy: CharacterSet(charactersIn: "、，,"))
                        .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    run(AssistantTurn(action: "approve", id: film?.id, token: result.token,
                                      tags: Array(selected) + added, title: editedTitle))
                }.buttonStyle(.borderedProminent)
                    .disabled(result.title == nil ? selected.isEmpty && newTag.isEmpty : editedTitle.isEmpty)
                Button("放弃") { clear() }
            }.disabled(request != nil)
        }
    }

    private func check() async {
        do {
            providers = try await session.client.configureAI(PhoneAIChange(action: "list"))
            enabledTasks = Set(providers.flatMap(\.tasks) + ["search","tags"])
            failure = nil
        } catch { if !Task.isCancelled { failure = readableError(error) } }
    }

    private func send() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, request == nil else { return }
        guard text.count <= (mode == "search" ? 100 : 500) else { failure = "内容过长，请缩短后再试。"; return }
        focus = false
        query = ""
        submit(AssistantTurn(action: mode, query: text, previous: mode == "model" ? filters : [:]))
    }

    private func cancel() { request?.cancel(); request = nil }

    private func clear() {
        items = []
        more = false
        prompt = ""
        answer = ""
        failure = nil
        review = nil
        selected = []
        editedTitle = ""
        newTag = ""
    }

    private func run(_ turn: AssistantTurn) {
        guard request == nil else { return }
        failure = nil
        if turn.action != "page" && turn.action != "approve" {
            clear()
            prompt = turn.query
        }
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            do {
                let result = try await session.client.assistant(turn)
                guard !Task.isCancelled else { return }
                if result.ok == true {
                    review = nil
                    answer = "已保存到本机资料库"
                    if let film, let fresh = try? await session.client.detail(id: film.id) {
                        await session.corrected(fresh)
                    }
                } else if let suggestion = result.review {
                    review = suggestion
                    editedTitle = suggestion.title ?? ""
                    selected = Set(suggestion.tags?.map(\.tag) ?? [])
                } else {
                    filters = result.filters ?? [:]
                    var ids = Set(items.map(\.id))
                    let page = result.items ?? []
                    items += page.filter { ids.insert($0.id).inserted }
                    more = result.hasMore ?? false
                    offset = turn.offset + page.count
                    answer = result.answer ?? (items.isEmpty ? "没有找到匹配的影片" : "")
                }
            } catch { if !Task.isCancelled { failure = readableError(error) } }
        }
    }
}
