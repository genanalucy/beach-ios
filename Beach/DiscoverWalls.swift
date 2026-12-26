import SwiftUI
import UIKit

extension Peach {
    func discover<T: Decodable>(_ suffix: String, params: [String: String]) async throws -> T {
        let bytes = try await data("/api/beach/discover" + suffix, params)
        let decoder = JSONDecoder()
        if emby == nil { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        return try decoder.decode(T.self, from: bytes)
    }
}

struct EntityIcon: View {
    @Environment(BeachSession.self) private var session
    let kind: FacetKind
    let name: String
    var size: CGFloat = 48
    var available: Bool = true
    var square = false
    @State private var image: UIImage?
    private static let pictures = NSCache<NSString, UIImage>()

    var body: some View {
        let key = "\(session.id)/\(kind.rawValue)/\(name)"
        ZStack {
            Color.secondary.opacity(0.16)
            if let image {
                Image(uiImage: image).resizable()
                    .aspectRatio(contentMode: kind == .actor ? .fill : .fit)
            } else {
                Text(String(name.prefix(2))).font(.system(size: size * 0.32, weight: .semibold))
                    .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.6)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: square ? 8 : (kind == .actor ? size / 2 : size / 4)))
        .accessibilityHidden(true)
        .task(id: key) {
            image = Self.pictures.object(forKey: key as NSString)
            guard available, image == nil else { return }
            let params = ["kind": kind.rawValue, "name": name]
            guard let bytes = try? await session.client.data("/api/beach/discover-art", params),
                  let raw = UIImage(data: bytes), !Task.isCancelled else { return }
            let value = await raw.byPreparingThumbnail(ofSize: CGSize(width: 192, height: 192)) ?? raw
            guard !Task.isCancelled else { return }
            Self.pictures.countLimit = 180
            Self.pictures.setObject(value, forKey: key as NSString)
            image = value
        }
    }
}

struct DiscoverWalls: View {
    @Environment(BeachSession.self) private var session
    @State private var actors: [WallEntry] = []
    @State private var studios: [WallEntry] = []
    @State private var page = 0
    @State private var loadedSeed: Int?
    @State private var moreActors = false
    @State private var moreStudios = false
    @State private var pending: UUID?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !actors.isEmpty || moreActors || !studios.isEmpty {
                HStack(spacing: 14) {
                    directory(.actor)
                    directory(.studio)
                    Spacer()
                    Button {
                        session.wallSeed = WallPage.randomSeed()
                    } label: {
                        Label("换一批", systemImage: "shuffle")
                    }.font(.subheadline).disabled(pending != nil)
                }.padding(.horizontal)
                if !actors.isEmpty || moreActors { rail(.actor, actors, moreActors) }
                if !studios.isEmpty { rail(.studio, studios, moreStudios) }
            }
            if let failure { RetryStrip(message: failure) { await load(reset: false) } }
        }
        .task(id: [session.revision, session.wallSeed]) { await load(reset: true) }
    }

    private func directory(_ kind: FacetKind) -> some View {
        NavigationLink { FacetList(kind: kind) } label: {
            HStack(spacing: 5) {
                Text(kind.title).font(.headline)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain)
    }

    private func rail(_ kind: FacetKind, _ rows: [WallEntry], _ more: Bool) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: kind == .actor ? 12 : 18) {
                ForEach(rows) { entry in
                    NavigationLink {
                        BrowseFilms(facet: BeachFollow(kind: kind.rawValue, name: entry.name))
                    } label: {
                        if kind == .actor {
                            VStack(spacing: 6) {
                                EntityIcon(kind: kind, name: entry.name, size: 56, available: entry.image)
                                Text(entry.name).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                            }.frame(width: 68)
                        } else {
                            HStack(spacing: 6) {
                                EntityIcon(kind: kind, name: entry.name, size: 27, available: entry.image)
                                Text(entry.name).lineLimit(1).font(.subheadline.weight(.medium))
                            }.frame(minHeight: 44)
                        }
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .topTrailing) {
                        if session.client.emby != nil {
                            Text("\(entry.count)").font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.black.opacity(0.68), in: Capsule())
                                .offset(y: kind == .actor ? 0 : -5)
                                .allowsHitTesting(false)
                        }
                    }
                    .accessibilityLabel("\(entry.name)，\(entry.count) 部")
                }
                if more {
                    Button(rows.isEmpty ? "更多演员" : "更多", systemImage: "arrow.right.circle") { Task { await load(reset: false) } }
                        .disabled(pending != nil)
                }
            }.scrollTargetLayout()
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .id(loadedSeed)
    }

    private func load(reset: Bool) async {
        guard reset || pending == nil else { return }
        let token = UUID()
        pending = token
        defer { if pending == token { pending = nil } }
        let seed = session.wallSeed
        let index = reset || loadedSeed != seed ? 0 : page + 1
        do {
            let rows: WallPage = try await session.client.discover("", params: ["page": "\(index)", "seed": "\(seed)"])
            guard pending == token && seed == session.wallSeed && !Task.isCancelled else { return }
            func merged(_ previous: [WallEntry], _ incoming: [WallEntry]) -> [WallEntry] {
                var ids = Set<String>()
                return ((index == 0 ? [] : previous) + incoming).filter { ids.insert($0.id).inserted }
            }
            actors = merged(actors, rows.visibleActors)
            studios = merged(studios, rows.studios)
            moreActors = rows.actors.count == WallPage.pageSize
            moreStudios = rows.studios.count == WallPage.pageSize
            loadedSeed = seed
            page = index
            failure = nil
        } catch {
            if !Task.isCancelled && pending == token { failure = readableError(error) }
        }
    }
}
