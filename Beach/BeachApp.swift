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
                .preferredColorScheme(appearance.preferredColorScheme)
                .tint(Color.beachAccent)
        }
    }
}

extension Color {
    static let sea = Color(red: 0.33, green: 0.88, blue: 0.69)
}

@MainActor
private struct RootView: View {
    @AppStorage("beach.connection.revision") private var connectionRevision = ""
    @State private var inbox = InboxCoordinator()
    @State private var inboxPath: [InboxRoute] = []
    @State private var session: BeachSession?
    @State private var switching = false
    @State private var initialized = false
    @State private var error: String?

    var body: some View {
        Group {
            if switching {
                ProgressView()
            } else if let session {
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
        .sheet(isPresented: Binding(
            get: { session == nil && !switching && (initialized || error != nil) && inbox.showingInbox },
            set: { inbox.showingInbox = $0 }
        ), onDismiss: {
            inboxPath.removeAll()
            if session == nil {
                inbox.pendingImportText = nil
                inbox.pendingPlayTaskID = nil
            }
        }) {
            NavigationStack(path: $inboxPath) { InboxView(path: $inboxPath, isSheet: true) }
                .id(inbox.importID)
                .environment(session)
        }
        .environment(inbox)
        .onOpenURL { inbox.open($0) }
        .onChange(of: inbox.importID) { _, _ in inboxPath.removeAll() }
        .onChange(of: connectionRevision) { _, _ in load() }
    }

    private func load() {
        guard !switching else { return }
        guard let previous = session else { openCurrentAccount(); return }
        switching = true
        inbox.pendingPlayTaskID = nil
        inbox.closePlayback()
        previous.retire()
        session = nil
        Task {
            await previous.disconnect()
            await previous.waitForPlayerTeardown()
            // Re-read after teardown so rapid switches open only the latest account.
            openCurrentAccount()
            switching = false
        }
    }

    private func openCurrentAccount() {
        do {
            let active = try Keychain.accounts().current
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
