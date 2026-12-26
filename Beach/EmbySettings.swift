import SwiftUI

enum EmbyConnection {
    static func activate(_ account: EmbyAccount) throws {
        var list = try Keychain.accounts()
        list.select(account)
        try commit(list)
    }

    static func commit(_ list: EmbyAccounts) throws {
        try Keychain.save(list)
        UserDefaults.standard.set(UUID().uuidString, forKey: "beach.connection.revision")
    }

    static func signOut(_ account: EmbyAccount) throws {
        var list = try Keychain.accounts()
        list.remove(account)
        try commit(list)
        Task { try? await EmbyClient(account: account).logout() }
    }
}

struct EmbyEntry: View {
    var existing: EmbyAccount? = nil
    var showSupport = false
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var error: String?
    @State private var busy = false
    @FocusState private var focus: Field?
    private enum Field { case host, user, password }

    var body: some View {
        Form {
            Section("Emby 服务器") {
                TextField("IP 地址或完整网址", text: $address)
                    .keyboardType(.URL).textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .host).submitLabel(.next).onSubmit { focus = .user }
                TextField("用户名", text: $username)
                    .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .user).submitLabel(.next).onSubmit { focus = .password }
                SecureField("密码", text: $password)
                    .textContentType(.password).submitLabel(.go).focused($focus, equals: .password)
                    .onSubmit { login() }
            }
            Section {
                Button(action: login) {
                    HStack {
                        Label("登录 Emby", systemImage: "person.crop.circle.badge.checkmark")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }.disabled(address.isEmpty || username.isEmpty)
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            if showSupport { BeachSupportSection() }
        }
        .beachBackground(grouped: true)
        .navigationTitle(existing == nil ? "连接 Emby" : "重新登录")
        .disabled(busy).interactiveDismissDisabled(busy)
        .navigationBarBackButtonHidden(busy)
        .onAppear {
            if let existing, address.isEmpty {
                address = existing.address
                username = existing.username
            }
        }
        .onDisappear { password = "" }
    }

    private func login() {
        guard !busy, !address.isEmpty, !username.isEmpty else { return }
        focus = nil
        busy = true
        error = nil
        Task {
            defer { busy = false; password = "" }
            do {
                let account = try await EmbyClient.login(address: address, username: username, password: password,
                                                         deviceID: existing?.deviceID ?? UUID().uuidString)
                try Task.checkCancellation()
                try EmbyConnection.activate(account)
            } catch { self.error = readableError(error) }
        }
    }
}

struct EmbyLibraries: View {
    @Environment(BeachSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let store: EmbyStore
    @State private var selected: [EmbyLibrary] = []
    @State private var available: [EmbyLibrary] = []
    @State private var loaded = false
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?

    private var unselected: [EmbyLibrary] {
        available.filter { candidate in !selected.contains(where: { $0.id == candidate.id }) }
    }

    var body: some View {
        List {
            Section {
                ForEach(selected) { library in
                    Button {
                        selected.removeAll { $0.id == library.id }
                    } label: {
                        Label {
                            Text(library.name).foregroundStyle(.primary)
                        } icon: { Image(systemName: "checkmark.circle.fill") }
                    }.buttonStyle(.borderless)
                }.onMove { offsets, position in selected.move(fromOffsets: offsets, toOffset: position) }
            } header: { Text("已选 · \(selected.count)") }
            if !unselected.isEmpty {
                Section("其他媒体库") {
                    ForEach(unselected) { library in
                        Button { selected.append(library) } label: {
                            Label(library.name, systemImage: "circle").foregroundStyle(.secondary)
                        }.buttonStyle(.borderless)
                    }
                }
            }
            if loaded && available.isEmpty && !loading {
                ContentUnavailableView("暂无可访问的电影库", systemImage: "rectangle.stack.badge.minus")
            }
            if let error { RetryStrip(message: error, retry: refresh) }
            if loading || saving {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
            Section {
                Button("刷新媒体库列表", systemImage: "arrow.clockwise") { Task { await refresh() } }
            }
        }
        .environment(\.editMode, .constant(.active))
        .beachBackground(grouped: true)
        .navigationTitle("Emby 媒体库").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("应用") { apply() }.disabled(!loaded || selected.isEmpty || saving || loading)
            }
        }
        .disabled(loading || saving)
        .navigationBarBackButtonHidden(saving)
        .task { if !loaded { await refresh() } }
        .refreshable { await refresh() }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        if !loaded { selected = await store.selectedLibraries() }
        do {
            let all = try await EmbyClient(account: store.account).libraries()
            guard !Task.isCancelled else { return }
            available = all
            selected = selected.compactMap { current in all.first { $0.id == current.id } }
            if !loaded, selected.isEmpty,
               let mix = all.first(where: { $0.name.caseInsensitiveCompare("mix") == .orderedSame }) {
                selected = [mix]
            }
            loaded = true
        } catch { if !Task.isCancelled { self.error = readableError(error) } }
    }

