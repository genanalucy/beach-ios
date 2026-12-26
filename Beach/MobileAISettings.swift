import SwiftUI

private enum AITask: String, CaseIterable, Identifiable {
    case search, translate, tags, vision
    var id: String { rawValue }
    var name: String {
        switch self {
        case .search: return "智能检索"
        case .translate: return "翻译"
        case .tags: return "文字标签"
        case .vision: return "图片标签"
        }
    }
}

struct MobileAISettings: View {
    @Environment(BeachSession.self) private var session
    @State private var providers: [PhoneProvider]?
    @State private var editor: PhoneProvider?
    @State private var loadID = UUID()
    @State private var message: String?
    @State private var error: String?

    var body: some View {
        Form {
            if let providers {
                Section {
                    Label("本地智能筛选", systemImage: "iphone")
                } footer: {
                    Text("默认在手机处理。密钥保存在本机钥匙串，不随资料备份导出。")
                }
                if let message {
                    Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(Color.beachAccent)
                }
                let configured = providers.filter(\.configured)
                if !configured.isEmpty {
                    Section("已配置") {
                        ForEach(configured) { provider in row(provider) }
                    }
                }
                Section("添加服务") {
                    Button { editor = .new } label: {
                        Label("自定义兼容服务", systemImage: "plus.circle")
                    }
                    ForEach(providers.filter { !$0.configured }) { provider in row(provider) }
                }
            } else if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("重试", systemImage: "arrow.clockwise") { loadID = UUID() }
                }
            } else {
                ProgressView("正在读取 AI 服务设置…").frame(maxWidth: .infinity)
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("AI 服务设置")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadID) {
            guard providers == nil else { return }
            error = nil
            do {
                let records = try await session.client.configureAI(PhoneAIChange(action: "list"))
                if !Task.isCancelled { providers = records }
            } catch {
                if !Task.isCancelled { self.error = readableError(error) }
            }
        }
        .sheet(item: $editor) { entry in
            NavigationStack {
                AIProviderEditor(provider: entry, providers: providers ?? []) { change in
                    providers = try await session.client.configureAI(change)
                    message = change.action == "delete" ? "已移除连接" : "已保存到本机"
                    editor = nil
                }
            }
        }
    }

    private func row(_ provider: PhoneProvider) -> some View {
        Button { editor = provider } label: {
            HStack(spacing: 12) {
                Image(systemName: provider.configured ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(provider.configured ? Color.beachAccent : .secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(provider.label).foregroundStyle(.primary)
                    Text(provider.model).font(.caption).foregroundStyle(.secondary)
                    if !provider.tasks.isEmpty {
                        Text(provider.tasks.compactMap { AITask(rawValue: $0)?.name }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(Color.beachAccent)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }.contentShape(Rectangle()).padding(.vertical, 2)
        }.buttonStyle(.plain)
    }
}

private struct AIProviderEditor: View {
    private enum Field: Hashable { case address, key }
    @FocusState private var focused: Field?
    @Environment(BeachSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let provider: PhoneProvider
    let providers: [PhoneProvider]
    let commit: (PhoneAIChange) async throws -> Void
    @State private var label: String
    @State private var serviceProtocol: String
    @State private var base: String
    @State private var model: String
    @State private var showingModels = false
    @State private var lookupID: UUID?
    @State private var models: [PhoneAIModel]?
    @State private var lookupError: String?
    @State private var key = ""
    @State private var tasks: Set<String>
    @State private var saving = false
    @State private var error: String?
    @State private var testID: UUID?
    @State private var verified = false
    @State private var deleting = false
    @State private var confirmSave = false

    init(provider: PhoneProvider, providers: [PhoneProvider], commit: @escaping (PhoneAIChange) async throws -> Void) {
        self.provider = provider
        self.providers = providers
        self.commit = commit
        _label = State(initialValue: provider.label)
        _base = State(initialValue: provider.baseUrl)
        _serviceProtocol = State(initialValue: provider.serviceProtocol)
        _model = State(initialValue: provider.model)
        let first = !providers.contains(where: \.configured)
        _tasks = State(initialValue: first ? ["search", "translate", "tags"] : Set(provider.tasks))
    }

    private var baseURL: String { base.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var apple: Bool { provider.id == "apple" }
    private var needsKey: Bool {
        !provider.configured || provider.baseUrl != baseURL || serviceProtocol != provider.serviceProtocol
    }
    private var canListModels: Bool {
        guard let url = URLComponents(string: baseURL), url.scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return !needsKey || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var valid: Bool {
        apple || (canListModels && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var catalogRequest: PhoneAIChange {
        PhoneAIChange(action: "models", provider: provider.id, base_url: baseURL,
                      api_key: key.trimmingCharacters(in: .whitespacesAndNewlines),
                      serviceProtocol: provider.custom ? serviceProtocol : nil)
    }

    private var draft: PhoneAIChange {
        var request = catalogRequest
        request.action = "save"
        request.label = provider.custom ? label : nil
        request.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        request.tasks = tasks.sorted()
        return request
    }

    private func refreshModels() {
        guard canListModels, lookupID == nil else { return }
        lookupError = nil
        lookupID = UUID()
    }

    private func fetchModels() async {
        guard let id = lookupID else { return }
        defer { if lookupID == id { lookupID = nil } }
        guard canListModels else { return }
        let request = catalogRequest
        do {
            let entries = try await session.client.availableAIModels(request)
            guard !Task.isCancelled, id == lookupID, request == catalogRequest else { return }
            models = entries
        } catch {
            guard !Task.isCancelled, id == lookupID, request == catalogRequest else { return }
            lookupError = readableError(error)
        }
    }

    private var modelRow: some View {
        Button {
            focused = nil
            if models == nil && lookupError == nil { refreshModels() }
            showingModels = true
        } label: {
            HStack {
                Label("选择模型", systemImage: "cpu").fixedSize()
                Spacer()
                if lookupID != nil { ProgressView() }
                Text(model.isEmpty ? "未选择" : model)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showingModels) {
            AIModelPicker(selection: $model, models: models ?? [], loading: lookupID != nil,
                          error: lookupError, canLoad: canListModels, refresh: refreshModels)
        }
    }

    private var connectionTest: some View {
        Section {
            if testID != nil {
                HStack {
                    ProgressView()
                    Text("正在测试连接…")
                    Spacer()
                    Button("取消") { testID = nil }.buttonStyle(.borderless)
                }
            } else {
                Button("测试连接", systemImage: "network") {
                    error = nil
                    verified = false
                    testID = UUID()
                }.disabled(!valid)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
            } else if verified {
                Label("连接成功，模型已响应", systemImage: "checkmark.circle.fill")
                    .font(.footnote).foregroundStyle(Color.beachAccent)
            }
        } footer: {
            Text(apple ? "使用本机 Apple Intelligence。" : "测试会发送一条简短请求，可能产生少量费用。不会保存设置。")
        }
    }

    var body: some View {
        Form {
            if !apple {
              Section("模型连接") {
                if provider.custom {
                    TextField("连接名称", text: $label)
                    Picker("协议", selection: $serviceProtocol) {
                        Text("OpenAI").tag("openai")
                        Text("Anthropic").tag("anthropic")
                    }.pickerStyle(.segmented)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("API 基础地址").font(.caption).foregroundStyle(.secondary)
                    TextField("https://api.example.com/v1", text: $base, axis: .vertical)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focused, equals: .address)
                }
                SecureField(needsKey ? "API Key" : "API Key（留空保留原密钥）", text: $key)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused, equals: .key)
                    .submitLabel(.done).onSubmit { focused = nil }
                modelRow
              }
            }
            connectionTest
            Section("启用任务") {
                ForEach(AITask.allCases.filter { !apple || $0 != .vision }) { task in
                    Toggle(isOn: Binding(
                        get: { tasks.contains(task.rawValue) },
                        set: { enabled in
                            if enabled { tasks.insert(task.rawValue) }
                            else { tasks.remove(task.rawValue) }
                        }
                    )) {
                        VStack(alignment: .leading) {
                            Text(task.name)
                            if let other = providers.first(where: { $0.id != provider.id && $0.tasks.contains(task.rawValue) }) {
                                Text("当前使用 " + other.label).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if provider.configured {
                Section {
                    Button("移除连接", systemImage: "trash", role: .destructive) { deleting = true }
                        .disabled(testID != nil)
                }
            }
        }
        .disabled(saving)
        .scrollDismissesKeyboard(.interactively)
        .beachBackground(grouped: true)
        .navigationTitle(provider.id == "custom" ? "添加兼容服务" : provider.label)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.disabled(saving)
            }
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView() }
                else { Button("保存") { confirmSave = true }.disabled(!valid || testID != nil) }
            }
        }
        .interactiveDismissDisabled(saving)
        .confirmationDialog("保存模型与任务分配？", isPresented: $confirmSave, titleVisibility: .visible) {
            Button("保存") { submit(delete: false) }
        } message: { Text(apple ? "模型请求将在设备上处理。" : "启用的任务将使用 \(baseURL)。发送影片资料前会请求确认。") }
        .confirmationDialog("移除连接和关联任务？", isPresented: $deleting, titleVisibility: .visible) {
            Button("移除", role: .destructive) { submit(delete: true) }
        }
        .onChange(of: draft) {
            testID = nil
            verified = false
            error = nil
        }
        .onChange(of: catalogRequest) { previous, current in
            lookupID = nil
            models = nil
            lookupError = nil
            if previous.base_url != current.base_url || previous.serviceProtocol != current.serviceProtocol {
                key = ""
            }
        }
        .onChange(of: focused) { previous, current in
            if previous == .key, current == nil, models == nil, !saving { lookupError = nil }
        }
        .task(id: lookupID) { await fetchModels() }
        .task(id: testID) {
            guard let id = testID else { return }
            let request = draft
            do {
                try await session.client.testAIConnection(request)
                guard !Task.isCancelled, testID == id, request == draft else { return }
                verified = true
            } catch {
                guard !Task.isCancelled, testID == id, request == draft else { return }
                self.error = readableError(error)
            }
            testID = nil
        }
    }

    private func submit(delete: Bool) {
        guard !saving, testID == nil else { return }
        saving = true
        error = nil
        let request = delete ? PhoneAIChange(action: "delete", provider: provider.id) : draft
        Task {
            defer { saving = false }
            do { try await commit(request) }
            catch { self.error = readableError(error) }
        }
    }
}

private struct AIModelPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String
    let models: [PhoneAIModel]
    let loading: Bool
    let error: String?
    let canLoad: Bool
    let refresh: () -> Void
    @State private var search = ""
    @State private var manual = ""
    @State private var editing = false

    private var matches: [PhoneAIModel] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return models }
        return models.filter {
            $0.id.localizedCaseInsensitiveContains(term) || $0.label.localizedCaseInsensitiveContains(term)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    ProgressView("正在获取模型…").frame(maxWidth: .infinity)
                } else if !canLoad {
                    Label("请先填写 API 基础地址和密钥", systemImage: "key")
                } else if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("重试", systemImage: "arrow.clockwise", action: refresh)
                } else if models.isEmpty {
                    Text("服务商没有返回可用模型").foregroundStyle(.secondary)
                }
                Button("手动输入模型 ID", systemImage: "keyboard") {
                    manual = search.isEmpty ? selection : search
                    editing = true
                }
                let results = matches
                if !models.isEmpty {
                    Section("可选模型 · \(results.count)") {
                        if results.isEmpty {
                            Text("没有匹配的模型").foregroundStyle(.secondary)
                        }
                        ForEach(results) { entry in row(entry) }
                    }
                }
            }
            .beachBackground(grouped: true)
            .navigationTitle("选择模型")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索模型名称或 ID")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新模型列表", systemImage: "arrow.clockwise", action: refresh)
                        .labelStyle(.iconOnly).disabled(loading || !canLoad)
                }
            }
            .alert("手动输入模型 ID", isPresented: $editing) {
                TextField("模型 ID", text: $manual)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("取消", role: .cancel) {}
                Button("选用") {
                    selection = manual.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismiss()
                }.disabled(manual.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func row(_ entry: PhoneAIModel) -> some View {
        Button {
            selection = entry.id
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.label).foregroundStyle(.primary)
                    if entry.label != entry.id {
                        Text(entry.id).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if entry.id == selection {
                    Image(systemName: "checkmark").foregroundStyle(Color.beachAccent)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
