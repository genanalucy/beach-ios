import SwiftUI

/// One mode (light or dark) of a Beach theme. RGB values match Android `ui/Theme.kt` value for value.
struct BeachTone {
    let primary, onPrimary, primaryContainer, onPrimaryContainer: UInt32
    let secondary, secondaryContainer, onSecondaryContainer, tertiary: UInt32
    let surface, surfaceVariant, onSurface, onSurfaceVariant: UInt32
    let outline, outlineVariant, background, glowTop, glowMid: UInt32

    /// Atmospheric backdrop: a tinted glow at the top settling into `base`.
    func backdrop(base: Color? = nil) -> LinearGradient {
        LinearGradient(stops: [
            .init(color: Color(beachHex: glowTop), location: 0),
            .init(color: Color(beachHex: glowMid), location: 0.26),
            .init(color: base ?? Color(beachHex: background), location: 0.55)
        ], startPoint: .top, endPoint: .bottom)
    }
}

struct BeachPalette {
    let light: BeachTone
    let dark: BeachTone
}

/// Stored under `beach.appearance.background`. The first six raw values predate the catalog and stay stable.
enum BeachBackgroundStyle: String, CaseIterable, Identifiable {
    case bay, seaSalt, coral, twilight, black, system
    case cinema, matcha, rose, nordic

    static let storageKey = "beach.appearance.background"
    /// Picker order, shared with Android.
    static let gallery: [Self] = [.bay, .seaSalt, .coral, .twilight, .cinema, .matcha, .rose, .nordic, .black, .system]

    /// The stored choice, readable outside SwiftUI (used by the dynamic `Color.beachAccent`).
    static var stored: Self {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .bay
    }

    var id: Self { self }

    /// OLED black and cinema are dark-only palettes.
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .black, .cinema: .dark
        default: nil
        }
    }

    func tone(_ scheme: ColorScheme) -> BeachTone {
        preferredColorScheme == .dark || scheme == .dark ? palette.dark : palette.light
    }

    func accent(_ scheme: ColorScheme, increasedContrast: Bool = false) -> Color {
        let tone = tone(scheme)
        return Color(beachHex: increasedContrast ? tone.onPrimaryContainer : tone.primary)
    }

    func cardSurface(_ scheme: ColorScheme) -> Color {
        self == .system ? Color(uiColor: .secondarySystemGroupedBackground) : Color(beachHex: tone(scheme).surface)
    }

    /// Accent that resolves against the current trait collection.
    var uiAccent: UIColor {
        let palette = palette
        let forced = preferredColorScheme == .dark
        return UIColor { traits in
            let tone = forced || traits.userInterfaceStyle == .dark ? palette.dark : palette.light
            return UIColor(beachHex: traits.accessibilityContrast == .high ? tone.onPrimaryContainer : tone.primary)
        }
    }

    var swatch: Color { Color(uiColor: uiAccent) }

    func base(_ scheme: ColorScheme, grouped: Bool = false) -> Color {
        switch self {
        case .black: .black
        case .system: Color(uiColor: grouped ? .systemGroupedBackground : .systemBackground)
        default: Color(beachHex: tone(scheme).background)
        }
    }

    func gradient(_ scheme: ColorScheme, base: Color) -> LinearGradient? {
        switch self {
        case .black, .system: nil
        default: tone(scheme).backdrop(base: base)
        }
    }
}

extension Color {
    init(beachHex hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }

    /// Accent of the stored theme. Resolved lazily so legacy call sites follow theme and appearance changes.
    static var beachAccent: Color {
        Color(uiColor: UIColor { traits in BeachBackgroundStyle.stored.uiAccent.resolvedColor(with: traits) })
    }
}

