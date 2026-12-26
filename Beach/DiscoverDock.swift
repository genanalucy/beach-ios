import SwiftUI

@Observable
final class DiscoverDockMotion {
    private(set) var expanded = false
    private(set) var draggedHeight: CGFloat?

    func drag(by translation: CGSize, travel: CGFloat) {
        guard abs(translation.height) > abs(translation.width) else { return }
        let start: CGFloat = expanded ? travel : 0
        draggedHeight = min(travel, max(0, start - translation.height))
    }

    func end(predicted: CGFloat?, reduceMotion: Bool) {
        guard draggedHeight != nil else { return }
        let distance = predicted ?? 0
        settle(to: abs(distance) > 52 ? distance < 0 : expanded, reduceMotion: reduceMotion)
    }

    func settle(to target: Bool, reduceMotion: Bool) {
        // Change both values in one transaction so the last dragged frame is the animation origin.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            expanded = target
            draggedHeight = nil
        }
    }
}

struct DiscoverDock: View {
    @Binding var filters: DiscoverFilters
    let motion: DiscoverDockMotion
    let facets: DiscoverFacets?
    let lockedTag: Bool
    let height: CGFloat
    let failure: String?
    let retry: () async -> Void
    let advanced: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pinnedTags: [String] = []
    @State private var pinnedQuick: [String] = []
    @State private var openHeight: CGFloat?
    @GestureState private var dragging = false

    private var expanded: Bool { motion.expanded }
    private var travel: CGFloat { min(340, max(110, (openHeight ?? height) * 0.46 - 92)) }
    private var extensionHeight: CGFloat { motion.draggedHeight ?? (expanded ? travel : 0) }
    private var accent: Color { scheme == .dark ? Color(red: 0.30, green: 0.62, blue: 1) : Color(uiColor: .systemBlue) }
    private var quickOptions: [String] {
        DiscoverFilters.quickOrder.filter { facets?.quick.contains($0) == true || filters.quick == $0 }
    }
    private var available: [String] { expanded && !pinnedQuick.isEmpty ? pinnedQuick : quickOptions }

