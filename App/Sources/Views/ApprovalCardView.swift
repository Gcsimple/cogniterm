import SwiftUI
import AcpClient
import PolicyEngine
import Persistence

/// 三档风险角标（低/中/高）。两张审批卡共用，保证同一份 `RiskAssessment`
/// 在两条通道上的颜色和措辞完全一致。
private struct RiskLevelBadge: View {
    let level: RiskLevel

    var body: some View {
        Text(level.displayName)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.16), in: Capsule())
    }

    private var color: Color {
        switch level {
        case .low: return .green
        case .medium: return .orange
        case .high: return .red
        }
    }
}

/// 原生审批卡：展示工具调用、风险标签与工作区边界，用户显式选择后才应答 ACP。
/// 命令文本来自 ToolCallTracker 补给的快照（dsh 0.2 审批请求只带 toolCallId）。
struct ApprovalCardView: View {
    let pending: ConversationModel.PendingPermission
    let workspaceRoot: String?
    var onRespond: (PermissionResponse) -> Void
    var onRemember: (ApprovalRule) -> Void
    /// 「在终端运行」出口：命令注入我们的 PTY 执行、输出回喂 agent。
    /// 与「允许」互斥——选了它就是对 ACP 回 reject（见 respondRunInTerminal）。
    var onRunInTerminal: (String) -> Void = { _ in }

    @State private var rememberRule = false

    private var command: String {
        pending.commandText
    }

    private var hasCommandText: Bool {
        pending.hasCommandText
    }

