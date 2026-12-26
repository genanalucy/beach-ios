import SwiftUI

private struct CollectionPreview {
    var later = 0
    var favorites = 0
    var watching = 0
    var tickets: [Film] = []
    var liked: [Film] = []
    var continuing: [Film] = []
    var smartLists: [SmartPlaylist] = []
}

private extension EmbyStore {
    func collectionPreview() -> CollectionPreview {
        var result = CollectionPreview()
        result.smartLists = smartPlaylists
        var recent: [(date: String, id: Int)] = []
        for id in ordered {
            guard let film = cards[id] else { continue }
            if film.state.later {
                result.later += 1
                if result.tickets.count < 3 { result.tickets.append(film) }
            }
            if liked(film) {
                result.favorites += 1
                if result.liked.count < 3 { result.liked.append(film) }
            }
            if hasHistory(film), film.state.resume != nil {
                result.watching += 1
                let date = last(id)
                let index = recent.firstIndex { $0.date < date } ?? recent.count
                if index < 3 {
                    recent.insert((date, id), at: index)
                    if recent.count > 3 { recent.removeLast() }
                }
            }
        }
        result.continuing = recent.compactMap { cards[$0.id] }
        return result
    }
}

struct ViewingCollections: View {
    @Environment(BeachSession.self) private var session
    @State private var preview = CollectionPreview()
    @ScaledMetric(relativeTo: .body) private var ticketHeight: CGFloat = 130

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(spacing: 4) {
                NavigationLink { BrowseFilms(scope: "later") } label: {
                    heading("待看", count: preview.later)
                }
                if preview.tickets.isEmpty {
                    NavigationLink { BrowseFilms(scope: "later") } label: {
                        empty("暂无待看影片", icon: "ticket")
                    }
                } else {
                    tickets
                }
            }
            HStack(spacing: 14) {
                NavigationLink { BrowseFilms(scope: "favorite") } label: {
                    shelf("收藏", count: preview.favorites, films: preview.liked, icon: "heart")
                }
                NavigationLink { WatchHistory(scope: "unfinished") } label: {
                    shelf("在看", count: preview.watching, films: preview.continuing, icon: "play.circle")
                }
            }
            VStack(spacing: 4) {
                NavigationLink { Playlists(film: nil) } label: {
                    heading("播放列表", count: session.playlists.count + preview.smartLists.count)
                }
                if session.playlists.isEmpty && preview.smartLists.isEmpty {
                    NavigationLink { Playlists(film: nil) } label: {
                        empty("创建片单", icon: "text.badge.plus")
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(preview.smartLists.prefix(3)) { list in
                            NavigationLink { BrowseFilms(smart: list) } label: {
                                playlistRow(name: list.name, symbol: "sparkles", subtitle: "智能片单")
                            }
                        }
                        ForEach(session.playlists.prefix(max(0, 3 - preview.smartLists.count))) { list in
                            NavigationLink { PlaylistDetail(listID: list.id) } label: {
                                playlistRow(name: list.name, symbol: "list.bullet.rectangle.fill", subtitle: "\(list.assetIDs.count) 部")
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .background { panel }
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .task(id: session.historyRevision) {
            guard let store = session.client.emby else { return }
            let value = await store.collectionPreview()
            guard !Task.isCancelled else { return }
            preview = value
        }
    }

    private func playlistRow(name: String, symbol: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(Color(red: 0.73, green: 0.66, blue: 1))
            Text(name).font(.body.weight(.medium)).lineLimit(1)
            Spacer(minLength: 0)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    private var panel: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return shape.fill(.black.opacity(0.39))
            .overlay { shape.stroke(.white.opacity(0.18), lineWidth: 0.8) }
    }

    private func heading(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Text(count.formatted()).monospacedDigit()
            Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.subheadline.bold())
            Spacer()
        }
        .font(.headline)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func empty(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 90)
            .background { panel }
    }

    private func shelf(_ label: String, count: Int, films: [Film], icon: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 6) {
                Text(count.formatted()).font(.largeTitle.bold()).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.55)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary).padding(.top, 7)
            }
            Text(label).font(.body.weight(.medium))
            GeometryReader { area in
                let width = min(61, area.size.width * 0.45)
                if films.isEmpty {
                    Image(systemName: icon).font(.largeTitle).foregroundStyle(.white.opacity(0.24))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                } else {
                    ZStack {
                        ForEach(Array(films.enumerated().reversed()), id: \.element.id) { index, film in
                            let spread = CGFloat(index) - CGFloat(films.count - 1) / 2
                            poster(film, width: width)
                                .rotationEffect(.degrees(Double(spread) * 10))
                                .offset(x: spread * width * 0.48, y: -spread * 4)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(height: 100)
        }
        .padding(15)
        .frame(maxWidth: .infinity)
        .background { panel }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label)，\(count) 部")
    }

    private var tickets: some View {
        let films = preview.tickets
        let depth = CGFloat(films.count - 1)
        return ZStack {
            ForEach(Array(films.enumerated().reversed()), id: \.element.id) { index, film in
                NavigationLink { FilmDetail(initial: film) } label: {
                    ticket(film, index: index)
                }
                .rotationEffect(.degrees(index == 1 ? -3 : (index == 2 ? 2.5 : 0)))
                .offset(y: CGFloat(index) * 20)
                .allowsHitTesting(index == 0)
                .accessibilityHidden(index != 0)
            }
        }
        .frame(maxWidth: 540)
        .frame(maxWidth: .infinity)
        .padding(.bottom, depth == 0 ? 0 : depth * 20 + 8)
    }

    private func ticket(_ film: Film, index: Int) -> some View {
        let colors = [Color(red: 0.39, green: 0.33, blue: 0.16),
                      Color(red: 0.56, green: 0.32, blue: 0.25),
                      Color(red: 0.31, green: 0.24, blue: 0.21)]
        return HStack(spacing: 12) {
            poster(film, width: 66)
            VStack(alignment: .leading, spacing: 12) {
                Text(film.title).font(.subheadline.bold()).lineLimit(2)
                if let date = film.releaseDate, !date.isEmpty {
                    Text("\(String(date.prefix(10))) 上映").font(.caption).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            Canvas { context, size in
                var seam = Path()
                seam.move(to: .zero)
                seam.addLine(to: CGPoint(x: 0, y: size.height))
                context.stroke(seam, with: .color(.black.opacity(0.38)),
                               style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                let bars: [CGFloat] = [4, 2, 3, 1, 4, 4, 1, 3, 2, 4, 1, 2, 1, 3, 4, 1, 3, 1, 4, 2]
                let scale = size.height / (bars.reduce(0, +) + CGFloat(bars.count - 1) * 2)
                var y: CGFloat = 0
                for height in bars {
                    let bar = CGRect(x: 17, y: y, width: 28, height: height * scale)
                    context.fill(Path(bar), with: .color(.white.opacity(0.85)))
                    y += (height + 2) * scale
                }
            }
            .frame(width: 50, height: 92)
            .accessibilityHidden(true)
        }
        .padding(14)
        .frame(minHeight: ticketHeight)
        .background(LinearGradient(colors: [colors[index], Color(red: 0.15, green: 0.12, blue: 0.10)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(CinemaStub())
        .shadow(color: .black.opacity(0.24), radius: 7, y: 4)
    }

    private func poster(_ film: Film, width: CGFloat) -> some View {
        Poster(client: session.client, cache: session.cache, film: film)
            .frame(width: width, height: width * 1.5)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .shadow(color: .black.opacity(0.22), radius: 3, y: 2)
    }
}

private struct CinemaStub: Shape {
    func path(in rect: CGRect) -> Path {
        let x = rect.maxX - 64
        var path = Path(roundedRect: rect, cornerRadius: 12)
        for y in [rect.minY, rect.maxY] {
            path = path.subtracting(Path(ellipseIn: CGRect(x: x - 9, y: y - 9, width: 18, height: 18)))
        }
        return path
    }
}
