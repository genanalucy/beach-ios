import SwiftUI

struct HomeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(BeachSession.self) private var session
    @State private var draft: HomeLayout
    @State private var libraries: [EmbyLibrary] = []
    private let save: (HomeLayout) -> Void

    init(layout: HomeLayout, save: @escaping (HomeLayout) -> Void) {
        _draft = State(initialValue: layout)
        self.save = save
    }

    var body: some View {
        NavigationStack {
            List {
                Section("首页板块") {
                    ForEach($draft.rows) { $row in
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle(isOn: $row.visible) {
                                Text(row.id.title).font(.headline)
                            }
                            .accessibilityHint("可调整板块顺序")
                            .accessibilityAction(named: "上移") { draft.move(row.id, by: -1) }
                            .accessibilityAction(named: "下移") { draft.move(row.id, by: 1) }
                            if row.id.defaultSource != nil {
                                options($row)
                            }
                        }
                        .padding(.vertical, 4)
                    }.onMove { draft.rows.move(fromOffsets: $0, toOffset: $1) }
                }
                Section {
                    Button("恢复默认", systemImage: "arrow.counterclockwise") {
                        draft = HomeLayout()
                    }.disabled(draft == HomeLayout())
                } footer: {
                    Text("仅保存到本机的当前账号。")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("编辑首页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        save(draft)
                        dismiss()
                    }
                }
            }
            .task {
                if let store = session.client.emby { libraries = await store.selectedLibraries() }
            }
        }
    }

    private func options(_ row: Binding<HomeLayout.Row>) -> some View {
        let selection = row.wrappedValue
        let library = libraries.first { $0.id == selection.libraryID }
        return Menu {
            Picker("内容来源", selection: row.source) {
                ForEach(HomeLayout.Source.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if !libraries.isEmpty || selection.usesLibrary {
                Picker("媒体库", selection: row.libraryID) {
                    Text("全部已选库").tag("")
                    ForEach(libraries) { Text($0.name).tag($0.id) }
                    if selection.usesLibrary && library == nil {
                        Text("媒体库已不可用").tag(selection.libraryID).disabled(true)
                    }
                }
            }
            Picker("排序", selection: row.sort) {
                ForEach(HomeLayout.Sort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(selection.source.title).font(.subheadline.weight(.medium))
                    Text([selection.usesLibrary ? (library?.name ?? "媒体库已不可用") : nil, selection.sort.title]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                Image(systemName: "slider.horizontal.3")
            }
            .multilineTextAlignment(.leading)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityHint("选择来源、媒体库和排序")
    }
}
