import SwiftUI

private extension FeedbackPhase {
    var title: String {
        switch self {
        case .processing: "处理中"
        case .queued: "排队中"
        case .needsInfo: "待补充"
        case .completed: "已完成"
        }
    }

    var symbol: String {
        switch self {
        case .processing: "gearshape"
        case .queued: "clock"
        case .needsInfo: "text.bubble"
        case .completed: "checkmark.circle"
        }
    }

    var tint: Color {
        switch self {
        case .processing: .blue
        case .queued: .secondary
        case .needsInfo: .orange
        case .completed: .green
        }
    }
}

private extension FeedbackRecord {
    var activity: Date { updated ?? created }
    var statusText: String { number == nil ? "待确认" : phase.title }
}

struct FeedbackHistoryView: View {
    private let history = FeedbackHistory.shared
    @State private var selected: FeedbackPhase?
    @State private var detailID: UUID?
    @State private var newestFirst = true

    private var phase: FeedbackPhase {
        selected ?? history.records.first(where: \.unread)?.phase ?? history.records.first?.phase ?? .processing
    }

    private var rows: [FeedbackRecord] {
        let active = phase
        return history.records.filter { $0.phase == active }.sorted {
            newestFirst ? $0.activity > $1.activity : $0.activity < $1.activity
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if let error = history.error {
                    Button { Task { await history.refresh() } } label: {
                        Label(error + " 点此重试", systemImage: "arrow.clockwise")
                            .font(.footnote).frame(maxWidth: .infinity)
                    }.disabled(history.refreshing)
                }
                ForEach(rows) { record in
                    Button {
                        selected = record.phase
                        detailID = record.id
                    } label: {
                        row(record)
                    }.buttonStyle(.plain)
                }
            }.padding()
        }
        .overlay {
            if rows.isEmpty {
                Text("该分组暂无反馈").foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
        .safeAreaInset(edge: .bottom) { controls }
        .navigationTitle("我的反馈 · 本机反馈")
        .navigationDestination(item: $detailID) { id in FeedbackDetail(id: id) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("全部已读") {
                    selected = phase
                    history.markRead()
                }
                    .disabled(history.unreadCount == 0)
            }
        }
        .feedbackPage()
        .task { await history.refresh() }
        .refreshable { await history.refresh() }
    }

