import SwiftUI

struct SourceChooser: View {
    @Environment(BeachSession.self) private var session
    let film: Film
    let current: String?
    let position: Double?
    let cancel: () -> Void
    let select: (BeachSource) -> Void
    @State private var refreshing = false
    @State private var failed = false
    @State private var attempt = 0

    private var sources: [BeachSource] { session.displayed(film).playbackSources }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(sources) { source in
                        Button {
                            select(source)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: source.id == current ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(source.id == current ? Color.beachAccent : Color.secondary)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(label(for: source)).font(.body.weight(.medium))
                                        .lineLimit(2).foregroundStyle(.primary)
                                    if !source.summary.isEmpty {
                                        Text(source.summary).font(.subheadline.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            .multilineTextAlignment(.leading).padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(source.id == current ? .isSelected : [])
                    }
                } header: {
                    if let position, position > 0 {
                        Text("当前播放  " + PlaybackGeometry.timestamp(position)).monospacedDigit()
                    }
                } footer: {
                    if sources.count == 1 {
                        if refreshing {
                            ProgressView("正在查询其他版本…")
                        } else {
                            HStack {
                                Text(failed ? "未能获取其他片源" : "当前只有一个片源")
                                Spacer()
                                Button("重新查询") { attempt += 1 }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .beachBackground(grouped: true)
            .navigationTitle("选择片源").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: cancel) }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: attempt) {
            guard sources.count == 1 else { return }
            refreshing = true
            defer { refreshing = false }
            do {
                try await session.discoverSources(for: film.id)
                failed = false
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    private func label(for source: BeachSource) -> String {
        let matches = sources.filter { $0.displayName == source.displayName }
        guard matches.count > 1, let index = matches.firstIndex(where: { $0.id == source.id }) else {
            return source.displayName
        }
        return "\(source.displayName) · 版本 \(index + 1)"
    }
}
