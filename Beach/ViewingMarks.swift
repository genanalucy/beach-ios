import SwiftUI

struct ViewingMarkButton: View {
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "heart.fill")
                .font(.system(size: compact ? 18 : 22, weight: .semibold))
                .foregroundStyle(.pink)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "plus.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .white)
                        .font(.system(size: compact ? 11 : 13, weight: .bold))
                        .offset(x: 3, y: 2)
                }
                .shadow(color: .black.opacity(0.55), radius: 2)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("添加爱心记录")
        .help("添加爱心记录")
    }
}

struct ViewingMarksList: View {
    @Environment(BeachSession.self) private var session
    let marks: [ViewingMark]
    var seek: ((Double) -> Void)? = nil
    @State private var removed = Set<UUID>()
    @State private var loading: UUID?
    @State private var pendingDeletion: ViewingMark?
    @State private var deleting = false
    @State private var failure: String?

    var body: some View {
        let rows = marks.filter { !removed.contains($0.id) }
        List {
            ForEach(rows) { mark in
                HStack(spacing: 8) {
                    Button {
                        if let seek { seek(mark.position); return }
                        guard loading == nil else { return }
                        loading = mark.id
                        Task {
                            defer { loading = nil }
                            do { try await session.playMark(mark) }
                            catch { failure = readableError(error) }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "heart.fill").foregroundStyle(.pink)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(mark.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                Text(mark.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if loading == mark.id { ProgressView() }
                            else {
                                Text(PlaybackGeometry.timestamp(mark.position))
                                    .font(.callout.weight(.semibold)).monospacedDigit().fixedSize()
                                Image(systemName: "play.fill").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Button { pendingDeletion = mark } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除 \(PlaybackGeometry.timestamp(mark.position)) 的爱心记录")
                    .help("删除爱心记录")
                }
                .disabled(loading != nil || deleting)
                .swipeActions(allowsFullSwipe: false) {
                    Button("删除", systemImage: "trash") { pendingDeletion = mark }
                        .tint(.red)
                }
            }
        }
        .overlay {
            if rows.isEmpty { ContentUnavailableView("暂无爱心记录", systemImage: "heart") }
        }
        .beachBackground(grouped: true)
        .navigationTitle("爱心记录").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除这条爱心记录？", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), titleVisibility: .visible, presenting: pendingDeletion) { mark in
            Button("删除爱心记录", role: .destructive) { remove(mark) }
            Button("取消", role: .cancel) {}
        } message: { mark in
            Text("\(mark.title) · \(PlaybackGeometry.timestamp(mark.position))\n\(mark.date.formatted(date: .abbreviated, time: .standard))")
        }
        .alert("操作未完成", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private func remove(_ mark: ViewingMark) {
        guard !deleting, loading == nil else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await session.viewing.remove(mark.id)
                removed.insert(mark.id)
                session.marksChanged()
            } catch { failure = "无法删除爱心记录，请重试。" }
        }
    }
}
