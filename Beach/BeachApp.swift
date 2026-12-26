import SwiftUI

@main
struct BeachApp: App {
    @AppStorage("beach.appearance.background") private var appearance: BeachBackgroundStyle = .bay
    @UIApplicationDelegateAdaptor(BeachOrientationDelegate.self) private var orientationDelegate

    init() {
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "beach.ui.entry.migratedLandscape") {
            if defaults.string(forKey: "beach.ui.entry") == "auto" {
                defaults.set("landscape", forKey: "beach.ui.entry")
            }
            defaults.set(true, forKey: "beach.ui.entry.migratedLandscape")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .modifier(ScreenshotFeedbackPrompt())
                .preferredColorScheme(appearance == .black ? .dark : nil)
                .tint(Color.beachAccent)
        }
    }
}

extension Color {
    static let sea = Color(red: 0.33, green: 0.88, blue: 0.69)
}

private struct RootView: View {
    @AppStorage("beach.connection.revision") private var connectionRevision = ""
    @State private var session: BeachSession?
    @State private var initialized = false
    @State private var error: String?

    var body: some View {
        Group {
            if let session {
                Library(session: session)
                    .environment(session)
                    .id(session.id)
            } else if initialized {
                NavigationStack { EmbyEntry(showSupport: true) }
            } else if let error {
                ContentUnavailableView {
                    Label("无法读取设置", systemImage: "lock")
                } description: { Text(error) } actions: {
                    Button("重试", action: load)
                    Button("重新设置") { initialized = true }
                }
            } else {
                ProgressView().onAppear(perform: load)
            }
        }
        .onChange(of: connectionRevision) { _, _ in load() }
    }

    private func load() {
        do {
            let active = try Keychain.accounts().current
            let previous = session
            previous?.playing = nil
            if let previous {
                Task {
                    await previous.links.clear()
                    await previous.videos.cancel()
                }
            }
            session = active.map { account in
                let store = EmbyStore(account: account, helper: nil)
                return BeachSession(client: Peach(emby: store), namespace: store.namespace)
            }
            error = nil
            initialized = true
        } catch {
            self.error = readableError(error)
            initialized = false
        }
    }
}
