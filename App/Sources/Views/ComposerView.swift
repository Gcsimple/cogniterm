import SwiftUI
import AcpClient

struct ComposerView: View {
    @ObservedObject var sidecar: SidecarService
    @ObservedObject var conversation: ConversationModel
    @ObservedObject private var quoteStore = TerminalQuoteStore.shared
    /// ⌘L / 空会话 CTA 的落点：把键盘焦点交给输入框，鼠标可以完全不碰。
    @ObservedObject private var appCommands = AppCommandCenter.shared
    @State private var draft: String = ""
    @State private var sending = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 6) {
            // 终端选区引用 chip：一眼能看出「这次带着终端上下文问」，
            // × 可整块丢弃。引用块在发送时才拼进 prompt（见 send()）。
            if quoteStore.hasQuote {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                        .font(.caption2)
                    Text("已引用终端选区（\(quoteStore.quoteLineCount) 行）")
                        .font(.caption2)
                    Spacer(minLength: 4)
                    Button {
                        quoteStore.clear()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("丢弃这段引用")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.10), in: Capsule())
                .padding(.horizontal, 8)
            }

            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text(placeholder)
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 4)
                            .padding(.top, 6)
                    }
                    TextEditor(text: $draft)
                        .font(.body)
                        .frame(height: 64)
                        .focused($inputFocused)
                        .disabled(!canSend)
                }
                if conversation.isWorking {
                    // 中断当前轮次（session/cancel）。
                    Button {
                        Task { await sidecar.cancelCurrent() }
                    } label: {
                        Image(systemName: "stop.circle")
                            .font(.system(size: 28))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .help("中断当前轮次")
                }
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                }
                .buttonStyle(.plain)
                .disabled(!canSend || sending)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(8)

            // 输入框禁用时必须说清原因：否则用户只看到一个点不动的输入框，
            // 分不清是没配置模型、连接失败，还是 agent 正在启动。
            if let reason = disabledReason {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if case .needsKey = sidecar.status {
                        Button("配置模型…") { sidecar.needsOnboarding = true }
                            .controlSize(.small)
                    } else if canRetry {
                        Button(sidecar.status == .stopped ? "连接" : "重试") {
                            Task { await sidecar.retryConnection() }
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
            }

            // 排队状态要可见：单飞 + 重启窗口排队后，用户必须知道"发出去了，
            // 但还在等前面的轮次/等重连"，而不是以为消息丢了。
            if let notice = queueNotice {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "text.append")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if sidecar.queuedPromptCount > 0 {
                        Button("清空排队") { sidecar.clearQueuedPrompts() }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
            }

            if let usage = conversation.usage {
                HStack {
                    Spacer()
                    Text("上下文 \(Self.format(usage.used)) / \(Self.format(usage.size)) tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        // ⌘L（View 菜单）/ 空会话 CTA：把焦点交给输入框。
        // 输入框被禁用时不抢焦点——否则用户看到光标落在灰掉的框里更困惑。
        .onChange(of: appCommands.focusComposerRequests) { _, _ in
            guard canSend else { return }
            inputFocused = true
        }
    }

    private var canSend: Bool {
        // 启动/重连窗口也接受输入：消息会进队列，连接就绪后自动发出。
        sidecar.acceptsPrompt
    }

    /// 排队提示：有排队就报数量；启动/重连窗口即使还没排队也说清"现在发会排队"。
    private var queueNotice: String? {
        if sidecar.queuedPromptCount > 0 {
            switch sidecar.status {
            case .failed, .needsKey, .stopped:
                // 连接不可用时队列不会自己发出，别让用户误以为马上会送达。
                return "排队中 \(sidecar.queuedPromptCount) 条：连接恢复后才会发送，也可以先清空。"
            default:
                return "排队中 \(sidecar.queuedPromptCount) 条：当前轮次结束后按顺序发送。"
            }
        }
        switch sidecar.status {
        case .starting:
            return "agent 正在启动，现在发送的消息会先排队，启动完成后发出。"
        case .restarting:
            return "连接中断，正在自动重连；现在发送的消息会排队，重连完成后发出。"
        default:
            return nil
        }
    }

    /// 禁用原因：一句人话 + 对应的下一步动作（由界面上的按钮承接）。
    private var disabledReason: String? {
        switch sidecar.status {
        case .ready, .starting, .restarting:
            return nil
        case .needsKey:
            return "未配置模型：填入 API Key 或选择自定义端点后才能发送。"
        case .stopped:
            return "agent 未连接：先连接再发送。"
        case .failed:
            return "连接失败：点「重试」重新连接 agent。"
        }
    }

    /// 失败 / 未连接时提供重试入口；启动中、重连中与已就绪不需要。
    private var canRetry: Bool {
        switch sidecar.status {
        case .failed, .stopped: return true
        case .ready, .starting, .restarting, .needsKey: return false
        }
    }

    /// 有引用时 placeholder 换成引导语——用户带着终端输出进来，
    /// 下一步大概率是「这段什么意思 / 怎么修」。
    private var placeholder: String {
        if quoteStore.hasQuote {
            return "问这段终端输出什么（⌘↵ 发送）"
        }
        return "给 agent 发指令，⌘↵ 发送"
    }

    private static func format(_ value: Int64) -> String {
        if value >= 1000 {
            return String(format: "%.1fk", Double(value) / 1000)
        }
        return String(value)
    }

    private func send() {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // 引用块拼在问题前面：fence 包裹让 agent 知道这是终端原文而非用户的话。
        if let quote = quoteStore.quote {
            text = "终端输出（引用）：\n```\n\(quote)\n```\n\n\(text)"
            quoteStore.clear()
        }
        guard canSend, !text.isEmpty else { return }
        draft = ""
        sending = true

        // 发送逻辑统一收在 SidecarService.sendPrompt：示例任务与终端回喂走同一路径
        //（含单飞与排队）。
        Task {
            await sidecar.sendPrompt(text)
            sending = false
        }
    }
}
