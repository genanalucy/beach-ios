import SwiftUI

struct FeedbackCenter: View {
    @AppStorage(ScreenshotFeedbackPrompt.key) private var screenshotEnabled = true
    private let history = FeedbackHistory.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                NavigationLink { IssueFeedbackView() } label: {
                    row("问题反馈", icon: "square.and.pencil", subtitle: "报告使用问题，提出改进建议")
                }
                Divider()
                NavigationLink { FeedbackHistoryView() } label: {
                    row("我的反馈", icon: "bubble.left.and.bubble.right", count: history.unreadCount)
                }
                Divider()
                Toggle(isOn: $screenshotEnabled) {
                    Label("截屏后显示反馈入口", systemImage: "camera.viewfinder")
                }
                .tint(.green)
                .frame(minHeight: 58)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 18)
            .feedbackPanel()
            .padding(.horizontal, 16)
            .padding(.top, 32)
        }
        .navigationTitle("反馈中心")
        .feedbackPage()
        .task { await history.refresh() }
    }

    private func row(_ title: String, icon: String, subtitle: String? = nil, count: Int = 0) -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
                }
            } icon: { Image(systemName: icon) }
            Spacer()
            if count > 0 {
                Text(count.formatted()).font(.caption.bold()).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3).background(.red, in: Capsule())
            }
            Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 10)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }
}

struct FeedbackGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.footnote.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 16)
            content.frame(maxWidth: .infinity).padding(16).feedbackPanel()
        }
    }
}

extension View {
    func feedbackPanel() -> some View { modifier(FeedbackPanel()) }

    func feedbackPage() -> some View {
        self.navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .background(FeedbackBackground().ignoresSafeArea())
            .preference(key: FeedbackIsVisible.self, value: true)
    }
}

private struct FeedbackPanel: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 25, style: .continuous)
        let fill = opaque ? Color(uiColor: .secondarySystemGroupedBackground)
            : Color.white.opacity(scheme == .dark ? 0.065 : 0.67)
        content.background(fill, in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.35 : 0.1), lineWidth: 1)
                .allowsHitTesting(false) }
    }
}

private struct FeedbackBackground: View {
    @AppStorage("beach.appearance.background") private var style: BeachBackgroundStyle = .bay
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        let base = style.base(scheme, grouped: true)
        if opaque || contrast == .increased || style == .black || style == .system {
            base
        } else if scheme == .dark {
            LinearGradient(colors: [
                Color(red: 0.30, green: 0.21, blue: 0.27),
                Color(red: 0.21, green: 0.22, blue: 0.32),
                Color(red: 0.18, green: 0.17, blue: 0.22)
            ], startPoint: .topLeading, endPoint: .bottomTrailing)
        } else {
            style.gradient(scheme, base: base)
        }
    }
}

private struct FeedbackIsVisible: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct ScreenshotFeedbackPrompt: ViewModifier {
    static let key = "beach.feedback.afterScreenshot"
    @AppStorage(ScreenshotFeedbackPrompt.key) private var enabled = true
    @State private var onFeedbackPage = false
    @State private var prompt: UUID?
    @State private var presenting = false
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(FeedbackIsVisible.self) { visible in
                onFeedbackPage = visible
                if visible { prompt = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                guard enabled, !onFeedbackPage, !presenting, phase == .active else { return }
                prompt = UUID()
            }
            .onChange(of: phase) { _, phase in if phase == .background { prompt = nil } }
            .overlay(alignment: .bottom) {
                if let prompt, enabled {
                    HStack(spacing: 0) {
                        Button {
                            self.prompt = nil
                            presenting = true
                        } label: {
                            Label("反馈问题", systemImage: "camera.viewfinder")
                                .padding(.leading, 16).padding(.trailing, 10).frame(minHeight: 48)
                        }
                        Divider().frame(height: 20)
                        Button { self.prompt = nil } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("关闭反馈入口")
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
                    .padding(.bottom, 80)
                    .task(id: prompt) {
                        do { try await Task.sleep(for: .seconds(6)) } catch { return }
                        if self.prompt == prompt { self.prompt = nil }
                    }
                }
            }
            .sheet(isPresented: $presenting) {
                NavigationStack {
                    IssueFeedbackView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { presenting = false }
                            }
                        }
                }
            }
    }
}
