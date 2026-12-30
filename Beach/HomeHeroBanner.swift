import SwiftUI
import UIKit

struct HomeHeroBanner: View {
    @Environment(BeachSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(BeachBackgroundStyle.storageKey) private var style: BeachBackgroundStyle = .bay
    @Environment(\.colorScheme) private var scheme
    let items: [Film]
    let row: HomeLayout.Row
    let libraryName: String?
    let destination: AnyView
    let changing: Bool
    let shuffle: () async -> Void
    var immersiveTop = false
    @State private var currentIndex = 0

    private var topSafeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.safeAreaInsets.top
        ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.keyWindow?.safeAreaInsets.top
        ?? 54
    }

    var body: some View {
        let bg = style.base(scheme)
        ZStack(alignment: .topLeading) {
            TabView(selection: $currentIndex) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    NavigationLink { FilmDetail(initial: session.displayed(item)) } label: {
                        Poster(client: session.client, cache: session.cache, film: session.displayed(item), landscape: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                    }.buttonStyle(.plain).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .aspectRatio(immersiveTop ? 0.65 : 0.82, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: immersiveTop ? 620 : 500)
            .overlay {
                LinearGradient(stops: [
                    .init(color: .black.opacity(immersiveTop ? 0.44 : 0.24), location: 0),
                    .init(color: .black.opacity(immersiveTop ? 0.16 : 0.0), location: 0.16),
                    .init(color: .clear, location: 0.28), .init(color: .clear, location: 0.48),
                    .init(color: bg.opacity(0.58), location: 0.70),
                    .init(color: bg.opacity(0.93), location: 0.86), .init(color: bg, location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topLeading) {
                sourceControl
                    .padding(.top, immersiveTop ? topSafeInset + 48 : 14)
                    .padding(.leading, 16)
            }
            .overlay(alignment: .topTrailing) {
                if let shown = items[safe: currentIndex] {
                    favoriteButton(session.displayed(shown))
                        .padding(.top, immersiveTop ? topSafeInset + 44 : 10)
                        .padding(.trailing, 12)
                }
            }
            .overlay(alignment: .bottom) {
                if let shown = items[safe: currentIndex] {
                    editorial(session.displayed(shown))
                }
            }
        }
        .onChange(of: items.map(\.id)) { _, _ in currentIndex = min(currentIndex, max(0, items.count - 1)) }
        .task(id: "\(items.map(\.id))-\(currentIndex)-\(scenePhase == .active)-\(reduceMotion)") {
            guard items.count > 1, !reduceMotion, scenePhase == .active else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, !items.isEmpty else { return }
            withAnimation(.easeInOut(duration: 0.45)) { currentIndex = (currentIndex + 1) % items.count }
        }
    }

    private var sourceControl: some View {
        Group {
            if row.source == .recommended {
                Button { Task { await shuffle() } } label: {
                    HStack(spacing: 6) {
                        if changing { ProgressView().tint(.white) } else { Image(systemName: "shuffle") }
                        Text(libraryName ?? row.source.title)
                    }
                }.disabled(changing)
            } else {
                NavigationLink { destination } label: {
                    HStack(spacing: 5) {
                        Text(libraryName ?? row.source.title)
                        Text("\(items.count)").foregroundStyle(.white.opacity(0.65))
                        Image(systemName: "chevron.right").font(.caption.bold())
                    }
                }
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .background {
            Capsule().fill(.ultraThinMaterial)
                .overlay(Capsule().fill(.black.opacity(0.24)))
                .overlay(Capsule().stroke(.white.opacity(0.20), lineWidth: 0.5))
        }
        .environment(\.colorScheme, .dark)
    }

    private func favoriteButton(_ shown: Film) -> some View {
        Button { Task { await session.edit(.favorite(!shown.state.favorite), for: shown) } } label: {
            Image(systemName: shown.state.favorite ? "heart.fill" : "heart")
                .foregroundStyle(shown.state.favorite ? Color(red: 1, green: 0.33, blue: 0.49) : .white)
                .frame(width: 40, height: 40)
                .background {
                    Circle().fill(.ultraThinMaterial)
                        .overlay(Circle().fill(.black.opacity(0.24)))
                        .overlay(Circle().stroke(.white.opacity(0.20), lineWidth: 0.5))
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(shown.state.favorite ? "取消收藏" : "收藏")
        .environment(\.colorScheme, .dark)
    }

    private func editorial(_ shown: Film) -> some View {
        let year = shown.releaseDate.flatMap { text -> String? in
            let prefix = String(text.prefix(4))
            return prefix.count == 4 && prefix.allSatisfy({ ("0"..."9").contains($0) }) ? prefix : nil
        }
        let tag = shown.tags.first(where: { !$0.isEmpty }) ?? shown.studio.flatMap { $0.isEmpty ? nil : $0 }
        return VStack(spacing: 8) {
            VStack(spacing: 5) {
                Text(shown.title)
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
                HStack(spacing: 6) {
                    if shown.state.rating > 0 {
                        Image(systemName: "star.fill").foregroundStyle(Color(red: 1, green: 0.42, blue: 0.34))
                        Text("\(shown.state.rating)")
                        Text("·")
                    }
                    if let year {
                        Text(year)
                        Text("·")
                    }
                    Text(CatalogPresentation.subtitle(code: shown.code, title: shown.title) ?? shown.format)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(.primary.opacity(0.42), lineWidth: 1))
                    if let tag {
                        Text("·")
                        Text(tag).lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(summary(for: shown))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if let resume = shown.state.resume {
                    Capsule().fill(.primary.opacity(0.18))
                        .frame(width: 120, height: 3)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Color.beachAccent)
                                .frame(width: 120 * CGFloat(min(1, max(0, resume.fraction))), height: 3)
                        }
                }
            }
            .padding(.horizontal, 24)
            .allowsHitTesting(false)
            HStack(spacing: 7) {
                ForEach(items.indices, id: \.self) { index in
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) { currentIndex = index }
                    } label: {
                        Circle()
                            .fill(index == currentIndex ? Color.beachAccent : .primary.opacity(0.28))
                            .frame(width: index == currentIndex ? 7 : 6, height: index == currentIndex ? 7 : 6)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 10)
        }
    }

    private func summary(for film: Film) -> String {
        if let reason = film.recommendationReason, !reason.isEmpty { return reason }
        let parts: [String] = [film.performers.prefix(3).joined(separator: " / "), film.studio ?? "", film.series ?? "", film.tags.prefix(4).joined(separator: " · ")].filter { !$0.isEmpty }
        return parts.isEmpty ? film.title : parts.joined(separator: " · ")
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? { indices.contains(index) ? self[index] : nil }
}