extension UIColor {
    convenience init(beachHex hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

private struct BeachPageBackground: ViewModifier {
    @AppStorage(BeachBackgroundStyle.storageKey) private var style: BeachBackgroundStyle = .bay
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let grouped: Bool
    let plain: Bool

    func body(content: Content) -> some View {
        let base = style.base(scheme, grouped: grouped)
        content
            .scrollContentBackground(style == .system ? .automatic : .hidden)
            .background {
                if !plain, contrast == .standard, !reduceTransparency,
                   let gradient = style.gradient(scheme, base: base) {
                    gradient.ignoresSafeArea()
                } else {
                    base.ignoresSafeArea()
                }
            }
            .tint(style.accent(scheme, increasedContrast: contrast == .increased))
            .preferredColorScheme(style.preferredColorScheme)
    }
}

extension View {
    func beachBackground(grouped: Bool = false, plain: Bool = false) -> some View {
        modifier(BeachPageBackground(grouped: grouped, plain: plain))
    }
}

/// Visual theme picker for a `List`/`Form` row: a horizontal strip of miniature Beach home screens.
struct BeachBackgroundPicker: View {
    @AppStorage(BeachBackgroundStyle.storageKey) private var style: BeachBackgroundStyle = .bay
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Label("主题", systemImage: "paintpalette")
                Spacer(minLength: 8)
                Text(style.title).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 20)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(BeachBackgroundStyle.gallery) { choice in
                            Button {
                                withAnimation(.snappy) { style = choice }
                            } label: {
                                BeachThemeCard(style: choice, selected: choice == style, scheme: scheme)
                            }
                            .buttonStyle(.plain)
                            .id(choice)
                            .accessibilityLabel("\(choice.title)，\(choice.subtitle)")
                            .accessibilityAddTraits(choice == style ? .isSelected : [])
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.vertical, 2)
                }
                .contentMargins(.horizontal, 20, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .onAppear { proxy.scrollTo(style, anchor: .center) }
            }
        }
        .padding(.vertical, 12)
        .listRowInsets(EdgeInsets())
        .sensoryFeedback(.selection, trigger: style)
    }
}

private struct BeachThemeCard: View {
    let style: BeachBackgroundStyle
    let selected: Bool
    let scheme: ColorScheme

    var body: some View {
        let tone = style.tone(scheme)
        let accent = Color(beachHex: tone.primary)
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            BeachMiniHome(tone: tone)
                .frame(width: 112, height: 160)
                .background(tone.backdrop())
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(selected ? accent : Color.primary.opacity(0.12), lineWidth: selected ? 2 : 1)
                }
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color(beachHex: tone.onPrimary), accent)
                            .padding(6)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if style.preferredColorScheme == .dark {
                        Text("深色")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color(beachHex: tone.onSurfaceVariant))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color(beachHex: tone.surfaceVariant).opacity(0.9),
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(7)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(style.title)
                    .font(.subheadline.weight(selected ? .bold : .medium))
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                Text(style.english).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 4) {
                    ForEach(Array([tone.primary, tone.primaryContainer, tone.surface, tone.background].enumerated()),
                            id: \.offset) { _, hex in
                        Circle().fill(Color(beachHex: hex)).frame(width: 11, height: 11)
                            .overlay { Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5) }
                    }
                }
                .padding(.top, 3)
            }
            .padding(.horizontal, 3)
        }
        .frame(width: 112)
        .contentShape(Rectangle())
    }
}

/// A miniature home screen: title, search field, posters, resume progress and the tab bar highlight.
private struct BeachMiniHome: View {
    let tone: BeachTone
    private static let posters: [[Color]] = [
        [Color(beachHex: 0x1F3B57), Color(beachHex: 0xD98A5B)],
        [Color(beachHex: 0x2C2A4A), Color(beachHex: 0x8E5A8C)],
        [Color(beachHex: 0x0F3D3E), Color(beachHex: 0x7FB7A4)]
    ]