    private var risk: RiskAssessment {
        // 风险判定只基于真实命令文本；仅有 toolCallId 时不做模式猜测。
        RiskEvaluator.assess(.init(
            tool: pending.toolName,
            command: hasCommandText ? command : "",
            cwd: workspaceRoot,
            workspaceRoot: workspaceRoot
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(.orange)
                Text(pending.params.toolCall.title ?? "工具调用请求（等待审批）")
                    .font(.headline)
                Spacer()
                // 命令没关联上时不能显示"低风险"——空命令当然没有风险标签，
                // 那是"未知"，不是"安全"。
                if hasCommandText {
                    RiskLevelBadge(level: risk.level)
                } else {
                    Text("风险未知")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(.secondary)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                }
                ForEach(risk.reasons, id: \.self) { reason in
                    Text(reason)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                }
            }

            // 工具名 + 命令（关联失败时命令区退化显示工具标识）。
            Text(pending.toolName)
                .font(.caption2)
                .foregroundStyle(.secondary)

            // 关联失败：缺 toolCallId 或命令文本还没到。绝不拿"最近一次工具调用"
            // 顶替，卡片必须明确说这条审批没有对应命令，且禁止直接允许。
            if let notice = pending.associationNotice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            Text(command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

            if let snapshot = pending.snapshot, let path = snapshot.locations.first?.path {
                Text(path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack {
                Toggle("始终允许该命令（仅限本工作区）", isOn: $rememberRule)
                    .font(.caption)
                    .disabled(!hasCommandText)
                Spacer()
                Button("取消") { respond(cancel: true) }
                    .keyboardShortcut(.cancelAction)
                Button("拒绝") { respond(cancel: false, allow: false) }
                    .keyboardShortcut("r", modifiers: .command)
                // 「在终端运行」：拒绝 agent 直接执行，命令进用户的终端
                // （可见、可 Ctrl-C），输出收敛后自动回喂。
                Button("在终端运行") { onRunInTerminal(command) }
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(!hasCommandText)
                    .help("拒绝 agent 直接执行；命令改在你的终端里运行，输出自动回喂给它")
                // 命令没关联上就不允许"直接允许"：用户看不到要执行什么，
                // 这个按钮点下去等于签一张空白支票。
                Button("允许") { respond(cancel: false, allow: true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(!pending.isApprovable)
                    .help(pending.isApprovable ? "" : "命令内容未关联，不能直接允许；可先拒绝或取消")
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.5), lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func respond(cancel: Bool, allow: Bool = false) {
        if !cancel, allow, rememberRule, hasCommandText {
            let rule = ApprovalRule(
                tool: pending.toolName,
                pattern: command,
                workspaceScoped: true
            )
            onRemember(rule)
        }
        if cancel {
            onRespond(.cancel())
        } else {
            // 用服务端本次广告的 optionId 应答，不能回硬编码 ID。
            onRespond(allow
                      ? pending.params.responseAllowing()
                      : pending.params.responseRejecting())
        }
    }
}

/// 终端命令审批卡：agent 通过 MCP `run_in_terminal` 申请在用户终端执行命令。
///
/// 与 ApprovalCardView 的分工：那边应答 ACP `session/request_permission`
/// （dsh 发起，选项 id 由服务端广告）；这边是 App 自己的门——MCP 工具在
/// dsh 侧不走审批（dsh-mcp-client 无审批逻辑、tools/pre-execute 默认 allow），
/// 所以"允许"之后由 App 注入 PTY 执行，输出作为 MCP 工具结果回给 agent。
/// 两条路殊途同归：命令都在用户可见的终端里跑。
struct TerminalCommandCard: View {
    let pending: ConversationModel.PendingTerminalCommand
    var onAllow: () -> Void
    var onReject: () -> Void

    /// 没有命令文本就没有可批准的对象（fail-closed：只能拒绝）。
    private var hasCommandText: Bool {
        !pending.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .foregroundStyle(.blue)
                Text("agent 请求在终端执行命令")
                    .font(.headline)
                Spacer()
                if hasCommandText {
                    RiskLevelBadge(level: pending.risk.level)
                } else {
                    Text("风险未知")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(.secondary)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                }
                Text(TerminalMCP.toolName)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.12), in: Capsule())
            }

            // PolicyEngine 的风险理由（与 ACP 审批卡同一套标签）。
            if !pending.risk.reasons.isEmpty {
                HStack(spacing: 4) {
                    ForEach(pending.risk.reasons, id: \.self) { reason in
                        Text(reason)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15), in: Capsule())
                    }
                }
            }

            Text(pending.command.isEmpty ? "（缺少命令文本，不能执行）" : pending.command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

            // 多会话后必须说清注入到哪台机器、哪个目录：同一条命令在本地 shell
            // 与远程机器上执行的后果完全不同，目录则决定它作用于什么。
            HStack(spacing: 4) {
                Image(systemName: pending.execution.isRemote ? "network" : "laptopcomputer")
                    .font(.caption2)
                Text("目标终端：\(pending.execution.label)")
                    .font(.caption2)
                if let directory = pending.execution.directory {
                    Text("·")
                        .font(.caption2)
                    Text(directory)
                        .font(.system(.caption2, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if pending.execution.isRemote {
                    Text("· 远程登录目录")
                        .font(.caption2)
                }
            }
            .foregroundStyle(.secondary)

            // 远程会话：额外说清「文件工具看的仍然是本地」。不说这句，最容易
            // 让人以为 agent 在远端也有文件读写权限。
            if pending.execution.isRemote, let local = pending.localWorkspaceRoot {
                Text("文件工具（read_file / glob 等）仍只作用于本地：\(local)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if let root = pending.localWorkspaceRoot {
                Text("工作目录：\(root)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // 执行目标与会话在批准时冻结：这里露出会话与命令指纹，方便事后对账
            // （尤其多标签 + 期间切过会话的场景）。
            if let sessionID = pending.execution.sessionID {
                Text("审批绑定：会话 \(String(sessionID.uuidString.prefix(8))) · 命令摘要 \(pending.approval.commandDigest)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text("允许后命令会注入你的终端执行（屏幕可见、可随时 Ctrl-C），输出自动回给 agent。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("取消") { onReject() }
                    .keyboardShortcut(.cancelAction)
                Button("拒绝") { onReject() }
                    .keyboardShortcut("r", modifiers: .command)
                Button("允许执行") { onAllow() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .disabled(!hasCommandText)
                    .help(hasCommandText ? "" : "缺少命令文本，不能直接允许")
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.blue.opacity(0.5), lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}
