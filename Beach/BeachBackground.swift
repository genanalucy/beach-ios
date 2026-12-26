import SwiftUI

enum BeachBackgroundStyle: String, CaseIterable, Identifiable {
    case bay, seaSalt, coral, twilight, black, system

    var id: Self { self }

    var title: String {
        switch self {
        case .bay: "海湾色"
        case .seaSalt: "海盐蓝"
        case .coral: "珊瑚橙"
        case .twilight: "暮光紫"
        case .black: "纯黑"
        case .system: "系统色"
        }
    }

    var swatch: Color {
        switch self {
        case .bay: .mint
        case .seaSalt: .cyan
        case .coral: .orange
        case .twilight: .purple
        case .black: .black
        case .system: .primary
        }
    }

    func base(_ scheme: ColorScheme, grouped: Bool = false) -> Color {
        switch self {
        case .bay:
            scheme == .dark
                ? Color(red: 0.043, green: 0.061, blue: 0.063)
                : Color(red: 0.960, green: 0.973, blue: 0.969)
        case .seaSalt:
            scheme == .dark
                ? Color(red: 0.035, green: 0.069, blue: 0.114)
                : Color(red: 0.940, green: 0.970, blue: 0.994)
        case .coral:
            scheme == .dark
                ? Color(red: 0.102, green: 0.059, blue: 0.055)
                : Color(red: 0.998, green: 0.961, blue: 0.932)
        case .twilight:
            scheme == .dark
                ? Color(red: 0.071, green: 0.055, blue: 0.110)
                : Color(red: 0.964, green: 0.949, blue: 0.992)
        case .black: .black
        case .system: Color(uiColor: grouped ? .systemGroupedBackground : .systemBackground)
        }
    }

    func gradient(_ scheme: ColorScheme, base: Color) -> LinearGradient? {
        let dark = scheme == .dark
        switch self {
        case .bay:
            let top = dark
                ? Color(red: 0.062, green: 0.176, blue: 0.164)
                : Color(red: 0.834, green: 0.938, blue: 0.907)
            return LinearGradient(stops: [
                .init(color: top, location: 0),
                .init(color: base, location: 0.47)
            ], startPoint: .top, endPoint: .bottom)
        case .seaSalt:
            return LinearGradient(colors: [
                dark ? Color(red: 0.044, green: 0.218, blue: 0.267) : Color(red: 0.796, green: 0.951, blue: 0.965),
                dark ? Color(red: 0.063, green: 0.127, blue: 0.223) : Color(red: 0.852, green: 0.904, blue: 0.992),
                base
            ], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .coral:
            return LinearGradient(colors: [
                dark ? Color(red: 0.303, green: 0.118, blue: 0.149) : Color(red: 1, green: 0.842, blue: 0.819),
                dark ? Color(red: 0.211, green: 0.119, blue: 0.071) : Color(red: 1, green: 0.919, blue: 0.802),
                base
            ], startPoint: .top, endPoint: .bottom)
        case .twilight:
            return LinearGradient(colors: [
                dark ? Color(red: 0.209, green: 0.136, blue: 0.312) : Color(red: 0.876, green: 0.846, blue: 0.997),
                base,
                dark ? Color(red: 0.168, green: 0.073, blue: 0.154) : Color(red: 0.994, green: 0.896, blue: 0.942)
            ], startPoint: .topTrailing, endPoint: .bottomLeading)
        case .black, .system: return nil
        }
    }
}

extension Color {
    static let beachAccent = Color(uiColor: UIColor { traits in
        if traits.userInterfaceStyle == .dark {
            return UIColor(red: 0.33, green: 0.88, blue: 0.69, alpha: 1)
        }
        if traits.accessibilityContrast == .high {
            return UIColor(red: 0, green: 0.27, blue: 0.21, alpha: 1)
        }
        return UIColor(red: 0, green: 0.39, blue: 0.31, alpha: 1)
    })
}

private struct BeachPageBackground: ViewModifier {
    @AppStorage("beach.appearance.background") private var style: BeachBackgroundStyle = .bay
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
            .tint(Color.beachAccent)
    }
}

extension View {
    func beachBackground(grouped: Bool = false, plain: Bool = false) -> some View {
        modifier(BeachPageBackground(grouped: grouped, plain: plain))
    }
}

struct BeachBackgroundPicker: View {
    @AppStorage("beach.appearance.background") private var style: BeachBackgroundStyle = .bay

    var body: some View {
        Picker(selection: $style) {
            ForEach(BeachBackgroundStyle.allCases) { choice in
                Label {
                    Text(choice.title)
                } icon: {
                    Image(systemName: choice == .system ? "circle.lefthalf.filled" : "circle.inset.filled")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(choice.swatch, Color.secondary)
                }
                .tag(choice)
            }
        } label: {
            Label("背景", systemImage: "circle.lefthalf.filled")
        }
        .pickerStyle(.menu)
    }
}
