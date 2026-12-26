import SwiftUI

struct DiscoverSheet: View {
    @Environment(BeachSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var draft: DiscoverFilters
    @State private var options: DiscoverOptions?
    @State private var failure: String?
    @State private var savingRule: Bool
    @State private var name: String
    @State private var query: String
    @State private var saving = false
    @State private var saveFailure: String?
    let locked: BeachFollow?
    let smart: SmartPlaylist?
    let canSaveRule: Bool
    let apply: (DiscoverFilters, SmartPlaylist?) -> Void

    init(filters: DiscoverFilters, locked: BeachFollow?, query: String = "", canSaveRule: Bool = true,
         smart: SmartPlaylist? = nil, apply: @escaping (DiscoverFilters, SmartPlaylist?) -> Void) {
        _draft = State(initialValue: filters)
        _name = State(initialValue: smart?.name ?? "")
        _query = State(initialValue: smart?.query ?? query)
        _savingRule = State(initialValue: smart != nil)
        self.smart = smart
        self.canSaveRule = canSaveRule
        self.locked = locked
        self.apply = apply
    }

    var body: some View {
        NavigationStack {
            Form {
                if canSaveRule && session.client.emby != nil {
                    Section {
                        if smart == nil {
                            Toggle(isOn: $savingRule) {
                                Label("保存为智能片单", systemImage: "sparkles")
                            }
                        }
                        if savingRule {
                            TextField("片单名称", text: $name)
                            if smart != nil {
                                TextField("搜索词（可选）", text: $query)
                            } else if !query.isEmpty {
                                LabeledContent("搜索词", value: query)
                            }
                            if let saveFailure { Text(saveFailure).foregroundStyle(.red) }
                        }
                    }
                }
                Section("范围") {
                    if let options {
                        selection("媒体库", options.libraries, $draft.library)
                    } else if let failure {
                        RetryStrip(message: failure, retry: load)
                    } else { ProgressView() }
                    Picker("个人资料库", selection: $draft.scope) {
                        ForEach(["all", "favorite", "later", "unwatched", "rated", "history"], id: \.self) {
                            Text(BrowseFilms.scopes[$0] ?? $0).tag($0)
                        }
                    }
                    choice("观看状态", DiscoverFilters.states, $draft.state)
                    if session.client.emby != nil {
                        Picker("入库时间", selection: $draft.addedDays) {
                            Text("不限").tag(0)
                            ForEach([7, 30, 90, 180, 365], id: \.self) { days in
                                Text("近 \(days) 天").tag(days)
                            }
                        }
                        choice("快捷条件", DiscoverFilters.quickNames.filter {
                            ["playable", "ltx", "solo", "subtitle"].contains($0.key)
                        }, $draft.quick)
                    } else if !draft.quick.isEmpty {
                        Button("清除快捷条件 · " + (DiscoverFilters.quickNames[draft.quick] ?? "")) { draft.quick = "" }
                    }
                }
                Section("排序") {
                    Picker("排序方式", selection: $draft.sort) {
                        ForEach(DiscoverFilters.sortOrder, id: \.self) { key in
                            Text(DiscoverFilters.sortNames[key] ?? key).tag(key)
                        }
                    }
                    if draft.directional {
                        Picker("顺序", selection: $draft.ascending) {
                            Text(draft.sort == "release" ? "最新在前" : "降序").tag(false)
                            Text(draft.sort == "release" ? "最早在前" : "升序").tag(true)
                        }.pickerStyle(.segmented)
                    }
                }
                Section("影片信息") {
                    facet(.actor, $draft.actor)
                    facet(.studio, $draft.studio)
                    facet(.series, $draft.series)
                    facet(.tag, $draft.tag)
                    if !draft.tag.isEmpty || locked?.kind == "tag" || !draft.tag2.isEmpty {
                        facet(.tag, $draft.tag2, second: true)
                    }
                    if let options {
                        selection("发行年份", options.years, $draft.year)
                        selection("产地", options.regions, $draft.region)
                    }
                }
                Section("更多条件") {
                    choice("类型", DiscoverFilters.media, $draft.medium)
                    choice("时长", DiscoverFilters.lengths, $draft.length)
                    choice("画幅", ["横屏":"横屏", "竖屏":"竖屏", "方形":"方形"], $draft.orient)
                    Stepper(draft.rating == 0 ? "评分不限" : "至少 \(draft.rating) 分",
                            value: $draft.rating, in: 0...100, step: 10)
                }
            }
            .beachBackground(grouped: true)
            .navigationTitle(smart == nil ? "筛选和排序" : "智能片单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if smart == nil {
                        Button("重置") { draft = DiscoverFilters() }
                    } else {
                        Button("取消") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(savingRule ? "保存" : "应用", action: submit)
                        .disabled(saving || (savingRule && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .task { if options == nil { await load() } }
        }
    }

    private func submit() {
        if draft.sort != "seed" { draft.seed = 0 }
        else if draft.seed == 0 || !savingRule { draft.seed = Int.random(in: 1...1_000_000) }
        guard savingRule, let store = session.client.emby else {
            apply(draft, nil)
            dismiss()
            return
        }
        let item = SmartPlaylist(id: smart?.id ?? UUID(), name: name, query: query, filters: draft, facet: locked)
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.saveSmartPlaylist(item)
                session.personalRevision += 1
                apply(draft, item)
                dismiss()
            } catch { saveFailure = (error as? BeachError)?.message ?? "保存失败，请检查本机可用空间。" }
        }
    }

    private func selection(_ label: String, _ values: [DiscoverOption],
                           _ binding: Binding<DiscoverOption>) -> some View {
        Picker(label, selection: Binding(get: { binding.wrappedValue.key }, set: { key in
            binding.wrappedValue = values.first { $0.key == key } ?? .any
        })) {
            Text("不限").tag("")
            if !binding.wrappedValue.key.isEmpty && !values.contains(where: { $0.key == binding.wrappedValue.key }) {
                Text(binding.wrappedValue.name + "（当前不可用）").tag(binding.wrappedValue.key)
            }
            ForEach(values) { option in Text(option.name).tag(option.key) }
        }
    }

    private func choice(_ label: String, _ entries: [String: String], _ binding: Binding<String>) -> some View {
        Picker(label, selection: binding) {
            Text("不限").tag("")
            ForEach(entries.keys.sorted(), id: \.self) { value in Text(entries[value] ?? value).tag(value) }
        }
    }

    @ViewBuilder private func facet(_ kind: FacetKind, _ binding: Binding<String>, second: Bool = false) -> some View {
        if let locked, locked.kind == kind.rawValue && !second {
            LabeledContent(kind.title, value: locked.name)
        } else {
            HStack {
                NavigationLink {
                    FacetList(kind: kind, onPick: { binding.wrappedValue = $0 })
                } label: {
                    LabeledContent(second ? "同时包含标签" : kind.title,
                                   value: binding.wrappedValue.isEmpty ? "不限" : binding.wrappedValue)
                }
                if !binding.wrappedValue.isEmpty {
                    Button { binding.wrappedValue = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.borderless).accessibilityLabel("移除筛选")
                }
            }
        }
    }

    private func load() async {
        do {
            options = try await session.client.discover("-options", params: [:])
            failure = nil
        } catch { if !Task.isCancelled { failure = readableError(error) } }
    }
}
