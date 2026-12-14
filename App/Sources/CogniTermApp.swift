import SwiftUI
import SwiftData
import AppKit
import Persistence

@main
struct CogniTermApp: App {
    let container: ModelContainer

    init() {
        // 生产库不可用时退化为内存库，保证 UI 仍可启动（并在诊断中体现）。
        if let production = try? PersistenceStack.defaultContainer() {
            container = production
        } else {
            // swiftlint:disable:next force_try
            container = try! PersistenceStack.inMemoryContainer()
        }
    }

    var body: some Scene {
        // **单窗口**（`Window` 而不是 `WindowGroup`）。
        //
        // 审批队列与终端执行平面是窗口内的一等状态：`ConversationModel` 每个窗口
        // 一份，而 `TerminalMCPServer.gate` / `SessionManager` 是进程级单例。
        // 开第二个窗口就会有两份对话流抢同一份审批单——两边各显示一张卡，
        // 在 A 窗口批准后 B 窗口那张还挂着、批准它只会撞上已失效的请求。
        // `Window` 在场景层就只允许一个实例，顺带把 ⌘N 从「新建窗口」腾出来
        // 交给下面的 `WindowShellCommands`（新建会话）。
        Window("CogniTerm", id: "main") {
            MainSplitView()
                .modelContainer(container)
                .frame(minWidth: 960, minHeight: 600)
        }
        .windowToolbarStyle(.unified)
        // 单窗口首次出现的尺寸：只影响首次启动（之后由系统恢复窗口状态）。
        .defaultSize(width: 1240, height: 820)
        // 快捷键走 `.commands` 修饰器（SDK 里没有可构造的顶层 `Commands` 值，
        // 只有 `func commands(@ContentBuilder)` 这个 Scene 修饰器）。
        .commands {
            TerminalCommands()
            WindowShellCommands()
        }

        Settings {
            SettingsView(sidecar: SidecarService.shared)
                .modelContainer(container)
                // 最小尺寸来自内容（左侧分区 + 表单），而不是钉死的 480×460。
                // 审批规则那几行（命令 + 工具/范围/时间 + 开关 + 删除）在 480 宽下
                // 会挤成两行，而设置窗口本来就该允许用户拉大看长路径。
                .frame(minWidth: 780, minHeight: 620)
        }
        // 允许用户缩放：只给最小尺寸，不锁死宽高。
        .defaultSize(width: 900, height: 680)
        .windowResizability(.contentMinSize)
    }
}

/// 「终端」菜单：把 iTerm2 / Terminal.app 的事实标准键位补上。
///
/// 快捷键走**宿主菜单**而不是覆盖 `performKeyEquivalent`：后者在 SwiftTerm 里是
/// `public override`（非 open），模块外禁覆盖；而且上游在 `keyDown` 里明写
/// "The host menu owns its shortcuts" —— 带 Command 的键它会先问一次
/// `NSApp.mainMenu`，菜单接了就不再发给 shell。所以正确做法就是装菜单项，
/// 让 AppKit 的既有机制干活。
///
/// ⌘C / ⌘V / ⌘A **不在这里接管**：SwiftTerm 自己实现了 `copy(_:)` / `paste(_:)` /
/// `selectAll(_:)` responder 动作（`MacTerminalView.swift:3415/3434/3446`），走
/// `keyDown → interpretKeyEvents → doCommand` 路径，和系统 Edit 菜单天然配合。
/// 再包一层只会把标准行为复制一遍。
///
/// 焦点守卫：菜单项在 App 里到处都按得到。不判焦点就会在聊天输入框里按 ⌘K
/// 把终端清屏、按 ⌘R 把 shell 重启 —— 而用户根本没在看终端。
@MainActor
struct TerminalCommands: Commands {
    @ObservedObject private var focus = TerminalFocus.shared
    /// 动作作用于**活跃会话**（本地或 SSH）——菜单在 App 级，够不到窗口状态，
    /// 账户由 SessionManager 这个进程级注册表持有。
    @ObservedObject private var sessions = SessionManager.shared
    /// 面板折叠态（与 MainSplitView 共享同一个 UserDefaults 键）。
    /// 走 @AppStorage 而不是 @State：菜单是 Scene 级，够不到 MainSplitView 的
    /// @StateObject；两处状态不一致时菜单折叠了界面不折叠。
    @AppStorage("terminalPanelCollapsed") private var terminalPanelCollapsed = false

