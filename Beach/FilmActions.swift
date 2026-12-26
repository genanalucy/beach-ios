import SwiftUI

enum FilmActionLayout { case grid, compact, menu }

struct FilmActions: View {
    @Environment(BeachSession.self) private var session
    let film: Film
    var layout: FilmActionLayout = .grid
    var onPresentationChanged: (Bool) -> Void = { _ in }
    @State private var explaining = false
    @State private var feedbackTick = 0

    private var current: Film { session.displayed(film) }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 7), count: 3)
    }

    var body: some View {
        Group {
            switch layout {
            case .compact:
                HStack(spacing: 0) { buttons }
            case .menu:
                VStack(alignment: .leading, spacing: 0) {
                    buttons
                    playlist
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            case .grid:
                LazyVGrid(columns: columns, spacing: 6) {
                    buttons
                    playlist
                }
            }
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: feedbackTick)
        .sheet(isPresented: $explaining, onDismiss: { onPresentationChanged(false) }) {
            NavigationStack { ReasonEditor(film: current) }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var playlist: some View {
        FilmPlaylistButton(film: current, layout: layout, onPresentationChanged: onPresentationChanged)
    }

    @ViewBuilder private var buttons: some View {
        let item = current
        let state = item.state
        let rejected = state.feedback == "dislike"
        let seen = state.feedback == "seen"
        action("喜欢", "heart", active: state.favorite, tint: .pink) {
            edit(.favorite(!state.favorite), item)
        }
        action("不合口味", "hand.thumbsdown", active: rejected, tint: .orange) {
            edit(.feedback(rejected ? "" : "dislike"), item)
        }
        action("喜欢理由", "square.and.pencil", active: !state.likeReason.isEmpty) {
            onPresentationChanged(true)
            explaining = true
        }
        action("看过了", "eye", active: seen) {
            edit(.feedback(seen ? "" : "seen"), item)
        }
        action("稍后再看", "bookmark", active: state.later) {
            edit(.later(!state.later), item)
        }
    }

    private func action(_ title: String, _ symbol: String, active: Bool, tint: Color = .blue,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            ActionLabel(title: title, symbol: symbol, active: active, layout: layout, tint: tint)
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(title)
    }

    private func edit(_ change: DailyEdit, _ film: Film) {
        feedbackTick += 1
        Task { await session.edit(change, for: film) }
    }
}

private struct ActionLabel: View {
    let title: String
    let symbol: String
    let active: Bool
    let layout: FilmActionLayout
    let tint: Color

    private var icon: some View {
        Image(systemName: symbol)
            .symbolVariant(active && symbol != "list.bullet" && symbol != "square.and.pencil" ? .fill : .none)
    }

    var body: some View {
        switch layout {
        case .compact:
            icon.font(.system(size: symbol == "list.bullet" ? 21 : 18, weight: .medium))
                .foregroundStyle(active ? tint : Color.white)
                .shadow(color: .black.opacity(0.65), radius: 2)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        case .menu:
            HStack(spacing: 12) {
                icon.frame(width: 22).foregroundStyle(active ? tint : Color.primary)
                Text(title).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if active {
                    Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(tint)
                }
            }
            .font(.body)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        case .grid:
            HStack(spacing: 5) {
                icon
                Text(title).lineLimit(1).minimumScaleFactor(0.78)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(active ? tint : Color.primary.opacity(0.86))
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(active ? tint.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(active ? tint.opacity(0.5) : Color.secondary.opacity(0.3)) }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
    }
}

struct FilmPlaylistButton: View {
    @Environment(BeachSession.self) private var session
    let film: Film
    var layout: FilmActionLayout = .compact
    var onPresentationChanged: (Bool) -> Void = { _ in }
    @State private var showing = false

    var body: some View {
        let inList = session.playlists.contains { $0.assetIDs.contains(film.id) }
        Button {
            onPresentationChanged(true)
            showing = true
        } label: {
            ActionLabel(title: "播放列表", symbol: "list.bullet", active: inList, layout: layout, tint: .blue)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("播放列表")
        .accessibilityAddTraits(inList ? .isSelected : [])
        .help("播放列表")
        .sheet(isPresented: $showing, onDismiss: { onPresentationChanged(false) }) {
            NavigationStack {
                Playlists(film: film).toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { showing = false } }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}

private struct ReasonEditor: View {
    @Environment(BeachSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    let film: Film
    @State private var reason: String

    init(film: Film) {
        self.film = film
        _reason = State(initialValue: film.state.likeReason)
    }

    private var trimmed: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var length: Int { trimmed.unicodeScalars.count }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $reason)
                    .focused($editing)
                    .frame(minHeight: 100)
                    .accessibilityLabel("喜欢理由")
            } header: {
                Text(film.title).lineLimit(2).textCase(nil)
            } footer: {
                HStack {
                    if !reason.isEmpty {
                        Button("清空", role: .destructive) { reason = "" }
                    }
                    Spacer()
                    Text("\(length) / 2000").monospacedDigit()
                        .foregroundStyle(length > 2000 ? Color.red : Color.secondary)
                }
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("喜欢理由")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { editing = true }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    let value = trimmed
                    dismiss()
                    Task { await session.edit(.reason(value), for: film) }
                }
                .disabled(length > 2000 || trimmed == film.state.likeReason)
            }
        }
    }
}

struct FilmWatchStats: View {
    @Environment(BeachSession.self) private var session
    let film: Film
    var knownDuration: Double? = nil

    var body: some View {
        let state = session.displayed(film).state
        let duration = state.duration > 0 ? state.duration : (knownDuration ?? film.duration ?? 0)
        let left = state.duration > 0 ? state.leaveRatio : (duration > 0 ? state.position / duration : 0)
        HStack(spacing: 20) {
            meter("离开位置", state.position, left, .blue)
            meter("真实观看", state.playSeconds, duration > 0 ? state.playSeconds / duration : 0, .teal)
        }
    }

    private func meter(_ title: String, _ seconds: Double, _ ratio: Double, _ tint: Color) -> some View {
        let value = ratio.isFinite ? max(0, ratio) : 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text(title).fontWeight(.medium)
                Spacer(minLength: 0)
                Text(value, format: .percent.precision(.fractionLength(0)))
                    .fontWeight(.semibold).monospacedDigit()
            }
            .font(.subheadline).lineLimit(1).minimumScaleFactor(0.7)
            ProgressView(value: min(value, 1)).tint(tint)
            Text(PlaybackGeometry.timestamp(seconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