    // Counts and ranks change after every tap. Keep the same targets under the finger.
    private func updateOptions() {
        if !expanded {
            openHeight = nil
            pinnedTags = []
            pinnedQuick = []
        } else {
            if openHeight == nil { openHeight = height }
            if pinnedQuick.isEmpty { pinnedQuick = quickOptions }
        }
        var names = Set(pinnedTags)
        let candidates = filters.selectedTags + (facets?.tags.map(\.name) ?? [])
        let additions = candidates.filter { names.insert($0).inserted }
        pinnedTags += additions
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Capsule().fill(.secondary.opacity(0.65)).frame(width: 44, height: 5)
                    .frame(maxWidth: .infinity, minHeight: 26).contentShape(Rectangle())
                    .gesture(pull.exclusively(before: TapGesture().onEnded { toggleDock() }))
                    .accessibilityElement()
                    .accessibilityLabel(expanded ? "收起筛选" : "展开筛选")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggleDock() }
                HStack(spacing: 12) {
                    Button(action: toggleDock) {
                        Label("筛选", systemImage: expanded ? "chevron.down" : "chevron.up")
                            .font(.headline).foregroundStyle(.primary).frame(minHeight: 36)
                    }.buttonStyle(.plain)
                    Spacer(minLength: 0)
                    yearMenu
                    sortMenu
                }
                .lineLimit(1).minimumScaleFactor(0.78).font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        chip("全部", selected: filters.quick.isEmpty && filters.selectedTags.isEmpty) {
                            filters.quick = ""
                            filters.tag = ""
                            filters.tag2 = ""
                        }
                        ForEach(available.prefix(3), id: \.self) { quick($0) }
                        if facets == nil && failure == nil {
                            ProgressView().controlSize(.small).padding(.leading, 8)
                        }
                        if let failure {
                            Button("重试", systemImage: "arrow.clockwise") { Task { await retry() } }
                                .font(.footnote).accessibilityHint(failure)
                        }
                    }.padding(.horizontal, 16)
                }
            }
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if available.count > 3 {
                            ChipRows { ForEach(available.dropFirst(3), id: \.self) { quick($0) } }
                        }
                        let counts = Dictionary((facets?.tags ?? []).map { ($0.name, $0.count) },
                                                uniquingKeysWith: max)
                        ChipRows {
                            ForEach(pinnedTags, id: \.self) { name in
                                let selected = filters.selectedTags.contains(name)
                                chip(name, selected: selected, count: selected ? facets?.total : counts[name],
                                     isTag: true) { toggle(name) }
                            }
                        }
                    }.padding(.horizontal, 16)
                }
                .scrollBounceBehavior(.basedOnSize)
                Divider()
                HStack {
                    Button("清除", systemImage: "xmark.circle") { filters.clearConditions() }
                        .disabled(filters.applied.isEmpty)
                    Spacer()
                    if let facets { Text("\(facets.total) 部").monospacedDigit().foregroundStyle(.secondary) }
                    Spacer()
                    Button("高级筛选", systemImage: "slider.horizontal.3", action: advanced)
                }.font(.subheadline).frame(height: 46).padding(.horizontal, 16)
            }
            .frame(height: extensionHeight)
            .clipped()
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
        }
        .tint(accent)
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18)
                .fill(scheme == .dark ? Color(white: 0.175) : Color(uiColor: .secondarySystemGroupedBackground))
                .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.09), radius: 12, y: -3)
                .ignoresSafeArea(edges: .bottom)
        }
        .sensoryFeedback(.selection, trigger: expanded)
        .sensoryFeedback(.selection, trigger: filters)
        .onChange(of: dragging) { _, active in
            // GestureState is only a cancellation signal, never part of the visible height.
            if !active && motion.draggedHeight != nil {
                Task { @MainActor in
                    await Task.yield()
                    if !dragging { motion.end(predicted: nil, reduceMotion: reduceMotion) }
                }
            }
        }
        .onChange(of: expanded, initial: true) { updateOptions() }
        .onChange(of: facets) { updateOptions() }
        .onChange(of: filters.selectedTags) { updateOptions() }
        .onChange(of: height) { _, value in
            if let openHeight, abs(value - openHeight) > 100 { self.openHeight = value }
        }
    }

    private func toggleDock() {
        motion.settle(to: !expanded, reduceMotion: reduceMotion)
    }

    private var pull: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                motion.drag(by: value.translation, travel: travel)
            }
            .onEnded { value in
                let vertical = abs(value.translation.height) > abs(value.translation.width)
                motion.end(predicted: vertical ? value.predictedEndTranslation.height : nil,
                           reduceMotion: reduceMotion)
            }
    }

    private var yearMenu: some View {
        Menu {
            Button("全部年份") { filters.year = .any }
            ForEach(facets?.years ?? []) { option in
                Button { filters.year = option } label: {
                    if filters.year.key == option.key { Label(option.name, systemImage: "checkmark") }
                    else { Text(option.name) }
                }
            }
        } label: {
            Text(filters.year.key.isEmpty ? "全部年份" : filters.year.name)
                .foregroundStyle(accent).frame(minHeight: 36)
        }
    }

    private var sortMenu: some View {
        Menu {
            if filters.directional {
                Picker("顺序", selection: $filters.ascending) {
                    Text(filters.sort == "release" ? "最新在前" : "倒序").tag(false)
                    Text(filters.sort == "release" ? "最早在前" : "正序").tag(true)
                }
            }
            Section("排序方式") {
                ForEach(DiscoverFilters.sortOrder, id: \.self) { key in
                    Button {
                        filters.sort = key
                        filters.seed = key == "seed" ? Int.random(in: 1...1_000_000) : 0
                    } label: {
                        let name = DiscoverFilters.sortNames[key] ?? key
                        if filters.sort == key { Label(name, systemImage: "checkmark") }
                        else { Text(name) }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                let direction = filters.ascending ? "正序" : "倒序"
                Text(DiscoverFilters.sortNames[filters.sort] ?? "")
                if filters.directional {
                    Image(systemName: filters.ascending ? "arrow.up" : "arrow.down")
                        .font(.caption.bold()).accessibilityLabel(direction)
                }
            }.foregroundStyle(accent).frame(minHeight: 36)
        }
    }

    private func quick(_ key: String) -> some View {
        chip(DiscoverFilters.quickNames[key] ?? key, selected: filters.quick == key) {
            filters.quick = filters.quick == key ? "" : key
        }
    }

    private func toggle(_ name: String) { filters.toggleTag(name, lockedTag: lockedTag) }

    private func chip(_ name: String, selected: Bool, count: Int? = nil, isTag: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(name).lineLimit(1)
                if isTag {
                    ZStack {
                        if selected { Image(systemName: "xmark").fontWeight(.semibold) }
                        else if let count { Text("\(count)").monospacedDigit().minimumScaleFactor(0.7).lineLimit(1) }
                    }
                    .frame(width: 29).font(.caption2).foregroundStyle(.secondary)
                }
            }.font(.footnote.weight(.medium))
                .foregroundStyle(selected ? accent : Color.primary.opacity(0.80))
                .padding(.horizontal, 11).padding(.vertical, 4)
                .background(selected ? accent.opacity(0.12) : Color.secondary.opacity(0.14), in: Capsule())
                .overlay { if selected { Capsule().strokeBorder(accent.opacity(0.85)) } }
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ChipRows: Layout {
    private func arrange(width: CGFloat, subviews: Subviews) -> (points: [CGPoint], height: CGFloat) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var points: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width {
                y += rowHeight
                rowHeight = 0
                x = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + 10
            rowHeight = max(rowHeight, size.height)
        }
        return (points, y + rowHeight)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: arrange(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, point) in zip(subviews, arrange(width: bounds.width, subviews: subviews).points) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                       anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
}