    var body: some Commands {
        CommandMenu("终端") {
            // ── 标签层（⌘1…⌘9 / ⌘⇧[ ⌘⇧] / ⌘W / ⇧⌘N）
            //
            // 单标签时 ⌘1 没有意义，整组不出现——不给用户一堆点了没反应的菜单项。
            // 键位只用**带 ⌘ 的**组合：SwiftTerm 的 keyDown 只在 event 带 Command
            // 时才把键问一次宿主菜单（MacTerminalView.swift:2055），
            // ⌃Tab 之类会被原样发给 shell，菜单项等于不存在。
            if sessions.sessions.count > 1 {
                ForEach(Array(sessions.sessions.prefix(9).enumerated()),
                        id: \.element.id) { index, session in
                    Button("标签 \(index + 1)：\(session.label)") {
                        sessions.activateTab(at: index)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))),
                                      modifiers: .command)
                }
                Divider()
            }

            Button("上一个标签") { sessions.cycleTab(forward: false) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(sessions.sessions.count < 2)
            Button("下一个标签") { sessions.cycleTab(forward: true) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(sessions.sessions.count < 2)

            // 只剩本地会话时 disabled → ⌘W 自动落回系统「关闭窗口」，
            // 而不是变成一个吞掉按键的死项。
            Button("关闭 SSH 标签") { sessions.closeActiveTabIfPossible() }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(!sessions.hasActiveRemoteSession)
            Button("新建 SSH 会话…") { AppCommandCenter.shared.requestNewSSHSession() }
                .keyboardShortcut("n", modifiers: [.command, .shift])

            Divider()

            Button("清屏") { sessions.activeSession.handleShortcut(.clear) }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(!enabled)
            Button("查找…") { sessions.activeSession.handleShortcut(.find) }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!enabled)

            // 选区 → agent 上下文（VS Code「Add to Chat」同款）。
            // ⌘I 而不是 ⌘↵：⌘↵ 在 ComposerView 是发送键，不能抢。
            Button("询问 Agent…") { sessions.activeSession.askAgentWithSelection() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(!focus.isTerminalFocused)

            // 当前屏幕 → agent：懒得拖选时发「眼睛正看着的这一屏」。
            // 不判焦点：读的是缓冲区内容，终端没聚焦也照常可发。
            Button("发送当前屏幕给 Agent…") { sessions.activeSession.sendScreenToAgent() }
                .keyboardShortcut("i", modifiers: [.command, .shift])

            Divider()

            Button("重启 Shell") { sessions.activeSession.handleShortcut(.restart) }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!focus.isTerminalFocused)
            Button("中断") { sessions.activeSession.handleShortcut(.interrupt) }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!enabled)

            // 面板折叠：只想专心聊天时把终端面板（默认 220pt）整个让给对话区。
            // 窗口级动作，不判终端焦点——用户没聚焦终端也可能想收起它。
            // 高度记忆在 terminalPanelHeight 里，展开即恢复，不是删除。
            Button(terminalPanelCollapsed ? "展开终端" : "折叠终端") {
                terminalPanelCollapsed.toggle()
            }
            .keyboardShortcut("j", modifiers: .command)

            Divider()

            Button("放大字号") { sessions.activeSession.handleShortcut(.zoomIn) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!focus.isTerminalFocused)
            Button("缩小字号") { sessions.activeSession.handleShortcut(.zoomOut) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!focus.isTerminalFocused)
            Button("实际字号") { sessions.activeSession.handleShortcut(.zoomReset) }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(!focus.isTerminalFocused)
        }
    }

    /// 需要 shell 真的在跑的动作。焦点 + 运行态两个条件都满足才启用。
    private var enabled: Bool {
        focus.isTerminalFocused && sessions.activeSession.status.isRunning
    }
}

/// 窗口外壳的菜单：File / View / Help 三组主入口。
///
/// 设计约束是「**主操作可纯键盘完成**」：工具栏上的搜索 / 新会话 / 终端开关 /
/// 更多都只是可发现入口，真正的动作定义在菜单里，每项带一个 ⌘ 键位。
/// 菜单在视图树之外，够不到 `MainSplitView` 的 @State，所以一律经
/// `AppCommandCenter` 下发（与 ⇧⌘N 的「新建 SSH 会话」同一个机制）。
@MainActor
struct WindowShellCommands: Commands {
    @ObservedObject private var appCommands = AppCommandCenter.shared
    /// 侧栏显隐与 MainSplitView 共享同一个 UserDefaults 键：菜单里改了，
    /// 窗口里的 NavigationSplitView 要跟着走（反之亦然）。
    @AppStorage("sidebarVisible") private var sidebarVisible = true
    /// 没有会话可新建时把菜单项置灰，而不是让用户点了才在对话流里看到失败。
    @ObservedObject private var sidecar = SidecarService.shared

    private static let docsURL = URL(string: "https://github.com/Gcsimple/cogniterm/blob/main/README.md")!
    private static let issuesURL = URL(string: "https://github.com/Gcsimple/cogniterm/issues/new/choose")!

    var body: some Commands {
        // File → 新建会话（⌘N）。
        //
        // 用 replacing 而不是追加：`Window` 场景本身没有「新建窗口」，但系统
        // 仍然占着 ⌘N 这个位置；不替换的话键位会落在一个不存在的动作上。
        CommandGroup(replacing: .newItem) {
            Button("新建会话") { appCommands.requestNewSession() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!canStartNewSession)
        }

        // View → 显示/隐藏侧栏（⌃⌘S，macOS 的事实标准键位）。
        // 同样走 replacing：系统给的侧栏项不认识我们的 @AppStorage 状态，
        // 两套并存会出现「菜单说隐藏、界面还是开着」。
        CommandGroup(replacing: .sidebar) {
            Button(sidebarVisible ? "隐藏侧栏" : "显示侧栏") {
                sidebarVisible.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            Divider()

            Button("搜索会话…") { appCommands.requestSearch() }
                .keyboardShortcut("f", modifiers: [.command, .option])
            Button("聚焦输入框") { appCommands.requestFocusComposer() }
                .keyboardShortcut("l", modifiers: .command)
        }

        // Help → 文档与反馈。没有 Help Book，替换掉系统的空「CogniTerm 帮助」。
        CommandGroup(replacing: .help) {
            Button("CogniTerm 使用文档") {
                NSWorkspace.shared.open(Self.docsURL)
            }
            Button("报告问题或提建议…") {
                NSWorkspace.shared.open(Self.issuesURL)
            }
        }
    }

    /// 新建会话要求连接真的可用：启动/重连窗口里 `newSession` 没有 client 可发。
    private var canStartNewSession: Bool {
        if case .ready = sidecar.status { return true }
        return false
    }
}
