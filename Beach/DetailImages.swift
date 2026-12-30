import SwiftUI
import UIKit

struct DetailImage: View {
    @Environment(BeachSession.self) private var session
    let id: Int
    let index: Int
    let mode: ContentMode
    var accessibilityText: String? = nil
    @State private var picture: UIImage?
    @State private var failed = false
    @State private var retry = 0
    private static let cache = NSCache<NSString, UIImage>()

    var body: some View {
        let key = "\(session.id)-\(id)-\(index)-\(mode == .fit)"
        ZStack {
            if let picture {
                Color.black.overlay {
                    Image(uiImage: picture).resizable().aspectRatio(contentMode: mode)
                }
            } else {
                Color.secondary.opacity(0.09)
                if failed {
                    Button("重新加载", systemImage: "arrow.clockwise") { retry += 1 }
                        .font(.subheadline).foregroundStyle(.secondary)
                } else { ProgressView() }
            }
        }
        .clipped()
        .accessibilityHidden(accessibilityText == nil)
        .accessibilityLabel(accessibilityText ?? "")
        .task(id: "\(key)-\(retry)") {
            let token = key as NSString
            picture = Self.cache.object(forKey: token)
            guard picture == nil else { return }
            failed = false
            let edge: CGFloat = mode == .fit ? 2048 : 660
            guard let bytes = try? await session.client.detailImage(id: id, index: index),
                  !Task.isCancelled, let image = UIImage(data: bytes),
                  let thumb = await image.byPreparingThumbnail(ofSize: CGSize(width: edge, height: edge))
            else { if !Task.isCancelled { failed = true }; return }
            guard !Task.isCancelled else { return }
            Self.cache.totalCostLimit = 32 * 1024 * 1024
            Self.cache.setObject(thumb, forKey: token, cost: Int(thumb.size.width * thumb.size.height * 4))
            picture = thumb
        }
    }
}

struct FilmStills: View {
    let id: Int
    let count: Int
    @State private var page = 1
    @State private var viewing = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("剧照").font(.headline)
                Spacer()
                Button { page = 1; viewing = true } label: {
                    HStack(spacing: 4) {
                        Text("全部 \(count)")
                        Image(systemName: "chevron.right").font(.caption)
                    }.font(.subheadline).foregroundStyle(.secondary)
                }
            }.padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 9) {
                    ForEach(1...count, id: \.self) { index in
                        DetailImage(id: id, index: index, mode: .fill)
                            .frame(width: 200, height: 145)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                            .onTapGesture { page = index; viewing = true }
                            .accessibilityLabel("查看剧照 \(index)")
                            .accessibilityAddTraits(.isButton)
                    }
                }.scrollTargetLayout().padding(.horizontal)
            }.scrollTargetBehavior(.viewAligned)
        }
        .fullScreenCover(isPresented: $viewing) {
            ZStack {
                Color.black.ignoresSafeArea()
                TabView(selection: $page) {
                    ForEach(1...count, id: \.self) { index in
                        if abs(page - index) <= 1 {
                            DetailImage(id: id, index: index, mode: .fit,
                                        accessibilityText: "剧照 \(index)，共 \(count) 张")
                                .tag(index)
                        } else { Color.black.tag(index) }
                    }
                }.tabViewStyle(.page(indexDisplayMode: .never)).ignoresSafeArea()
                VStack {
                    HStack {
                        Text("\(page) / \(count)").font(.subheadline.monospacedDigit())
                        Spacer()
                        Button { viewing = false } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("关闭剧照")
                    }.padding(.horizontal)
                    Spacer()
                }
            }.preferredColorScheme(.dark).tint(.white)
        }
    }
}
