import SwiftUI

private enum SubtitleFont: String, CaseIterable {
    case system = "系统", rounded = "圆体", serif = "衬线", mono = "等宽"

    var design: Font.Design {
        switch self {
        case .system: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .mono: return .monospaced
        }
    }
}

private enum ChineseConversion: String, CaseIterable {
    case none = "禁用", simplified = "转为简体", traditional = "转为繁体"

    func apply(_ text: String) -> String {
        guard self != .none else { return text }
        let transform = StringTransform(self == .simplified ? "Hant-Hans" : "Hans-Hant")
        return text.applyingTransform(transform, reverse: false) ?? text
    }
}

private struct SubtitleStyle: DynamicProperty {
    @AppStorage("beach.subtitle.scale") var scale = 100
    @AppStorage("beach.subtitle.offset") var offset = 0
    @AppStorage("beach.subtitle.opacity") var opacity = 100
    @AppStorage("beach.subtitle.conversion") var conversion = ChineseConversion.none
    @AppStorage("beach.subtitle.custom") var custom = false
    @AppStorage("beach.subtitle.font") var font = SubtitleFont.system
    @AppStorage("beach.subtitle.bold") var bold = false
    @AppStorage("beach.subtitle.italic") var italic = false
}

struct PlayerSubtitleText: View {
    let text: String
    let controls: Bool
    let panelOpen: Bool
    let floating: Bool
    private var style = SubtitleStyle()

    init(text: String, controls: Bool, panelOpen: Bool, floating: Bool = false) {
        self.text = text
        self.controls = controls
        self.panelOpen = panelOpen
        self.floating = floating
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width > proxy.size.height
            let size = CGFloat(floating ? 13 : (wide ? 21 : 18)) * CGFloat(style.scale) / 100
            let bottom = (wide ? 26 : proxy.size.height * (panelOpen ? 0.12 : 0.24)) + CGFloat(style.offset)
            let inset: CGFloat = floating ? (controls ? 44 : 6)
                : min(proxy.size.height * 0.6, max(controls ? (wide ? 140 : 192) : 4, bottom))
            Text(verbatim: style.conversion.apply(text))
                .font(.system(size: size, weight: style.custom && style.bold ? .bold : .medium,
                              design: style.custom ? style.font.design : .default))
                .italic(style.custom && style.italic)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(floating ? 2 : nil)
                .minimumScaleFactor(floating ? 0.75 : 1)
                .shadow(color: .black, radius: 1.5, y: 1)
                .shadow(color: .black.opacity(0.9), radius: 2)
                .opacity(Double(style.opacity) / 100)
                .padding(.horizontal, 16)
                .padding(.bottom, inset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.trailing, wide && panelOpen ? PlayerSubtitlePanel.detailWidth + 12 : 0)
        }
        .allowsHitTesting(false)
    }
}

struct PlayerSubtitleSettings: View {
    @Bindable var session: SubtitleSession
    private var style = SubtitleStyle()

    init(session: SubtitleSession) {
        self.session = session
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("播放调整")
            group {
                adjustment("延迟显示", value: $session.delayTenths, range: -600...600,
                           label: String(format: "%.1f s", Double(session.delayTenths) / 10))
            }
            heading("文本字幕")
            group {
                adjustment("垂直偏移", value: style.$offset, range: -24...120, step: 4,
                           label: String(style.offset))
                Divider()
                adjustment("大小缩放", value: style.$scale, range: 50...200, step: 5,
                           reset: 100, label: "\(style.scale)%")
                Divider()
                adjustment("不透明度", value: style.$opacity, range: 10...100, step: 5,
                           reset: 100, label: "\(style.opacity)%")
                Divider()
                Picker("简繁中文转换", selection: style.$conversion) {
                    ForEach(ChineseConversion.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.frame(minHeight: 48)
            }
            heading("自定义样式")
            group {
                Toggle("使用自定义样式", isOn: style.$custom).frame(minHeight: 48)
                if style.custom {
                    Divider()
                    Picker("字体", selection: style.$font) {
                        ForEach(SubtitleFont.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.frame(minHeight: 48)
                    Divider()
                    Toggle("加粗", isOn: style.$bold).frame(minHeight: 48)
                    Divider()
                    Toggle("斜体", isOn: style.$italic).frame(minHeight: 48)
                }
            }
        }
        .font(.subheadline)
        .pickerStyle(.menu)
        .toggleStyle(SwitchToggleStyle(tint: .green))
        .padding(.horizontal, 14).padding(.bottom, 14)
    }

    private func heading(_ name: String) -> some View {
        Text(name).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 10).padding(.top, 6)
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .padding(.horizontal, 10).padding(.vertical, 2)
            .background(.white.opacity(0.42), in: RoundedRectangle(cornerRadius: 14))
    }

    private func adjustment(_ name: String, value: Binding<Int>, range: ClosedRange<Int>,
                            step: Int = 1, reset: Int = 0, label: String) -> some View {
        HStack(spacing: 4) {
            Text(name)
            Spacer(minLength: 0)
            Text(label).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            Button { value.wrappedValue = reset } label: {
                Image(systemName: "arrow.counterclockwise").font(.footnote.weight(.semibold))
                    .frame(width: 30, height: 30).background(.black.opacity(0.08), in: Circle())
                    .frame(width: 36, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("重置" + name)
            Stepper(name, value: value, in: range, step: step)
                .labelsHidden().fixedSize().accessibilityValue(label)
        }.frame(minHeight: 48)
    }
}
