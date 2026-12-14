import SwiftUI

/// 会话轨迹（展示面）：用户输入 / 助手消息 / 工具调用 / 计划 / 系统提示。
struct TrajectoryView: View {
    @ObservedObject var conversation: ConversationModel
    /// 代码块「运行」的出口。**由上层注入**：只有它同时握有终端会话、
    /// 输出捕获与「把输出回喂成一次 prompt」这三件事（见 MainSplitView）。
    var onRunCommand: (String) -> Void = { _ in }
    /// 空会话示例任务的出口：点击后发送一条真实 prompt（同样由 MainSplitView 注入）。
    var onExampleTask: (String) -> Void = { _ in }
    /// 空会话主 CTA 的出口：把键盘焦点交给输入框（⌘L 同一条指令）。
    var onFocusComposer: () -> Void = {}
    /// 示例任务是否可点：未连接或 agent 正在跑时置灰，避免点了没反应。
    var canSendExample: Bool = true

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if isBlankConversation {
                        emptyState
                    }
                    ForEach(conversation.rows) { row in
                        RowView(row: row,
                                conversation: conversation,
                                onRunCommand: onRunCommand)
                            .id(row.id)
                    }
                    if conversation.isWorking {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("agent 处理中…").font(.caption).foregroundStyle(.secondary)
                        }
                        .id("working-indicator")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: conversation.rows.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    if let last = conversation.rows.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    } else {
                        proxy.scrollTo("working-indicator", anchor: .bottom)
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    /// 空对话：没有任何用户 / 助手 / 工具行（允许只有「已开始新会话」这类系统提示）。
    /// 用系统行判断会把「新建会话」也排除掉，示例就只在首启出现一次。
    private var isBlankConversation: Bool {
        !conversation.rows.contains { $0.kind != .system }
    }

    /// 空会话：一个主 CTA（聚焦输入框）+ 三条一键示例（点击即发送真实 prompt）。
    ///
    /// 新生最贵的一步是「不知道能问什么」。示例不是装饰性占位文案——它们走
    /// 与 Composer 相同的发送路径，点下去 agent 就真的开始干活。
    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            VStack(spacing: 3) {
                Text("开始一个会话")
                    .font(.headline)
                Text("在下方输入指令；agent 需要授权时会在对话区弹出审批卡。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // 主 CTA：不替你决定问什么，只把焦点送到输入框（与 ⌘L 同一个动作）。
            // 空会话里最需要的正是「开始打字」；示例卡片是辅助，不是替代。
            Button {
                onFocusComposer()
            } label: {
                Label("描述你的任务", systemImage: "square.and.pencil")
                    .font(.caption)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSendExample)
            .help("把焦点放到输入框（⌘L）")
            .padding(.top, 2)
            VStack(spacing: 6) {
                ForEach(Self.examples) { example in
                    Button {
                        onExampleTask(example.prompt)
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: example.icon)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(example.title)
                                    .font(.caption.weight(.medium))
                                Text(example.detail)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.up.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(nsColor: .controlBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSendExample)
                }
            }
            .frame(maxWidth: 360)
            if !canSendExample {
                Text("连接 agent 后即可点选示例，也可以直接在下方输入。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
    }

    /// 示例卡片。prompt 是真正发出去的内容，不受界面上短标题限制。
    private struct ExampleTask: Identifiable {
        let id: String
        let icon: String
        let title: String
        let detail: String
        let prompt: String
    }

    private static let examples: [ExampleTask] = [
        ExampleTask(
            id: "explain-tree",
            icon: "folder",
            title: "解释目录结构",
            detail: "让 agent 先看工作区，讲清主要目录和入口文件",
            prompt: "请先看一下当前工作区，解释目录结构和主要文件的用途，先说结论。"
        ),
        ExampleTask(
            id: "run-tests",
            icon: "checklist",
            title: "跑测试并总结失败",
            detail: "执行项目测试；有失败就说明原因与下一步",
            prompt: "请运行这个项目的测试，如果有失败，总结失败原因并给出修复建议。"
        ),
        ExampleTask(
            id: "terminal-error",
            icon: "exclamationmark.bubble",
            title: "把终端报错交给 agent",
            detail: "带着终端里的报错来问，下一条附上原文即可",
            prompt: "终端里的命令报错了，请帮我定位原因并给出修复步骤；需要更多信息就告诉我该看哪条输出。"
        ),
    ]
}

private struct RowView: View {
    let row: TranscriptRow
    @ObservedObject var conversation: ConversationModel
    let onRunCommand: (String) -> Void

    var body: some View {
        switch row.kind {
        case .user:
            bubble(Text(row.text).font(.body),
                   color: .accentColor.opacity(0.18),
                   alignment: .trailing)
        case .assistant:
            // 助手消息走 Markdown：正文裸文本，代码块带动作条。
            // 用户消息**不渲染**——人写的就是字，别替他把 `2*3` 变成粗体。
            HStack(alignment: .top) {
                MarkdownMessageView(text: row.text,
                                    workspaceRoot: conversation.workspaceRoot,
                                    onRunCommand: onRunCommand)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .controlBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 10))
                    .frame(maxWidth: 520, alignment: .leading)
                Spacer(minLength: 40)
            }
        case .tool:
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.text).font(.system(.caption, design: .monospaced))
                        if let status = row.status {
                            Text(status)
                                .font(.caption2)
                                .foregroundStyle(statusColor(status))
                        }
                    }
                }
                // 完整输出：默认折叠（长结果不进对话流），按需展开。
                // 展开视图限高 200pt + 内部滚动——完整日志可能有几百行，
                // 不限制会把对话区彻底撑飞。
                if let full = row.fullResult, !full.isEmpty {
                    if conversation.isResultExpanded(row.id) {
                        ScrollView {
                            Text(full)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(6)
                        }
                        .frame(maxHeight: 200)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        Button("收起") { conversation.toggleResultExpansion(row.id) }
                            .font(.caption2)
                    } else {
                        Button("展开完整输出（\(full.split(separator: "\n", omittingEmptySubsequences: false).count) 行）") {
                            conversation.toggleResultExpansion(row.id)
                        }
                        .font(.caption2)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        case .plan:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "list.clipboard")
                    .font(.caption)
                    .foregroundStyle(.purple)
                    .padding(.top, 2)
                Text(row.text).font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        case .system:
            Text(row.text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func bubble(_ content: some View, color: Color, alignment: HorizontalAlignment) -> some View {
        HStack {
            if alignment == .trailing { Spacer(minLength: 40) }
            content
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(color, in: RoundedRectangle(cornerRadius: 10))
                .frame(maxWidth: 480, alignment: alignment == .trailing ? .trailing : .leading)
            if alignment == .leading { Spacer(minLength: 40) }
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "completed", "allowed": return .green
        case "rejected", "failed", "error": return .red
        default: return .secondary
        }
    }
}