    var body: some View {
        let muted = Color(beachHex: tone.onSurfaceVariant)
        VStack(alignment: .leading, spacing: 0) {
            Capsule().fill(Color(beachHex: tone.onSurface).opacity(0.88)).frame(width: 44, height: 7)
            Capsule().fill(muted.opacity(0.5)).frame(width: 28, height: 4).padding(.top, 4)
            Capsule().fill(Color(beachHex: tone.surfaceVariant)).frame(height: 14).padding(.top, 9)
            HStack(spacing: 5) {
                ForEach(0..<Self.posters.count, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(LinearGradient(colors: Self.posters[index], startPoint: .top, endPoint: .bottom))
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                }
            }
            .padding(.top, 9)
            Capsule().fill(Color(beachHex: tone.outlineVariant)).frame(height: 3)
                .overlay(alignment: .leading) {
                    GeometryReader { geometry in
                        Capsule().fill(Color(beachHex: tone.primary)).frame(width: geometry.size.width * 0.62)
                    }
                }
                .padding(.top, 7)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Capsule().fill(Color(beachHex: tone.primaryContainer)).frame(width: 24, height: 12)
                    .overlay { Circle().fill(Color(beachHex: tone.onPrimaryContainer)).frame(width: 5, height: 5) }
                ForEach(0..<3, id: \.self) { _ in
                    Spacer(minLength: 0)
                    Circle().fill(muted.opacity(0.55)).frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(Capsule().fill(Color(beachHex: tone.surface)))
        }
        .padding(EdgeInsets(top: 12, leading: 10, bottom: 8, trailing: 10))
        .accessibilityHidden(true)
    }
}

// MARK: - Catalog (generated from the shared palette table; keep in sync with Android ui/Theme.kt)

extension BeachBackgroundStyle {
    var title: String {
        switch self {
        case .bay: "海湾翠"
        case .seaSalt: "海盐冰蓝"
        case .coral: "落日珊瑚"
        case .twilight: "暮光鸢尾"
        case .cinema: "午夜影院"
        case .matcha: "京都茶雾"
        case .rose: "樱雾玫瑰"
        case .nordic: "北欧岩灰"
        case .black: "暗夜纯黑"
        case .system: "跟随系统"
        }
    }

    var subtitle: String {
        switch self {
        case .bay: "清透海湾 · 青绿"
        case .seaSalt: "冰川通透 · 冷蓝"
        case .coral: "陶土蜜桃 · 暖调"
        case .twilight: "烟紫靛蓝 · 优雅"
        case .cinema: "碳黑丝绒 · 放映鎏金"
        case .matcha: "抹茶宣纸 · 柔和护眼"
        case .rose: "烟粉梅酒 · 温柔精致"
        case .nordic: "冷岩钢蓝 · 让海报说话"
        case .black: "OLED 纯黑 · 冷银高光"
        case .system: "原生中性 · 随系统明暗"
        }
    }

    var english: String {
        switch self {
        case .bay: "Coastal Bay"
        case .seaSalt: "Sea Salt"
        case .coral: "Sunset Coral"
        case .twilight: "Twilight Iris"
        case .cinema: "Midnight Cinema"
        case .matcha: "Matcha Mist"
        case .rose: "Rose Quartz"
        case .nordic: "Nordic Slate"
        case .black: "OLED Black"
        case .system: "System"
        }
    }

