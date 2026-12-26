import SwiftUI
import UniformTypeIdentifiers

struct PlayerPopup<Content: View>: View {
    let menu: PlayerControlTimer.Menu
    let width: CGFloat
    let dismiss: () -> Void
    @ViewBuilder var content: Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height
            let filmMenu = menu == .filmActions
            let alignment: Alignment = filmMenu ? .bottomLeading :
                (wide && menu == .subtitles ? .trailing : .topTrailing)
            let height = min(440, max(0, (wide ? proxy.size.height : proxy.size.height * 0.6) - 20))
            ZStack(alignment: alignment) {
                Color.clear.ignoresSafeArea().contentShape(Rectangle())
                    .onTapGesture(perform: dismiss)
                    .accessibilityHidden(true)
                Group {
                    if filmMenu {
                        ViewThatFits(in: .vertical) {
                            content.fixedSize(horizontal: false, vertical: true)
                            ScrollView { content }.scrollBounceBehavior(.basedOnSize)
                        }
                    } else {
                        content.frame(maxHeight: height)
                    }
                }
                    .frame(width: min(width, max(0, proxy.size.width - 24)))
                    .background(.white.opacity(reduceTransparency ? 1 : (filmMenu ? 0 : 0.42)))
                    .background(filmMenu ? Material.ultraThin : Material.regular)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(.white.opacity(filmMenu ? 0.35 : 0.75), lineWidth: 0.8)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.16), radius: 18, y: 5)
                    .foregroundStyle(Color.primary)
                    .tint(Color.beachAccent)
                    .environment(\.colorScheme, .light)
                    .frame(maxHeight: height, alignment: alignment)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .accessibilityAction(.escape, dismiss)
            }
        }
    }
}

struct PlayerSubtitlePanel: View {
    static let detailWidth: CGFloat = 354
    let session: SubtitleSession
    let embedded: [PlayerTrack]
    let currentIndex: Int32
    let dismiss: () -> Void

    private enum Page { case menu, tracks, settings }
    @State private var page = Page.menu
    @State private var importing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var native: [PlayerTrack] { embedded.filter { $0.id >= 0 } }
    private var selected: SubtitleSession.Choice {
        session.choice ?? (currentIndex >= 0 ? .embedded(currentIndex) : .off)
    }
    private var choices: [SubtitleSession.Choice] {
        session.matches.map { .online($0.id) } + (session.filename == nil ? [] : [.imported])
            + native.map { .embedded($0.id) }
    }
    private var summary: String {
        if session.pending != nil { return "正在加载字幕…" }
        switch selected {
        case .off:
            if session.matching && session.choice == nil { return "正在匹配迅雷字幕…" }
            return "已关闭"
        case .online(let id):
            return session.matches.first { $0.id == id }?.name ?? "迅雷字幕"
        case .imported:
            return session.filename ?? "本地字幕"
        case .embedded(let id):
            return native.first { $0.id == id }?.name ?? "内嵌字幕"
        }
    }

    var body: some View {
        PlayerPopup(menu: .subtitles, width: page == .menu ? 244 : Self.detailWidth, dismiss: dismiss) {
            VStack(spacing: 0) {
                if page == .menu {
                    ViewThatFits(in: .vertical) {
                        menu.fixedSize(horizontal: false, vertical: true)
                        ScrollView { menu }
                    }
                } else {
                    header
                    Divider()
                    ScrollView {
                        if page == .tracks { tracks }
                        else { PlayerSubtitleSettings(session: session) }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: page)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): session.importFile(url)
            case .failure: session.error = "无法打开字幕文件"
            }
        }
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { page = .tracks } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        let number = (choices.firstIndex(of: selected) ?? -1) + 1
                        Text("主字幕 [\(number)/\(choices.count)]").monospacedDigit()
                        Text(summary).font(.footnote).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right").font(.footnote.bold())
                }
                .frame(minHeight: 62).contentShape(Rectangle())
            }
            if let error = session.error {
                Text(error).font(.footnote).foregroundStyle(.red).padding(.vertical, 4)
            }
            Button { importing = true } label: {
                Label("导入字幕", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
            }
            Divider().padding(.vertical, 5)
            Button { page = .settings } label: {
                Label("字幕设置", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
            }
        }
        .font(.body)
        .padding(.horizontal, 20).padding(.vertical, 10)
    }

    private var header: some View {
        HStack {
            Button { page = .menu } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("返回字幕菜单")
            Text(page == .tracks ? "主字幕" : "字幕设置").font(.headline)
            Spacer()
            Button(action: dismiss) {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("关闭面板")
        }
        .font(.subheadline.weight(.semibold))
        .padding(4)
    }

    private var tracks: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("关闭字幕", choice: .off)
            if session.onlineEnabled {
                section("迅雷字幕")
                if session.matching {
                    ProgressView("正在匹配…").controlSize(.small).padding(.vertical, 8)
                } else if session.matches.isEmpty {
                    Text(session.matchFailed ? "暂时无法获取字幕" : "未匹配到字幕")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 8)
                }
                ForEach(session.matches) { item in
                    row(item.name, detail: item.detail, choice: .online(item.id), loading: session.pending == .online(item))
                }
            }
            if let name = session.filename {
                section("已导入")
                row(name, choice: .imported)
            }
            if !native.isEmpty {
                section("内嵌字幕")
                ForEach(native) { track in row(track.name, choice: .embedded(track.id)) }
            }
        }
        .padding(.horizontal, 18).padding(.bottom, 16)
    }

    private func section(_ name: String) -> some View {
        Text(name).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.top, 14).padding(.bottom, 4)
    }

    private func row(_ name: String, detail: String? = nil, choice: SubtitleSession.Choice,
                     loading: Bool = false) -> some View {
        Button {
            session.select(choice)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.subheadline).lineLimit(2).truncationMode(.middle)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if loading {
                    ProgressView().controlSize(.small)
                } else if choice == selected {
                    Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(Color.beachAccent)
                }
            }
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(choice == selected ? .isSelected : [])
        .overlay(alignment: .bottom) { Divider() }
    }
}