    private func apply() {
        guard !saving, !selected.isEmpty else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.select(selected)
                await session.reindex()
                dismiss()
            } catch { self.error = readableError(error) }
        }
    }
}

struct EmbySettings: View {
    @Environment(BeachSession.self) private var session
    let store: EmbyStore
    @State private var profiles: [EmbyAccount] = []
    @State private var removing = false
    @State private var signingOut = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("媒体服务器") {
                ForEach(profiles, id: \.profileID) { account in
                    let current = account.profileID == store.namespace
                    Button {
                        do { try EmbyConnection.activate(account) }
                        catch { self.error = readableError(error) }
                    } label: {
                        HStack {
                            Image(systemName: current ? "checkmark.circle.fill" : "server.rack")
                                .foregroundStyle(current ? Color.beachAccent : Color.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(account.username).foregroundStyle(.primary)
                                Text(account.address).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            if !current { Image(systemName: "arrow.left.arrow.right") }
                        }
                    }.disabled(current)
                }
                NavigationLink { EmbyEntry() } label: {
                    Label("添加服务器或账号", systemImage: "plus.circle")
                }
            }
            Section("当前账号") {
                NavigationLink { EmbyLibraries(store: store) } label: {
                    Label("媒体库", systemImage: "rectangle.stack")
                }
                NavigationLink { PersonalBackupView(store: store) } label: {
                    Label("数据备份与恢复", systemImage: "externaldrive")
                }
                NavigationLink { EmbyEntry(existing: store.account) } label: {
                    Label("重新登录", systemImage: "person.badge.key")
                }
            }
            Section {
                Button("退出当前账号", systemImage: "rectangle.portrait.and.arrow.right") { signingOut = true }
                Button("移除此账号的本机数据", role: .destructive) { removing = true }
            }
            if working { ProgressView() }
            if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
        }
        .beachBackground(grouped: true)
        .disabled(working)
        .navigationTitle("媒体服务器").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            do { profiles = try Keychain.accounts().profiles }
            catch { self.error = readableError(error) }
        }
        .alert("退出 \(store.account.username)？", isPresented: $signingOut) {
            Button("退出登录", role: .destructive) {
                do { try EmbyConnection.signOut(store.account) }
                catch { self.error = readableError(error) }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("本机片单和偏好会保留。") }
        .alert("移除此账号的本机数据？", isPresented: $removing) {
            Button("移除并退出", role: .destructive) {
                working = true
                Task {
                    defer { working = false }
                    do {
                        try PhoneAIStorage.remove(namespace: store.namespace)
                        await session.erase()
                        await store.purge()
                        try EmbyConnection.signOut(store.account)
                    } catch { self.error = readableError(error) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除此账号的缓存、片单、偏好、AI 设置和待同步记录，Emby 上的资料会保留。")
        }
    }
}