    var palette: BeachPalette {
        switch self {
        case .bay: BeachPalettes.bay
        case .seaSalt: BeachPalettes.seaSalt
        case .coral: BeachPalettes.coral
        case .twilight: BeachPalettes.twilight
        case .cinema: BeachPalettes.cinema
        case .matcha: BeachPalettes.matcha
        case .rose: BeachPalettes.rose
        case .nordic: BeachPalettes.nordic
        case .black: BeachPalettes.black
        case .system: BeachPalettes.system
        }
    }
}

enum BeachPalettes {
    static let bay = BeachPalette(
        light: BeachTone(
            primary: 0x006A5E, onPrimary: 0xFFFFFF, primaryContainer: 0xC4EEE4, onPrimaryContainer: 0x003D35,
            secondary: 0x4A635D, secondaryContainer: 0xD3E7E1, onSecondaryContainer: 0x1F3D37, tertiary: 0x3F6377,
            surface: 0xFBFDFC, surfaceVariant: 0xE3ECE9, onSurface: 0x121D1B, onSurfaceVariant: 0x3F4B48,
            outline: 0x6F7B78, outlineVariant: 0xC3CCC9, background: 0xF3F8F6, glowTop: 0xC9ECE3,
            glowMid: 0xDFF1F0
        ),
        dark: BeachTone(
            primary: 0x6FD8C4, onPrimary: 0x003730, primaryContainer: 0x0F4F46, onPrimaryContainer: 0xA8F2E2,
            secondary: 0xB1CCC5, secondaryContainer: 0x2A403B, onSecondaryContainer: 0xCCE8E1, tertiary: 0xA6CCE2,
            surface: 0x131B1A, surfaceVariant: 0x26302E, onSurface: 0xE1EBE8, onSurfaceVariant: 0xB9C7C3,
            outline: 0x84928E, outlineVariant: 0x3B4744, background: 0x0B1211, glowTop: 0x0F3530,
            glowMid: 0x0D2226
        )
    )
    static let seaSalt = BeachPalette(
        light: BeachTone(
            primary: 0x00628B, onPrimary: 0xFFFFFF, primaryContainer: 0xCBE6F7, onPrimaryContainer: 0x003A55,
            secondary: 0x4E6070, secondaryContainer: 0xD9E6F2, onSecondaryContainer: 0x22323F, tertiary: 0x2F6A75,
            surface: 0xFBFDFF, surfaceVariant: 0xE1E9F0, onSurface: 0x111C24, onSurfaceVariant: 0x404B55,
            outline: 0x707B85, outlineVariant: 0xC2CCD5, background: 0xF2F7FB, glowTop: 0xCDE6F5,
            glowMid: 0xE2F0F8
        ),
        dark: BeachTone(
            primary: 0x7FCBF2, onPrimary: 0x00344C, primaryContainer: 0x0B4B6B, onPrimaryContainer: 0xC6E7FF,
            secondary: 0xB6C9DA, secondaryContainer: 0x2B3D4C, onSecondaryContainer: 0xD2E4F5, tertiary: 0x8DD2DD,
            surface: 0x121A21, surfaceVariant: 0x26313B, onSurface: 0xE0E8EF, onSurfaceVariant: 0xB8C5D0,
            outline: 0x85919C, outlineVariant: 0x3A4651, background: 0x0A1118, glowTop: 0x0E3247,
            glowMid: 0x0C1F2E
        )
    )
    static let coral = BeachPalette(
        light: BeachTone(
            primary: 0xA0412D, onPrimary: 0xFFFFFF, primaryContainer: 0xFFDAD0, onPrimaryContainer: 0x5C1A0E,
            secondary: 0x77574F, secondaryContainer: 0xF8E0D8, onSecondaryContainer: 0x3E2721, tertiary: 0x8A5A1F,
            surface: 0xFFFCFA, surfaceVariant: 0xF3E5E0, onSurface: 0x231A17, onSurfaceVariant: 0x53433F,
            outline: 0x85736E, outlineVariant: 0xD8C2BC, background: 0xFFF6F2, glowTop: 0xFFD8CA,
            glowMid: 0xFFE8DA
        ),
        dark: BeachTone(
            primary: 0xFFB4A1, onPrimary: 0x5F1608, primaryContainer: 0x7F2D1D, onPrimaryContainer: 0xFFDAD0,
            secondary: 0xE7BDB2, secondaryContainer: 0x4E3830, onSecondaryContainer: 0xFFDAD0, tertiary: 0xF0BE7C,
            surface: 0x1E1715, surfaceVariant: 0x3A2E2A, onSurface: 0xF1DFDA, onSurfaceVariant: 0xD8C2BC,
            outline: 0xA08C87, outlineVariant: 0x53433F, background: 0x140E0C, glowTop: 0x3D1A14,
            glowMid: 0x24130F
        )
    )
    static let twilight = BeachPalette(
        light: BeachTone(
            primary: 0x5A4EA6, onPrimary: 0xFFFFFF, primaryContainer: 0xE4DFFF, onPrimaryContainer: 0x2F2475,
            secondary: 0x5E5C71, secondaryContainer: 0xE3E0F5, onSecondaryContainer: 0x2E2C40, tertiary: 0x7A5068,
            surface: 0xFDFBFF, surfaceVariant: 0xE6E1EF, onSurface: 0x1C1A22, onSurfaceVariant: 0x47454F,
            outline: 0x787580, outlineVariant: 0xC9C4D2, background: 0xF6F3FB, glowTop: 0xDCD5F7,
            glowMid: 0xECE4F5
        ),
        dark: BeachTone(
            primary: 0xC6BFFF, onPrimary: 0x2B2070, primaryContainer: 0x433791, onPrimaryContainer: 0xE4DFFF,
            secondary: 0xC7C3DC, secondaryContainer: 0x3A384D, onSecondaryContainer: 0xE3E0F5, tertiary: 0xE9B8D3,
            surface: 0x18161F, surfaceVariant: 0x2E2B38, onSurface: 0xE6E1EC, onSurfaceVariant: 0xC9C4D2,
            outline: 0x938F9C, outlineVariant: 0x47454F, background: 0x0F0D16, glowTop: 0x2A2350,
            glowMid: 0x1A1630
        )
    )
    static let cinema = BeachPalette(
        light: BeachTone(
            primary: 0xE6B865, onPrimary: 0x3A2700, primaryContainer: 0x5A4113, onPrimaryContainer: 0xFFDEA6,
            secondary: 0xCFC5B4, secondaryContainer: 0x34302A, onSecondaryContainer: 0xEEDFC4, tertiary: 0x9FB8D8,
            surface: 0x14171E, surfaceVariant: 0x232833, onSurface: 0xECE6DA, onSurfaceVariant: 0xB9B4AA,
            outline: 0x847F76, outlineVariant: 0x353A45, background: 0x0A0C11, glowTop: 0x2B2316,
            glowMid: 0x161A26
        ),
        dark: BeachTone(
            primary: 0xE6B865, onPrimary: 0x3A2700, primaryContainer: 0x5A4113, onPrimaryContainer: 0xFFDEA6,
            secondary: 0xCFC5B4, secondaryContainer: 0x34302A, onSecondaryContainer: 0xEEDFC4, tertiary: 0x9FB8D8,
            surface: 0x14171E, surfaceVariant: 0x232833, onSurface: 0xECE6DA, onSurfaceVariant: 0xB9B4AA,
            outline: 0x847F76, outlineVariant: 0x353A45, background: 0x0A0C11, glowTop: 0x2B2316,
            glowMid: 0x161A26
        )
    )
    static let matcha = BeachPalette(
        light: BeachTone(
            primary: 0x4E6638, onPrimary: 0xFFFFFF, primaryContainer: 0xDCE6C8, onPrimaryContainer: 0x2A3A19,
            secondary: 0x6A6352, secondaryContainer: 0xECE5D3, onSecondaryContainer: 0x3A3426, tertiary: 0x7A5E45,
            surface: 0xFFFDF7, surfaceVariant: 0xECE8DC, onSurface: 0x1F1D17, onSurfaceVariant: 0x4A473D,
            outline: 0x7B776B, outlineVariant: 0xCFCABB, background: 0xF8F5EC, glowTop: 0xE0E7CD,
            glowMid: 0xEEEEDF
        ),
        dark: BeachTone(
            primary: 0xB8CC98, onPrimary: 0x26350F, primaryContainer: 0x3C4F28, onPrimaryContainer: 0xD8E8BE,
            secondary: 0xCEC6B0, secondaryContainer: 0x3A3628, onSecondaryContainer: 0xECE3CA, tertiary: 0xE1C2A3,
            surface: 0x1A1B16, surfaceVariant: 0x2E2F27, onSurface: 0xE6E3D8, onSurfaceVariant: 0xC9C6B6,
            outline: 0x93907F, outlineVariant: 0x48473C, background: 0x11120E, glowTop: 0x25301C,
            glowMid: 0x191C15
        )
    )
    static let rose = BeachPalette(
        light: BeachTone(
            primary: 0x8C3C58, onPrimary: 0xFFFFFF, primaryContainer: 0xF7D9E2, onPrimaryContainer: 0x4F1730,
            secondary: 0x74585F, secondaryContainer: 0xF2E0E4, onSecondaryContainer: 0x3D2A2F, tertiary: 0x7D5C4A,
            surface: 0xFFFBFC, surfaceVariant: 0xF0E3E6, onSurface: 0x22191C, onSurfaceVariant: 0x514347,
            outline: 0x847377, outlineVariant: 0xD6C2C7, background: 0xFBF4F5, glowTop: 0xF3D5DE,
            glowMid: 0xF7E5E9
        ),
        dark: BeachTone(
            primary: 0xF0B3C6, onPrimary: 0x551D33, primaryContainer: 0x6F2C46, onPrimaryContainer: 0xFFD9E3,
            secondary: 0xE0BEC6, secondaryContainer: 0x47343A, onSecondaryContainer: 0xFADCE3, tertiary: 0xE8C1A6,
            surface: 0x1D1618, surfaceVariant: 0x35292D, onSurface: 0xEFDFE2, onSurfaceVariant: 0xD6C2C7,
            outline: 0x9F8C91, outlineVariant: 0x514347, background: 0x130D0F, glowTop: 0x3A1A27,
            glowMid: 0x22141A
        )
    )
    static let nordic = BeachPalette(
        light: BeachTone(
            primary: 0x3B5A78, onPrimary: 0xFFFFFF, primaryContainer: 0xD6E2EE, onPrimaryContainer: 0x1A3349,
            secondary: 0x59616A, secondaryContainer: 0xE0E4E9, onSecondaryContainer: 0x2B3139, tertiary: 0x56656E,
            surface: 0xFCFCFD, surfaceVariant: 0xE3E6EA, onSurface: 0x191C1F, onSurfaceVariant: 0x43474C,
            outline: 0x73777D, outlineVariant: 0xC4C8CD, background: 0xF2F4F6, glowTop: 0xDAE1E8,
            glowMid: 0xE9ECEF
        ),
        dark: BeachTone(
            primary: 0xA9C3DC, onPrimary: 0x13324B, primaryContainer: 0x2C4762, onPrimaryContainer: 0xD2E3F4,
            secondary: 0xC0C7CF, secondaryContainer: 0x353B42, onSecondaryContainer: 0xDCE2EA, tertiary: 0xB8C9D3,
            surface: 0x181B1F, surfaceVariant: 0x2B2F34, onSurface: 0xE2E4E7, onSurfaceVariant: 0xC2C6CC,
            outline: 0x8C9197, outlineVariant: 0x42464C, background: 0x101215, glowTop: 0x1E2A36,
            glowMid: 0x161B21
        )
    )
    static let black = BeachPalette(
        light: BeachTone(
            primary: 0xE4E8EE, onPrimary: 0x101216, primaryContainer: 0x2A2D33, onPrimaryContainer: 0xE8EBF0,
            secondary: 0xB9BDC5, secondaryContainer: 0x1F2126, onSecondaryContainer: 0xDADDE3, tertiary: 0xC9D6E3,
            surface: 0x0E0F11, surfaceVariant: 0x1C1D21, onSurface: 0xECEDEF, onSurfaceVariant: 0xA9ACB3,
            outline: 0x7A7D84, outlineVariant: 0x2C2E33, background: 0x000000, glowTop: 0x000000,
            glowMid: 0x000000
        ),
        dark: BeachTone(
            primary: 0xE4E8EE, onPrimary: 0x101216, primaryContainer: 0x2A2D33, onPrimaryContainer: 0xE8EBF0,
            secondary: 0xB9BDC5, secondaryContainer: 0x1F2126, onSecondaryContainer: 0xDADDE3, tertiary: 0xC9D6E3,
            surface: 0x0E0F11, surfaceVariant: 0x1C1D21, onSurface: 0xECEDEF, onSurfaceVariant: 0xA9ACB3,
            outline: 0x7A7D84, outlineVariant: 0x2C2E33, background: 0x000000, glowTop: 0x000000,
            glowMid: 0x000000
        )
    )
    static let system = BeachPalette(
        light: BeachTone(
            primary: 0x2B5CB0, onPrimary: 0xFFFFFF, primaryContainer: 0xDAE2F9, onPrimaryContainer: 0x0F2F66,
            secondary: 0x575E71, secondaryContainer: 0xDEE2F0, onSecondaryContainer: 0x2A3142, tertiary: 0x6B5778,
            surface: 0xFFFFFF, surfaceVariant: 0xE7E8EC, onSurface: 0x1A1C1F, onSurfaceVariant: 0x45474C,
            outline: 0x75777D, outlineVariant: 0xC6C7CC, background: 0xF7F7F9, glowTop: 0xF7F7F9,
            glowMid: 0xF7F7F9
        ),
        dark: BeachTone(
            primary: 0xA9C4FF, onPrimary: 0x0B2F68, primaryContainer: 0x23477F, onPrimaryContainer: 0xDAE2FF,
            secondary: 0xC1C6D7, secondaryContainer: 0x3A4050, onSecondaryContainer: 0xDEE2F0, tertiary: 0xD7BEE4,
            surface: 0x1B1C1F, surfaceVariant: 0x2C2D31, onSurface: 0xE4E4E7, onSurfaceVariant: 0xC4C6CC,
            outline: 0x8E9097, outlineVariant: 0x44464B, background: 0x111214, glowTop: 0x111214,
            glowMid: 0x111214
        )
    )
}
