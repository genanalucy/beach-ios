import ImageIO
import SwiftUI
import UIKit

struct Poster: View {
    let client: Peach
    let cache: CatalogCache
    let film: Film
    var landscape = false
    @State private var loaded: (key: String, image: UIImage)?

    var body: some View {
        let key = landscape ? film.landscapeID : film.artworkID
        (landscape ? Color.black : Color.secondary.opacity(0.12))
            .overlay {
                if let loaded, loaded.key == key {
                    Image(uiImage: loaded.image).resizable().aspectRatio(contentMode: landscape ? .fit : .fill)
                } else if !landscape {
                    Image(systemName: "film").font(.title2).foregroundStyle(.secondary)
                }
            }
            .accessibilityHidden(true)
            .task(id: key) {
                guard let key else { return }
                var value = await cache.poster(client, film, landscape: landscape)
                if landscape, value == nil, !Task.isCancelled {
                    // The cached home can appear before the Emby index is restored.
                    if let store = client.emby, await store.missingIndex { return }
                    value = await cache.poster(client, film, landscape: false)
                }
                if let value, !Task.isCancelled { loaded = (key, value) }
            }
    }
}

extension CatalogCache {
    fileprivate func poster(_ client: Peach, _ film: Film, landscape: Bool) async -> UIImage? {
        guard let key = (landscape ? film.landscapeID : film.artworkID) as NSString? else { return nil }
        if let memory = decoded.object(forKey: key) { return memory }
        let bytes = await image(film, landscape: landscape) {
            try? await client.artwork(film, landscape: landscape) { original in
                guard let source = CGImageSourceCreateWithData(original as CFData, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: landscape ? 1600 : 960,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { return nil }
                return UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85)
            }
        }
        guard !Task.isCancelled, let bytes else { return nil }
        if let memory = decoded.object(forKey: key) { return memory }
        guard let raw = UIImage(data: bytes) else { return nil }
        let image = raw.preparingForDisplay() ?? raw
        decoded.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height) * 4)
        return image
    }
}