    private func row(_ record: FeedbackRecord) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    if record.unread {
                        Circle().fill(.blue).frame(width: 8, height: 8).accessibilityLabel("未读")
                    }
                    Text(record.title).lineLimit(2)
                    Spacer(minLength: 4)
                    Text(record.activity, format: .relative(presentation: .named))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: true, vertical: false)
                }
                if let number = record.number {
                    Text("#\(number) · \(record.comments) 条回复")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text("尚未匹配到公开 Issue").font(.subheadline).foregroundStyle(.secondary)
                }
                Text(record.statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(record.phase.tint)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(record.phase.tint.opacity(0.16), in: Capsule())
            }
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(18)
        .feedbackPanel()
    }

    private var controls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                ForEach(FeedbackPhase.allCases, id: \.self) { item in
                    let isSelected = item == phase
                    Button { selected = item } label: {
                        VStack(spacing: 4) {
                            Image(systemName: item.symbol).font(.title2)
                                .overlay(alignment: .topTrailing) {
                                    if history.records.contains(where: { $0.phase == item && $0.unread }) {
                                        Circle().fill(.blue).frame(width: 8, height: 8).offset(x: 5, y: -2)
                                    }
                                }
                            Text(item.title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
                        }
                        .frame(maxWidth: .infinity, minHeight: 48).padding(.vertical, 3)
                        .background(.primary.opacity(isSelected ? 0.14 : 0), in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(.thickMaterial, in: Capsule())
            Button { newestFirst.toggle() } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .scaleEffect(x: newestFirst ? 1 : -1, y: 1)
                    .font(.title2).frame(width: 56, height: 56)
                    .background(.thickMaterial, in: Circle())
            }
            .accessibilityLabel("按更新时间排序")
            .accessibilityValue(newestFirst ? "从新到旧" : "从旧到新")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

struct FeedbackDetail: View {
    let id: UUID
    private let history = FeedbackHistory.shared
    @Environment(\.dismiss) private var dismiss
    @State private var issueNumber = ""
    @State private var error: String?
    @State private var verifying = false
    @State private var removing = false
    @State private var replies: [FeedbackComment] = []
    @State private var firstPage = 1
    @State private var reply = ""
    @State private var requestID = UUID()
    @State private var canReply = false
    @State private var confirming = false
    @State private var sending = false
    @State private var sent = false

    var body: some View {
        ScrollView {
            if let record = history.records.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 18) {
                    Text(record.title).font(.headline)
                    LabeledContent("状态", value: record.statusText)
                    LabeledContent("创建时间") { Text(record.created, format: .dateTime) }
                    if let number = record.number, let url = record.url {
                        if let updated = record.updated {
                            LabeledContent("最近更新") { Text(updated, format: .dateTime) }
                        }
                        Link(destination: url) {
                            Label("在 GitHub 查看 #\(number)", systemImage: "arrow.up.right.square")
                        }
                        thread(record, number: number)
                    } else {
                        Text("尚未匹配到 GitHub 提交记录。可用 Issue 编号核对本机反馈标记。")
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            TextField("Issue 编号", text: $issueNumber).keyboardType(.numberPad)
                            Button("核对") { Task { await check(Int(issueNumber) ?? 0) } }
                                .disabled(verifying || (Int(issueNumber) ?? 0) <= 0)
                        }
                        Link("查看公开反馈", destination: IssueFeedback.issuesURL)
                    }
                    if verifying { ProgressView() }
                    if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                }
                .padding(18).feedbackPanel().padding()
            }
        }
        .navigationTitle("反馈详情")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("删除本机记录", systemImage: "trash", role: .destructive) { removing = true }
                    .disabled(sending)
            }
        }
        .confirmationDialog("删除本机记录和回复凭证？删除后无法再通过本机追加回复。GitHub 上的 Issue 不受影响。", isPresented: $removing, titleVisibility: .visible) {
            Button("删除本机记录", role: .destructive) {
                do {
                    if let relay = FeedbackRelay.configured {
                        try FeedbackKey(id: id, origin: relay.origin).remove()
                    }
                    history.remove(id)
                    dismiss()
                } catch {
                    self.error = error.localizedDescription
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("公开回复这条反馈？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("确认回复") { sendReply() }
        } message: {
            Text("回复将在 GitHub 公开，请勿包含账号、密码、服务器地址等隐私信息。")
        }
        .onChange(of: reply) {
            requestID = UUID()
            if !reply.isEmpty { sent = false }
        }
        .feedbackPage()
        .task {
            history.markRead(id)
            if let number = history.records.first(where: { $0.id == id })?.number {
                await check(number)
            }
        }
        .refreshable {
            if let number = history.records.first(where: { $0.id == id })?.number {
                await check(number)
            } else {
                await history.refresh()
                error = history.error
                history.markRead(id)
                if let number = history.records.first(where: { $0.id == id })?.number {
                    await check(number)
                }
            }
        }
    }

    @ViewBuilder
    private func thread(_ record: FeedbackRecord, number: Int) -> some View {
        Divider()
        LabeledContent("回复", value: "\(record.comments)")
        if firstPage > 1 {
            Button("加载更早的回复") { Task { await check(number, earlier: true) } }
                .disabled(verifying || sending)
        }
        ForEach(replies) { comment in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(verbatim: comment.user?.login ?? "GitHub 用户").lineLimit(1)
                    Spacer()
                    Text(comment.createdAt, format: .relative(presentation: .named))
                }.font(.caption).foregroundStyle(.secondary)
                Text(verbatim: comment.text).textSelection(.enabled)
            }
        }
        if canReply {
            TextField("补充问题信息或回复开发者", text: $reply, axis: .vertical)
                .lineLimit(3...8).textFieldStyle(.roundedBorder).disabled(sending)
            HStack {
                if sent { Label("回复已提交", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
                Spacer()
                Button { confirming = true } label: {
                    if sending { ProgressView() }
                    else { Label("公开回复", systemImage: "paperplane") }
                }
                .disabled(verifying || sending || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func sendReply() {
        guard !sending, let relay = FeedbackRelay.configured,
              let number = history.records.first(where: { $0.id == id })?.number else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                guard let key = try FeedbackKey(id: id, origin: relay.origin).read() else {
                    throw BeachError("此设备没有这条反馈的回复凭证。")
                }
                try await relay.comment(id: id, number: number, requestID: requestID, body: reply, key: key)
                reply = ""
                sent = true
                await check(number)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @MainActor
    private func check(_ number: Int, earlier: Bool = false) async {
        guard !verifying else { return }
        verifying = true
        defer { verifying = false }
        do {
            if let relay = FeedbackRelay.configured {
                canReply = try FeedbackKey(id: id, origin: relay.origin).read() != nil
            }
            if !earlier {
                try await history.verify(id, number: number)
                history.markRead(id)
            }
            let count = history.records.first(where: { $0.id == id })?.comments ?? 0
            let page = earlier ? firstPage - 1 : max(1, (count + 99) / 100)
            let values = try await history.comments(number: number, page: page)
            replies = earlier ? values + replies.filter { item in !values.contains { $0.id == item.id } } : values
            firstPage = page
            error = nil
        } catch {
            if !Task.isCancelled {
                self.error = (error as? BeachError)?.message ?? "暂时无法获取反馈和回复，请稍后重试。"
            }
        }
    }
}
