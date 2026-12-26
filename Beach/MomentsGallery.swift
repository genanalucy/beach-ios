import SwiftUI

struct MomentsGallery: View {
    var filmID: Int? = nil
    var sourceID: String? = nil
    var seek: ((Double) -> Void)? = nil
    @Environment(BeachSession.self) private var session
    @State private var moments: [ViewingMoment] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var collection: String?
    @State private var editing: ViewingMoment?
    @State private var removing: ViewingMoment?
    @State private var opening: ViewingMoment?
    @State private var failure: String?
    @ScaledMetric(relativeTo: .body) private var minimumWidth: CGFloat = 144

    private struct Scope: Equatable {
        let filmID: Int?
        let sourceID: String?
        let revision: Int
    }

    private var collections: [String] {
        Set(moments.map(\.collection).filter { !$0.isEmpty }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        let results = moments.filter { $0.matches(query, collection: collection) }
        VStack(spacing: 0) {
            if !moments.isEmpty { filterBar(count: results.count) }
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if moments.isEmpty {
                ContentUnavailableView("暂无精彩时刻", systemImage: "bookmark")
            } else if results.isEmpty {
                ContentUnavailableView("没有符合条件的时刻", systemImage: "magnifyingglass")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumWidth), spacing: 12)],
                              alignment: .leading, spacing: 18) {
                        ForEach(results) { moment in
                            tile(moment)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom)
                }
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .beachBackground()
        .navigationTitle("精彩时刻").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "片名、备注或合集")
        .task(id: Scope(filmID: filmID, sourceID: sourceID, revision: session.momentRevision)) {
            await reload()
        }
        .task(id: opening?.id) {
            guard let opening else { return }
            do { try await session.playMark(opening.mark) }
            catch { if !Task.isCancelled { failure = readableError(error) } }
            if !Task.isCancelled { self.opening = nil }
        }
        .sheet(item: $editing) { moment in
            MomentEditor(moment: moment, collections: collections)
        }
        .confirmationDialog("删除这个精彩时刻？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { moment in
            Button("删除时刻和截图", role: .destructive) {
                Task {
                    do {
                        try await session.viewing.removeMoment(moment.id)
                        session.momentRevision += 1
                    } catch { failure = readableError(error) }
                }
            }
        }
        .alert("操作未完成", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(failure ?? "") }
    }

    private func filterBar(count: Int) -> some View {
        HStack {
            Menu {
                Picker("合集", selection: $collection) {
                    Text("全部时刻").tag(nil as String?)
                    Text("未归入合集").tag(String?.some(""))
                    ForEach(collections, id: \.self) { name in Text(name).tag(Optional(name)) }
                }
            } label: {
                Label(collection == "" ? "未归入合集" : collection ?? "全部时刻",
                      systemImage: "folder").lineLimit(1)
                Image(systemName: "chevron.down").font(.caption.bold())
            }
            Spacer()
            Text("\(count) 个").monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.subheadline.weight(.medium))
        .frame(minHeight: 48)
        .padding(.horizontal, 16)
    }

    private func tile(_ moment: ViewingMoment) -> some View {
        let mark = moment.mark
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if let seek {
                    guard mark.filmID == filmID, mark.sourceID == sourceID else { return }
                    seek(mark.position)
                } else if opening == nil { opening = moment }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    MomentStill(mark: mark)
                        .overlay {
                            if opening?.id == mark.id {
                                ProgressView().tint(.white).padding(8).background(.black.opacity(0.6), in: Circle())
                            }
                        }
                    Text(mark.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    if !moment.note.isEmpty {
                        Text(moment.note).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("从该时刻播放")
            HStack(spacing: 4) {
                if moment.collection.isEmpty {
                    Text(mark.date, style: .date)
                } else {
                    Label(moment.collection, systemImage: "folder")
                }
                Spacer(minLength: 0)
                Menu {
                    Button("编辑备注与合集", systemImage: "pencil") { editing = moment }
                    Button("删除时刻", systemImage: "trash", role: .destructive) { removing = moment }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.body)
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("管理精彩时刻")
                .help("管理精彩时刻")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func reload() async {
        do {
            let rows = try await session.viewing.moments(filmID: filmID, sourceID: sourceID)
            guard !Task.isCancelled else { return }
            if let collection, !rows.contains(where: { $0.collection == collection }) { self.collection = nil }
            moments = rows
        } catch { if !Task.isCancelled { failure = readableError(error) } }
        if !Task.isCancelled { loaded = true }
    }
}

private struct MomentStill: View {
    let mark: ViewingMark
    @Environment(BeachSession.self) private var session
    @State private var image: UIImage?

    var body: some View {
        Color.black.opacity(0.85)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: "bookmark.fill").font(.title2).foregroundStyle(.white.opacity(0.55))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Text(PlaybackGeometry.timestamp(mark.position))
                    .font(.caption.bold()).monospacedDigit().foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .task(id: mark.id) {
                guard let data = try? await session.viewing.momentJPEG(mark.id), !Task.isCancelled else { return }
                image = UIImage(data: data)
            }
            .onDisappear { image = nil }
    }
}

private struct MomentEditor: View {
    let moment: ViewingMoment
    let collections: [String]
    @Environment(BeachSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var note: String
    @State private var collection: String
    @State private var saving = false
    @State private var failure: String?

    init(moment: ViewingMoment, collections: [String]) {
        self.moment = moment
        self.collections = collections
        _note = State(initialValue: moment.note)
        _collection = State(initialValue: moment.collection)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    MomentStill(mark: moment.mark)
                    Text(moment.mark.title).font(.headline)
                    Text(moment.mark.date.formatted()).font(.footnote).foregroundStyle(.secondary)
                }
                Section("备注") {
                    TextField("备注（最多 500 字）", text: $note, axis: .vertical).lineLimit(2...6)
                }
                Section("合集") {
                    TextField("输入合集名，留空移出合集", text: $collection)
                    if !collections.isEmpty {
                        Menu("选择已有合集", systemImage: "folder") {
                            ForEach(collections, id: \.self) { name in Button(name) { collection = name } }
                        }
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .beachBackground(grouped: true)
            .navigationTitle("编辑时刻").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saving = true
                        Task {
                            do {
                                try await session.viewing.editMoment(moment.id, note: note, collection: collection)
                                session.momentRevision += 1
                                dismiss()
                            } catch {
                                failure = readableError(error)
                                saving = false
                            }
                        }
                    }.disabled(saving)
                }
            }
            .interactiveDismissDisabled(saving)
        }
    }
}
