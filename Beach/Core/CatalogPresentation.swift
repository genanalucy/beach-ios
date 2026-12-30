import Foundation

enum CatalogPresentation {
    static func hero<Item: Identifiable>(_ films: [Item]) -> [Item] {
        var seen = Set<Item.ID>()
        return films.filter { seen.insert($0.id).inserted }.prefix(8).map { $0 }
    }

    static func recent<Item: Identifiable>(_ films: [Item]) -> [Item] {
        var seen = Set<Item.ID>()
        var preview = [Item]()
        for film in films where seen.insert(film.id).inserted {
            preview.append(film)
            if preview.count == 6 { break }
        }
        return preview
    }

    static func subtitle(code: String?, title: String) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespacesAndNewlines),
              code.contains(where: \.isNumber) else { return nil }
        func compact(_ text: String) -> String {
            text.uppercased().filter { !$0.isWhitespace && !"-_‐‑－".contains($0) }
        }
        let text = compact(title)
        let number = compact(code)
        var remaining = text[...]
        while let match = remaining.range(of: number) {
            let end = match.upperBound
            let before = number.first?.isNumber != true || match.lowerBound == text.startIndex ||
                !text[text.index(before: match.lowerBound)].isNumber
            if before && (end == text.endIndex || !text[end].isNumber) { return nil }
            remaining = text[text.index(after: match.lowerBound)...]
        }
        return code
    }
}
