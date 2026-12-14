import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import SwiftData
import AcpClient
import PolicyEngine
import Persistence
import SessionLogReader
import TerminalCore

struct MainSplitView: View {
    @StateObject private var sidecar = SidecarService.shared
    @StateObject private var conversation = ConversationModel()
    // shared 而不是自建实例：菜单项（Scene 级 Commands）够不到这里的 @StateObject，
    // 两边的实例不一致时菜单操作的和界面上显示的不是同一个会话。
    /// 终端会话集合（本地 + SSH）。终端面板与 agent 执行平面都指向它的活跃会话。
    @ObservedObject private var sessions = SessionManager.shared
    /// 本地会话：只有它的 cwd（OSC 7）与工作区是同一个坐标系，其余同步逻辑仍指它。
    @ObservedObject private var terminal = TerminalSession.shared
    /// 新建 / 编辑 SSH 会话的表单请求。
    ///
    /// 用一个 `item` 而不是两个 `sheet`：同一个视图上叠两个 sheet 在 macOS 上
    /// 只有一个能稳定出现，而「新建」和「编辑失败的目标」必须走同一个表单。
    @State private var sshSheet: SSHSheetRequest?
    /// DEBUG 夹具：设置窗口没起来时的兜底弹层（只由 `demoSettingsOnLaunch` 打开）。
    @State private var demoSettingsSheet = false
    /// 菜单/快捷键下发的一次性指令（Scene 级 `Commands` 够不到本视图的 `@State`）。
    @ObservedObject private var appCommands = AppCommandCenter.shared
    /// 终端 MCP server（agent 的 run_in_terminal 执行平面）。观察它是为了让
    /// 侧栏那行端点状态在监听成功/失败时自动刷新。
    @ObservedObject private var terminalMCP = TerminalMCPServer.shared

    @Environment(\.modelContext) private var modelContext
    /// App 前后台：审批卡计时只在 active 时走（后台暂停，回来继续）。
    @Environment(\.scenePhase) private var scenePhase
    /// 工作区路径。**持久化**（旧实现是 @State：用户选的工作区每次重启都丢，
    /// 静默重置回 $HOME，而 agent 的 glob 扫整个 home 必炸——TCC EPERM +
    /// 30s 超时，2026-10-17 用 5 个失败会话实证）。空串 = 首启，.task 里落默认值。
    @AppStorage("workspacePath") private var workspacePath: String = ""
    /// 外观（设置 → 通用）。与设置窗口共享同一个 UserDefaults 键：
    /// 设置页应用后这里立刻换色，不必重开窗口。
    @AppStorage(AppAppearance.defaultsKey) private var appearanceRaw = AppAppearance.system.rawValue
    @State private var showDiagnostics = false
    @State private var replay: ReplayItem?
    /// 终端面板高度（**用户拖过分隔条之后**的值）。`0` = 自适应（默认）。
    ///
    /// 旧版是个写死的 220pt——那 220 里 56pt 是标签栏 + 工具条，只剩 164pt 给终端，
    /// 默认字号 12pt 一格 15pt，也就是**不到 11 行**，敲一条 `git status` 就得开滚。
    /// 现在默认走 `TerminalPanelSizing.idealHeight`：行数下限 + 窗口比例取大者，
    /// 跟着窗口高度和字号一起长。用户拖过一次就记绝对值（语义变成"我就要这么高"），
    /// 拖柄右键能恢复自适应。
    @AppStorage("terminalPanelHeight") private var customTerminalHeight: Double = 0
    /// 终端面板折叠态（⌘J / 双击分隔条 / 收起条上的展开按钮）。
    /// 折叠不是删除：高度记忆在 terminalHeight 里，展开即恢复。
    /// 「只想专心聊天」时把默认 220pt 整个还给对话区——旧实现最小 120pt，
    /// 终端永远杵在那儿抢空间。
    @AppStorage("terminalPanelCollapsed") private var terminalPanelCollapsed = false
    /// 侧栏显隐。与菜单（`WindowShellCommands`）共享同一个键：菜单/⌃⌘S 改的状态
    /// 和窗口里真实的列可见性必须是同一个来源，否则会出现「菜单说收起、界面还开着」。
    @AppStorage("sidebarVisible") private var sidebarVisible = true
    /// 拖拽中的起始高度（见 terminalResizeHandle）。
    @State private var heightAtDragStart: Double = 0
    @State private var isDraggingHeight = false
    /// 最近一次「在终端运行」的命令——浮层「立即回喂」时要知道回喂哪条。
    @State private var pendingTerminalCommand: String?
    /// 待审批队列是否展开（顶部总数可点开，保证新到的卡都能被看到）。
    @State private var showPendingApprovalList = false
    /// 待确认的工作区切换：切换会重建 agent 会话，必须先说清后果。
    @State private var pendingWorkspaceSwitch: PendingWorkspaceSwitch?
    /// 「复制诊断」按钮的短暂反馈（否则点完没有任何回应）。
    @State private var diagnosticsCopied = false

    var body: some View {
        NavigationSplitView(columnVisibility: sidebarVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 240, ideal: 280)
        } detail: {
            detail
                // 标题栏统一在这里出：标题是产品名，副标题回答「在哪个工作区 /
                // 连上没有 / 什么模型」——这三件事决定用户下一步该做什么。
                .navigationTitle("CogniTerm")
                .navigationSubtitle(windowSubtitle)
        }
        .toolbar { windowToolbar }
        // 外观只作用于 App 自己的界面（终端配色由命令行程序自己决定）。
        .preferredColorScheme(AppAppearance(rawValue: appearanceRaw)?.colorScheme)
        .task {
            sidecar.conversation = conversation
            // 首启：落默认工作区 ~/CogniTerm（不存在则创建）。
            if workspacePath.isEmpty {
                workspacePath = SidecarService.defaultWorkspaceURL().path
            }
            // 旧版路径输入框把 `log` 解析成 `$HOME/log` 留下的残留，见 WorkspacePaths。
            var repaired = workspacePath
            if WorkspacePaths.repairLegacyResidue(&repaired) {
                workspacePath = repaired
                conversation.appendSystem("工作区已从 ~/log 恢复到默认的 ~/CogniTerm（旧版路径输入框的遗留值，改一次即记住）")
            }
            conversation.workspaceRoot = workspacePath
            // ⚠️ sidecar.workspaceRoot 必须在这里显式赋值。旧实现只在 applyWorkspace()
            // 里设它，首启时保持字段默认值 $HOME——于是 sidebar 里显示的路径和
            // sidecar 真正的 WORKSPACE_ROOT（以及 dsh 内层 sandbox 的 workspaceRoot，
            // 它取 process.cwd()）**永远是两个东西**，而用户问「当前目录有什么文件夹」
            // 时 agent 扫的就是整个 $HOME（2026-10-17 实证：5 次尝试全败）。
            sidecar.workspaceRoot = URL(fileURLWithPath: workspacePath)
            loadRules()
            loadSettings()
            terminal.start(root: URL(fileURLWithPath: workspacePath))
            // 恢复上次的终端现场（手开的 SSH 标签）。放在 start 之后：
            // 本地 shell 先起来，恢复出来的远程标签排在它后面。
            // 只做一次，重复调用是幂等的（SessionManager 内部有 didRestore 标记）。
            sessions.restoreWorkspaceIfNeeded(root: FileManager.default.homeDirectoryForCurrentUser)
            // 终端 MCP server：agent 的 run_in_terminal 工具经它在我们的 PTY 上
            // 执行（审批门 = conversation，执行平面 = SessionManager 的活跃会话）。
            // sidecar.start() 会在 session/new 前启动它并注册 mcpServers；这里先把依赖接好。
            let mcp = TerminalMCPServer.shared
            mcp.gate = conversation
            // 多会话后执行平面是「当时的活跃会话」：SessionManager 委托 + 审批卡
            // 标注目标（本地 / user@host），见 SessionManager 的 executor 扩展。
            mcp.executor = sessions
            // 值捕获（MainSplitView 是 struct，无法 weak）：捕获到的都是 app 级
            // 长生命周期对象（sidecar/conversation 单例或随窗口存活），强持有无泄漏。
            // 迟到的输出（超过 55s 窗口才收敛的命令）经这里回喂成一次 prompt。
            mcp.onLateOutput = { command, output in
                self.feedTerminalOutputBackToAgent(command: command, output: output)
            }
            // App 侧否决（目标漂移 / 会话已关闭）也要进对话流：用户点了允许却没执行，
            // 不能只在 agent 的工具结果里解释。
            mcp.onNotice = { text in
                conversation.appendSystem(text)
            }
            // 零配置：自动播种 profile，有 Key 直连，无 Key 弹一次引导。
            await sidecar.bootstrap()

            #if DEBUG
            // 外观回归入口：`defaults write com.cogniterm.app demoTranscriptOnLaunch -bool YES`
            // 只往对话区落一段示例消息，不连 agent、不发请求。用于截图核对
            // Markdown 排版与代码块动作条——**真机外观没法用单测断言**，
            // 而 UI 自动化在这台机器上被 TCC 挡死（osascript -10004）。
            //
            // 用 UserDefaults 而不是启动参数：`open --args` 在本机实测传不进去
            // （`pgrep -f -- --flag` 命中不到，2026-10-26）。
            if UserDefaults.standard.bool(forKey: "demoTranscriptOnLaunch") {
                conversation.appendUser("终端会话切换能不能不用鼠标？")
                conversation.appendAssistant(Self.demoTranscript)
            }

            // 审批卡抓手：`defaults write com.cogniterm.app demoApprovalOnLaunch -bool YES`
            // 演示对端的第一条 prompt 必定回 tool_call(`rm -rf build/`) +
            // request_permission，于是启动就能截到「agent 想跑命令，等你批准」这一屏。
            if UserDefaults.standard.bool(forKey: "demoApprovalOnLaunch") {
                await sidecar.enterDemo()
                // 走统一发送入口（单飞/排队），不要绕开它直接 client.prompt。
                await sidecar.sendPrompt("清一下构建产物")
            }

            // 远程执行目录抓手：`defaults write com.cogniterm.app demoSSHPort -int 65021`
            // + `defaults write com.cogniterm.app demoSSHRemoteDirectory -string "/opt/app"`
            // 直接开一个指向本机高位端口的 SSH 会话（连接必然被拒），用来核对
            // 「远程会话的工具条长什么样、远程目录入口在不在」——UI 自动化被 TCC
            // 挡死（osascript -10004），这是唯一能自动截到这一屏的办法。
            if let demoPort = UserDefaults.standard.object(forKey: "demoSSHPort") as? Int {
                let remote = UserDefaults.standard.string(forKey: "demoSSHRemoteDirectory")
                sessions.openSSHSession(
                    target: SSHTarget(host: "127.0.0.1", port: demoPort, username: "demo"),
                    label: "demo@127.0.0.1",
                    root: FileManager.default.homeDirectoryForCurrentUser,
                    remoteDirectory: remote
                )
            }

            // 设置窗口抓手：`defaults write com.cogniterm.app demoSettingsOnLaunch -bool YES`
            // Settings 是独立 Scene，除了 ⌘, 没有程序化入口，而 UI 自动化在本机被
            // TCC 挡死（osascript -10004）。改文案后要靠这一屏核对行高与换行。
            //
            // 先试 selector（拿真窗口 → 看得到真实的可缩放布局），没起来再退回
            // sheet：夹具不能有"有时不出图"这种不确定性。
            if UserDefaults.standard.bool(forKey: "demoSettingsOnLaunch") {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                NSApp.activate(ignoringOtherApps: true)
                Self.showSettingsWindow()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Self.settingsWindowIsVisible() { demoSettingsSheet = true }
            }

            // 新建 SSH 表单抓手：`defaults write com.cogniterm.app demoNewSSHOnLaunch -bool YES`
            // 表单只在 ⇧⌘N 之后才存在，同理需要一个不靠键盘的开法。
            if UserDefaults.standard.bool(forKey: "demoNewSSHOnLaunch") {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                sshSheet = SSHSheetRequest(prefill: nil)
            }

            // 宠物抓手：`defaults write com.cogniterm.app demoPetLine -string "git st"`
            // 喂一行文本进去，等价于「用户刚敲完这行」——宠物面板与行内灰字都是
            // 输入驱动的，不这样喂就得真敲键盘（TCC 挡死，见 TerminalSession.injectDemoInput）。
            if let demoLine = UserDefaults.standard.string(forKey: "demoPetLine"), !demoLine.isEmpty {
                // 等 PTY 起来：scheduleLaunch 是异步的，早喂会写进 nil pty。
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                sessions.activeSession.injectDemoInput(demoLine)
            }
            #endif
        }
        // D1：终端里 cd 之后（OSC 7），审批卡与规则匹配的 cwd 跟着真实目录走。
        // 只同步 conversation.workspaceRoot——sidecar 的 workspaceRoot 是会话级
        // cwd，归 applyWorkspace 管，两个概念故意不合并。
        .onChange(of: terminal.shellDirectory) { _, newValue in
            if let newValue, newValue != conversation.workspaceRoot {
                conversation.workspaceRoot = newValue
            }
        }
        // 审批计时跟随 App 前后台：切走时停表，回来从剩余窗口继续。
        // 不这样做的话，用户在后排卡还没展示时切走，卡会被静默作废。
        // scenePhase 之外再挂 NSApplication 前后台通知：窗口场景的 phase
        // 不一定覆盖"整个 App 失焦"，两条路径都收敛到同一个幂等入口。
        .onChange(of: scenePhase) { _, phase in
            conversation.setApplicationActive(phase == .active)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            conversation.setApplicationActive(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            conversation.setApplicationActive(false)
        }
        .sheet(isPresented: $sidecar.needsOnboarding) {
            OnboardingView(
                sidecar: sidecar,
                workspacePath: $workspacePath,
                onWorkspaceApplied: applyOnboardingWorkspace
            )
        }
        .sheet(item: $sshSheet) { request in
            NewSSHSessionSheet(prefill: request.prefill)
        }
        #if DEBUG
        // 兜底夹具：与 Settings 场景同一个视图、同样的最小尺寸，只是换了容器。
        // 只用于核对文案换行，不代表真窗口的标题栏。
        .sheet(isPresented: $demoSettingsSheet) {
            SettingsView(sidecar: sidecar)
                .frame(minWidth: 780, minHeight: 620)
        }
        #endif
        // ⇧⌘N：菜单在视图树之外，只能靠计数变化把 sheet 拉起来。
        .onChange(of: appCommands.newSSHSessionRequests) { _, _ in
            sshSheet = SSHSheetRequest(prefill: nil)
        }
        // ⌘N / 工具栏「新建会话」：与侧栏那个按钮同一条路径（同一连接、不重连）。
        .onChange(of: appCommands.newSessionRequests) { _, _ in
            Task { await sidecar.newSession() }
        }
        // ⌥⌘F / 工具栏「搜索」：搜索弹层挂在侧栏上，侧栏收起时先把列拉回来
        // （弹层由 SidebarView 自己消费待处理标记并展示）。
        .onChange(of: appCommands.searchRequestPending) { _, pending in
            if pending { sidebarVisible = true }
        }
        .sheet(item: $replay) { item in
            SessionReplayView(state: item.state, title: item.title)
        }
        // 切工作区会重建 agent 会话：先说清楚后果，再动手。
        // 「取消」走 dismissal 回调（按钮与 Esc 都收敛到这里），只还原路径——
        // sidecar / 对话 / 终端此时一个字节都还没改。
        .confirmationDialog(
            "切换工作区？",
            isPresented: Binding(
                get: { pendingWorkspaceSwitch != nil },
                set: { presented in
                    if !presented { cancelWorkspaceSwitch() }
                }
            ),
            titleVisibility: .visible,
            presenting: pendingWorkspaceSwitch
        ) { pending in
            Button("切换并重建会话") {
                let target = pending.target
                pendingWorkspaceSwitch = nil
                commitWorkspaceSwitch(to: target, reconnect: true)
            }
            Button("取消", role: .cancel) { }
        } message: { pending in
            Text("会从 \(workspaceDisplayName(pending.previous)) 换到 \(workspaceDisplayName(pending.target))。"
                 + "agent 会话会按新目录重建：agent 会失去当前上下文，正在生成的回复会中断；"
                 + "对话记录仍留在窗口里。终端 shell 不重启，只提示目录已变。")
        }
    }

    // MARK: - 标题栏

    /// 统一标题栏工具栏：搜索 / 新会话 / 终端开关 / 更多。
    ///
    /// 每个按钮都对应一个菜单键位（⌥⌘F / ⌘N / ⌘J / ⌘L）——工具栏只是**可发现
    /// 入口**，纯键盘用户不必把焦点移到标题栏就能完成同样的动作。
    @ToolbarContentBuilder
    private var windowToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                appCommands.requestSearch()
            } label: {
                Label("搜索会话", systemImage: "magnifyingglass")
            }
            .help("搜索历史会话（⌥⌘F）")

            Button {
                appCommands.requestNewSession()
            } label: {
                Label("新建会话", systemImage: "plus.bubble")
            }
            .help("新建会话（⌘N）：忘掉当前上下文，在同一连接上重开一个会话")
            .disabled(!canStartNewSession)

            Button {
                terminalPanelCollapsed.toggle()
            } label: {
                Label(terminalPanelCollapsed ? "显示终端" : "隐藏终端",
                      systemImage: terminalPanelCollapsed
                          ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
            }
            .help(terminalPanelCollapsed ? "展开终端面板（⌘J）" : "折叠终端面板（⌘J）")

            Menu {
                moreMenu
            } label: {
                Label("更多", systemImage: "ellipsis.circle")
            }
            .help("诊断、回放、设置与文档")
        }
    }

    /// 副标题：工作区名 · 连接状态 · 当前模型。
    ///
    /// 回答「我在哪、通不通、谁在干活」——三个决定下一步动作的事实，
    /// 而不是把会话 UUID 塞进标题栏。
    private var windowSubtitle: String {
        var parts: [String] = []
        parts.append(workspacePath.isEmpty
                     ? "未设置工作区"
                     : URL(fileURLWithPath: workspacePath).lastPathComponent)
        parts.append(shortStatusLabel)
        if let model = sidecar.modelConfigOption?.currentLabel, !model.isEmpty {
            parts.append(model)
        }
        return parts.joined(separator: " · ")
    }

    private var shortStatusLabel: String {
        switch sidecar.status {
        case .ready: return "已连接"
        case .starting: return "启动中"
        case .restarting: return "重连中"
        case .needsKey: return "未配置模型"
        case .failed: return "连接失败"
        case .stopped: return "未连接"
        }
    }

    /// 新建会话要求连接可用：菜单与工具栏共用同一个判定（否则菜单亮着、
    /// 点下去只会在对话流里报「尚未连接」）。
    private var canStartNewSession: Bool {
        if case .ready = sidecar.status { return true }
        return false
    }

    /// 侧栏显隐的桥：@AppStorage 的 Bool ↔ NavigationSplitView 的枚举。
    /// 用户拖系统自带的侧栏按钮时会写回这里，菜单读到的状态因此不会过期。
    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { sidebarVisible ? .all : .detailOnly },
            set: { sidebarVisible = ($0 != .detailOnly) }
        )
    }

    /// 「更多」：低频但需要随手可达的入口，不占标题栏位置。
    @ViewBuilder
    private var moreMenu: some View {
        Button("搜索历史会话…") { appCommands.requestSearch() }
        Button("回放会话轨迹（JSONL）…") { chooseAndReplayJSONL() }
        Divider()
        Toggle("显示诊断输出", isOn: $showDiagnostics)
        Button(diagnosticsCopied ? "已复制诊断" : "复制诊断") { copyDiagnostics() }
        Button("重新连接 agent") { Task { await sidecar.retryConnection() } }
        Divider()
        SettingsLink { Text("设置…") }
        Button("使用文档") { NSWorkspace.shared.open(Self.docsURL) }
        Button("报告问题") { NSWorkspace.shared.open(Self.issuesURL) }
    }

    private static let docsURL = URL(string: "https://github.com/Gcsimple/cogniterm/blob/main/README.md")!
    private static let issuesURL = URL(string: "https://github.com/Gcsimple/cogniterm/issues/new/choose")!

    // MARK: - Sidebar

    /// 侧栏只有三段（上下文 / 会话 / 底栏），实现见 `SidebarView`。
    ///
    /// 2026-10-18 重排后的分工：
    /// - 终端会话与 SSH 书签 → 搬到终端面板的标签栏（`TerminalTabBar`）
    /// - serverInfo / 审批模式 / 沙箱 → 收进上下文弹层
    /// - 演示模式 / JSONL 回放 / 诊断 → 收进底栏「进阶」弹层
    /// - 会话配置（模型 / 推理档）→ 底栏一键切换
    /// - 历史会话 → 进侧栏即拉取、只露最近 5 条，全量进可搜索的 sheet
    private var sidebar: some View {
        SidebarView(
            sidecar: sidecar,
            conversation: conversation,
            terminalMCP: terminalMCP,
            workspacePath: $workspacePath,
            showDiagnostics: $showDiagnostics,
            onApplyWorkspace: applyWorkspace,
            onChooseWorkspace: chooseWorkspace,
            onReplayJSONL: chooseAndReplayJSONL
        )
    }

    // MARK: - Detail

    private var detail: some View {
        // 先量一次可用高度：终端该多高取决于「还剩多少地方」，不是常数。
        // 放在 detail 最外层而不是各个子视图里，是为了让拖拽手柄和 frame 用**同一个**
        // 数值——两处各测一次，在窗口缩放动画的那几帧里会算出不同的高度。
        GeometryReader { proxy in
            detailContent(availableHeight: proxy.size.height)
        }
    }

    private func detailContent(availableHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                demoModeBanner
                setupNeededBanner
                sidecarFailureBanner
                reconnectingBanner
                cwdDivergenceBar
                TrajectoryView(conversation: conversation,
                               onRunCommand: runCommandFromMessage,
                               onExampleTask: sendExampleTask,
                               onFocusComposer: { appCommands.requestFocusComposer() },
                               canSendExample: canSendExample)
                // 审批待决策区是对话流的**兄弟**而不是内容：它不参与
                // TrajectoryView 内部的滚动，窗口怎么滚都留在可见位置。
                if conversation.pendingApprovalCount > 0 {
                    approvalDock
                }
                Divider()
                ComposerView(sidecar: sidecar, conversation: conversation)
            }
            // 与 `TerminalPanelSizing.conversationFloor` 是同一个数：
            // 那边按它算终端的封顶预算，这边按它约束实际布局。
            // 写成两处字面量的话，改一个忘一个 → 预算比实际大，两者互相挤。
            .frame(minHeight: TerminalPanelSizing.conversationFloor)
            .frame(maxHeight: .infinity)

            if terminalPanelCollapsed {
                collapsedTerminalBar
            } else {
                terminalResizeHandle(availableHeight: availableHeight)

                VStack(spacing: 0) {
                    // 会话切换在终端面板顶上（而不是侧栏）：用户看的是这块终端，
                    // 切会话的手应该落在这里。侧栏从此不再提「终端」。
                    TerminalTabBar(
                        sessions: sessions,
                        onNewSSH: { sshSheet = SSHSheetRequest(prefill: nil) },
                        onError: { conversation.appendSystem($0) }
                    )
                    Divider()

                    // 每个会话一个常驻面板（ZStack + opacity）：切换会话不重建 NSView，
                    // 各会话的 scrollback、正在跑的命令、未读计数全部保留。
                    // 隐藏者不接收点击/键盘（allowsHitTesting），焦点由 SessionManager 交还。
                    ZStack {
                        ForEach(sessions.sessions) { session in
                            let isActive = session.id == sessions.activeSessionID
                            TerminalPanel(
                                session: session,
                                onRunCapture: { output in
                                    guard let command = pendingTerminalCommand else { return }
                                    feedTerminalOutputBackToAgent(command: command, output: output)
                                },
                                // 「编辑目标」：打开预填了该会话目标的表单，
                                // 连接成功后旧会话由表单自己关闭（替换语义）。
                                onEditSSHTarget: { failed in
                                    sshSheet = SSHSheetRequest(prefill: failed)
                                }
                            )
                            .opacity(isActive ? 1 : 0)
                            .allowsHitTesting(isActive)
                        }
                    }
                }
                // 标签栏算在终端面板高度里（可拖拽的仍是这一整块），
                // 否则每次展开都凭空多出 26pt 挤掉对话区。
                .frame(height: resolvedTerminalHeight(availableHeight: availableHeight))
            }
        }
    }

    /// 演示模式常驻标识。
    ///
    /// 放在对话区顶部而不是侧栏角落：演示回复和真实模型长得一样，用户必须
    /// 一眼能看出当前没连真实模型（也没有 run_in_terminal 工具）。
    @ViewBuilder
    private var demoModeBanner: some View {
        if sidecar.isDemoMode {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                Text("演示模式")
                    .font(.caption.weight(.semibold))
                Text("回复来自内置对端，不连接真实模型，也没有终端工具")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color.orange.opacity(0.12))
        }
    }

    /// 用户「稍后设置」关掉引导后的常驻入口。
    ///
    /// 只在 `needsKey` 且引导已关闭时出现：一旦连接成功（或进入演示）就消失。
    @ViewBuilder
    private var setupNeededBanner: some View {
        if case .needsKey = sidecar.status, !sidecar.needsOnboarding {
            HStack(spacing: 8) {
                Image(systemName: "key")
                    .foregroundStyle(.orange)
                Text("还没有可用的模型配置")
                    .font(.caption.weight(.semibold))
                Text("可以现在配置，或先用演示模式体验。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("进入演示模式") {
                    Task { await sidecar.enterDemo() }
                }
                .controlSize(.small)
                Button("打开配置引导…") {
                    sidecar.needsOnboarding = true
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.yellow.opacity(0.12))
        }
    }

    /// 连接失败时的主区域错误条：**原因 + 重试 + 复制诊断**。
    ///
    /// 旧实现只有侧栏状态点变色，用户看到的是「怎么不动了」；失败详情又埋在
    /// 进阶弹层的诊断里。这里把结论、下一步动作和可反馈的原始信息放到同一处。
    @ViewBuilder
    private var sidecarFailureBanner: some View {
        if let guidance = sidecar.failureGuidance {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(guidance.reason)
                        .font(.caption.weight(.semibold))
                    Text(guidance.nextStep)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(diagnosticsCopied ? "已复制" : "复制诊断") {
                    copyDiagnostics()
                }
                .controlSize(.small)
                Button("重试连接") {
                    Task { await sidecar.retryConnection() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.red.opacity(0.10))
        }
    }

    /// 连接断开后自动重连中的主区域提示。
    ///
    /// 侧栏状态点也会变，但只靠一个点变色用户看不出"正在恢复、之前的上下文还在不在"。
    /// 这里明确三件事：连接断了、正在自动重连、现在发的消息会排队（不会丢）。
    @ViewBuilder
    private var reconnectingBanner: some View {
        if sidecar.status == .restarting {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("连接中断，正在自动重新连接…")
                        .font(.caption.weight(.semibold))
                    Text(sidecar.queuedPromptCount > 0
                         ? "已排队 \(sidecar.queuedPromptCount) 条消息，重连完成后会自动按顺序发送。"
                         : "重连完成后会尽量恢复原会话上下文；现在发送的消息会先排队。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.10))
        }
    }

    /// 复制诊断：报告内容由 SidecarService 生成（版本 / 状态 / 工作区 / 诊断行）。
    private func copyDiagnostics() {
        let text = sidecar.diagnosticsReport()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        diagnosticsCopied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            diagnosticsCopied = false
        }
    }

    /// 空会话示例任务能不能点：启动/重连窗口也允许——消息会进队列，连接就绪后发出。
    private var canSendExample: Bool {
        sidecar.acceptsPrompt
    }

    /// 示例任务走与 Composer 完全相同的发送路径，产生一次真实 prompt。
    private func sendExampleTask(_ prompt: String) {
        guard canSendExample else {
            conversation.appendSystem("agent 还没连接，示例没有发出。请先完成配置或点「重试连接」。")
            return
        }
        Task { await sidecar.sendPrompt(prompt) }
    }

    /// 审批待决策区：**固定在窗口可见位置**，不跟随对话流滚动。
    ///
    /// 结构上它已经是 TrajectoryView（内部自带 ScrollView）的兄弟节点；这里再补
    /// 三条把「固定」坐实：
    ///   1. `layoutPriority(1)`：窗口变矮时先压对话流，审批卡不跟着被挤走；
    ///   2. 队列展开列表限高 + 内部滚动：排了 8 条也顶不掉队首卡片；
    ///   3. 自己的背景与分隔线：读起来是「等你决定的坞」，而不是对话里的一行。
    @ViewBuilder
    private var approvalDock: some View {
        VStack(spacing: 0) {
            Divider()
            pendingApprovalBanner
            if let head = conversation.headApproval {
                switch head {
                case .terminal(let pending):
                    TerminalCommandCard(
                        pending: pending,
                        onAllow: { conversation.respondTerminalCommand(allow: true) },
                        onReject: { conversation.respondTerminalCommand(allow: false) }
                    )
                case .permission(let pending):
                    ApprovalCardView(
                        pending: pending,
                        workspaceRoot: conversation.workspaceRoot,
                        onRespond: { conversation.respond($0) },
                        onRemember: rememberRule,
                        // 「在终端运行」：respond reject（dsh 不执行）+ 命令注入
                        // 我们的 PTY + 输出捕获回喂。见 respondRunInTerminal。
                        onRunInTerminal: { command in
                            conversation.respondRunInTerminal()
                            pendingTerminalCommand = command
                            // 与 MCP 的 run_in_terminal 同一条路径：注入**活跃会话**
                            // （本地或 SSH 一致）。写死本地单例的话，用户在 SSH
                            // 会话里点「在终端运行」，命令会跑到看不见的本地终端里。
                            sessions.runCommandCaptured(command) { output in
                                feedTerminalOutputBackToAgent(command: command, output: output)
                            }
                        }
                    )
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .layoutPriority(1)
    }

    /// 统一待审批队列的计数条。
    ///
    /// 两条通道合并后，用户需要一眼看到"还有几件事在等我"，而不是逐个猜。
    /// 点总数可展开完整队列：后排队审批也要可见（它们还没开始计时）。
    /// 文案与下方卡片严格同源（都取 `headApproval`）：只有一条时明说
    /// 「下方卡片等你决定」，多条时给出剩余条数，避免"数字和卡片对不上"。
    private var pendingApprovalBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showPendingApprovalList.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full.fill")
                        .foregroundStyle(.orange)
                    Text("待审批 \(conversation.pendingApprovalCount) 条")
                        .font(.caption.weight(.semibold))
                    if let head = conversation.headApproval {
                        Text(conversation.pendingApprovalCount == 1
                             ? "· 下方 \(head.kindTitle)卡片等你决定"
                             : "· 当前：\(head.kindTitle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if conversation.pendingApprovalCountBehindHead > 0 {
                        Text("· 其余 \(conversation.pendingApprovalCountBehindHead) 条处理完这条后继续")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: showPendingApprovalList ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .buttonStyle(.plain)

            if showPendingApprovalList {
                // 限高 + 内部滚动：队列再长也不能把下方的决策卡片顶出窗口。
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(conversation.pendingApprovals) { approval in
                            pendingApprovalRow(approval)
                        }
                        Text("排队中的卡不开始计时；成为队首且 App 在前台后才计时，切后台会暂停。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.top, 2)
                    }
                }
                .frame(maxHeight: 140)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    /// 队列里的一行（只读展示：真正处理仍走队首卡片，避免误点后排）。
    @ViewBuilder
    private func pendingApprovalRow(_ approval: ConversationModel.PendingApproval) -> some View {
        let isHead = conversation.headApproval?.id == approval.id
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: isHead ? "hourglass" : "clock")
                .font(.caption2)
                .foregroundStyle(isHead ? .orange : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(isHead ? "\(approval.kindTitle) · 当前审批" : "\(approval.kindTitle) · 排队中")
                    .font(.caption.weight(isHead ? .semibold : .regular))
                switch approval {
                case .permission(let pending):
                    Text(pending.commandText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                case .terminal(let pending):
                    Text("\(pending.execution.summary) · \(pending.command)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
    }

    /// 面板最终高度。
    ///
    /// 用户拖过就用他定的值，否则按行数下限 / 窗口比例自适应。**两种都要过一遍
    /// 当前窗口的预算**——窗口一缩就把对话区挤没、把终端留在原来的高度上，是
    /// 这种「记住绝对高度」的布局最容易出的问题。
    private func resolvedTerminalHeight(availableHeight: CGFloat) -> Double {
        let fontSize = sessions.activeSession.fontSize
        if customTerminalHeight > 0 {
            return TerminalPanelSizing.displayHeight(desired: customTerminalHeight,
                                                     available: availableHeight,
                                                     fontSize: fontSize)
        }
        return TerminalPanelSizing.idealHeight(available: availableHeight, fontSize: fontSize)
    }

    /// 终端目录 ≠ agent 工作区时的提示条。
    ///
    /// 双轨的成因是**协议级**的：dsh-acp 的 session cwd 在 session/new 时固定
    /// （`dsh-acp/lib/index.js:1217`，resume 还校验一致、不一致直接 invalidParams），
    /// 没有 session 级 cwd 变更 API。终端里 cd 到别处后 agent 的读写边界不会
    /// 跟着走——旧实现里这个 diverge 完全不可见，用户以为 agent「看到的是同一个
    /// 目录」，权限答案和文件列表全都对不上。
    /// 这里只做「可见 + 一键把终端拉回工作区」；反向（agent 跟随终端）需要重建
    /// 会话，归工作区切换流程管。
    private var cwdDivergenceBar: some View {
        Group {
            // 跟着**活跃**会话走，且只在本地会话显示。
            //
            // SSH 会话下这条**必须**关掉，理由不只是"无可比性"：远端 shell 若
            // 真的发了 OSC 7，`shellDirectory` 就是一个远程路径，拿它跟本地
            // workspacePath 比会得出"终端在 /opt/app，agent 工作区是 ~/CogniTerm"
            // 这种错乱提示，而旁边的「终端 cd 到工作区」按钮会把一个**本地**
            // 路径 `cd` 到远端去。
            //
            // 远程会话里「命令在哪跑」由终端工具栏的目录入口承载（唯一一处），
            // 「文件工具看的还是本地」由审批卡说明——不在这里再重复一遍。
            if sessions.activeSession.kind == .local,
               let shellDirectory = sessions.activeSession.shellDirectory,
               !workspacePath.isEmpty,
               shellDirectory != workspacePath {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                    Text("终端在 \(URL(fileURLWithPath: shellDirectory).lastPathComponent)，agent 工作区是 \(URL(fileURLWithPath: workspacePath).lastPathComponent)（agent 读写边界不跟随终端 cd）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("终端 cd 到工作区") {
                        sessions.activeSession.syncWorkingDirectory()
                    }
                    .font(.caption2)
                    .disabled(!sessions.activeSession.status.isRunning)
                    .help("往终端注入 cd 命令，把 shell 拉回 agent 工作区")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.10))
            }
        }
    }

    /// 折叠后的终端条：24pt 横条 = 展开按钮 + 当前会话（可换）+ 目录。
    ///
    /// 折叠时标签栏看不到，所以这里补一个会话菜单——否则「有两条 SSH、其中一条
    /// 在跑构建」的情况下，折叠状态下无法切会话，只能先展开再切。
    private var collapsedTerminalBar: some View {
        HStack(spacing: 8) {
            Button {
                terminalPanelCollapsed = false
            } label: {
                Label("展开终端", systemImage: "chevron.up")
            }
            .font(.caption)
            .buttonStyle(.plain)
            .help("展开终端面板（⌘J 或双击原分隔条位置）")

            Menu {
                ForEach(sessions.sessions) { session in
                    Button {
                        sessions.activate(session.id)
                    } label: {
                        if session.id == sessions.activeSessionID {
                            Label(session.label, systemImage: "checkmark")
                        } else {
                            Text(session.label)
                        }
                    }
                }
            } label: {
                Text(sessions.activeSession.terminalTitle.isEmpty
                     ? sessions.activeSession.defaultTitle
                     : sessions.activeSession.terminalTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Spacer(minLength: 8)
            if let directory = sessions.activeSession.directoryText {
                Text(directory)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    /// 终端与对话区之间的可拖拽分隔条。
    ///
    /// 为什么不用 VSplitView 的默认分隔：它的比例既不可读也不可写——
    /// 无法持久化、无法 clamp、拖动时也没有视觉反馈。4pt 自绘手柄 +
    /// 拖拽改 @AppStorage 里的高度，行为完全可控（单测 clamp 纯函数）。
    /// 双击 = 折叠/展开（⌘J 同款）：只想聊天时一下让出 220pt。
    private func terminalResizeHandle(availableHeight: CGFloat) -> some View {
        Rectangle()
            .fill(isDraggingHeight ? Color.accentColor : Color(nsColor: .separatorColor))
            .frame(height: TerminalPanelSizing.handleHeight)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .accessibilityLabel("调整终端面板高度")
            .help(resizeHandleHelp(availableHeight: availableHeight))
            .onTapGesture(count: 2) {
                terminalPanelCollapsed.toggle()
            }
            // 恢复自适应用右键而不是再抢一个双击：双击已经给了「折叠」，
            // 同一个手势背两种语义，用户只能靠猜。
            .contextMenu {
                Button("恢复自适应高度") { customTerminalHeight = 0 }
                    .disabled(customTerminalHeight <= 0)
                Divider()
                Button(terminalPanelCollapsed ? "展开终端" : "折叠终端") {
                    terminalPanelCollapsed.toggle()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if !isDraggingHeight {
                            isDraggingHeight = true
                            // 从**现在看到的高度**起拖。自适应态下 customTerminalHeight
                            // 是 0，拿它当起点会让第一次拖拽直接跳到底。
                            heightAtDragStart = resolvedTerminalHeight(availableHeight: availableHeight)
                        }
                        // 存宽松钳制后的值，不存显示值：窗口拖小一次就永久变矮的 bug
                        // 就是这么来的，见 `clampedCustomHeight`。
                        customTerminalHeight = TerminalPanelSizing.clampedCustomHeight(
                            heightAtDragStart - value.translation.height
                        )
                    }
                    .onEnded { _ in isDraggingHeight = false }
            )
    }

    /// 拖柄的提示：把「现在能看多少行」直接写出来。
    ///
    /// 用户抱怨的从来不是"面板 xx pt 太矮"，而是"看不到两行输出"。把行数摆出来，
    /// 就不必再靠猜这个手柄该往上拖多少。
    private func resizeHandleHelp(availableHeight: CGFloat) -> String {
        let height = resolvedTerminalHeight(availableHeight: availableHeight)
        let rows = Int(TerminalPanelSizing.visibleRows(
            height: height,
            fontSize: sessions.activeSession.fontSize
        ))
        let mode = customTerminalHeight > 0 ? "固定高度" : "自适应"
        return "拖动调整高度（当前 \(Int(height))pt ≈ \(rows) 行，\(mode)）"
             + " · 双击折叠/展开（⌘J） · 右键恢复自适应"
    }

    #if DEBUG
    /// 打开设置窗口。
    ///
    /// Settings 是独立 Scene，SwiftUI 没给程序化入口；可用的 selector 名随系统版本变过
    /// （macOS 14 起 `showSettingsWindow:`，更早叫 `showPreferencesWindow:`），
    /// 所以两个都试一遍，命中即返回。
    static func showSettingsWindow() {
        for name in ["showSettingsWindow:", "showPreferencesWindow:"] {
            if NSApp.sendAction(Selector(name), to: nil, from: nil) { return }
        }
    }

    /// 设置窗口是不是真的起来了（selector 命中但窗口被吞掉时也要能察觉）。
    static func settingsWindowIsVisible() -> Bool {
        NSApp.windows.contains { win in
            guard win.isVisible, !(win is NSPanel) else { return false }
            let title = win.title
            return title.contains("Settings") || title.contains("设置")
        }
    }

    /// `--demo-transcript` 用的示例回复：覆盖标题 / 段落 / 有序列表 /
    /// 单行代码块（带「运行」）/ 多行代码块（只有复制与插入）/ 行内 code /
    /// 路径 / URL。改排版时先看这一屏。
    static let demoTranscript = """
    ### 结论

    切换成本都在**鼠标**上：`TerminalTabBar.swift` 里只有 `onTapGesture`。

    ### 改法

    1. 菜单加 ⌘1…⌘9，落到 `sessions.activateTab(at:)`
    2. ⇧⌘[ / ⇧⌘] 循环切换
    3. ⌘W 只关 SSH 标签

    ```bash
    git status --short
    ```

    ```swift
    Button("标签 1") { sessions.activateTab(at: 0) }
    ```

    SwiftTerm 只在**带 ⌘ 的键**上问宿主菜单（`MacTerminalView.swift:2055`），
    所以 ⌃Tab 走不通，见 https://github.com/Gcsimple/cogniterm 。
    """
    #endif

    /// 对话里代码块「运行」的落点。
    ///
    /// 与审批卡「在终端运行」共用同一条路径：注入**活跃会话**（本地或 SSH），
    /// 拿到收敛后的输出再回喂 agent。区别只在前置校验——代码块的「运行」
    /// 在视图层已经过 `RiskEvaluator`，高风险命令还会展开一次确认条，
    /// 所以这里不再弹审批卡（否则同一个决定要确认两遍）。
    private func runCommandFromMessage(_ command: String) {
        sessions.runCommandCaptured(command) { output in
            self.feedTerminalOutputBackToAgent(command: command, output: output)
        }
    }

    /// 「在终端运行」/ MCP 迟到输出收敛后，把终端输出作为新的 prompt 回喂给 agent。
    ///
    /// 语义上这是一条**新的用户消息**（不是工具结果）——两条来路：
    ///   ① 审批卡「在终端运行」：dsh 那边已 reject 工具调用，agent 需要从
    ///      「用户提供了命令的真实输出」这个事实继续；
    ///   ② MCP run_in_terminal 超过 55s 窗口才收敛：agent 已收到"仍在执行"
    ///      提示，这里补送完整输出。
    /// 措辞保持中立（不强调"没有让你直接执行"），两条路都说得通。
    private func feedTerminalOutputBackToAgent(command: String, output: String) {
        // 统一交给 SidecarService：单飞/排队 + 幂等键（命令 + 输出 hash）。
        // 同一段回喂可能从审批卡与 MCP 迟到输出两条通道各来一次，重复只记一条系统消息。
        sidecar.sendTerminalFeedback(command: command, output: output)
    }

    // MARK: - 操作

    /// 应用侧栏里的工作区路径。
    ///
    /// 真的换目录且 agent 已连接时**先确认**：切换会用新 cwd 重建会话，
    /// 正在生成的回复会中断。其余调用方（「按当前工作区重新连接」、
    /// 演示模式）路径没变，直接走重建，不该被一个确认框拦一下。
    private func applyWorkspace() {
        let standardized = URL(fileURLWithPath: workspacePath).standardizedFileURL.path
        let previous = sidecar.workspaceRoot.path
        let changed = SidecarService.canonicalPath(previous)
            != SidecarService.canonicalPath(standardized)
        guard changed, case .ready = sidecar.status, !sidecar.isDemoMode else {
            commitWorkspaceSwitch(to: standardized, reconnect: true)
            return
        }
        // 只改视图里的待选路径，不碰 sidecar / conversation / 终端：
        // 用户取消时这三个必须保持原样。
        workspacePath = standardized
        pendingWorkspaceSwitch = PendingWorkspaceSwitch(target: standardized, previous: previous)
    }

    /// 真正落盘并重建会话。确认之后才走到这里。
    private func commitWorkspaceSwitch(to standardized: String, reconnect: Bool) {
        workspacePath = standardized
        sidecar.workspaceRoot = URL(fileURLWithPath: standardized)
        conversation.workspaceRoot = standardized
        // 不再重启 shell：切工作区不该把正在跑的构建/ssh 一起干掉。
        // 终端只记住新目录，由「更多」里的同步按钮决定何时注入 cd。
        terminal.workspaceChanged(to: URL(fileURLWithPath: standardized))
        // 已连接时切换工作区需要用新 cwd 重建会话。走 reconnect：它会把重建窗口
        // 内到达的消息排进队列（而不是撞上 stopped 丢掉）。
        if reconnect, case .ready = sidecar.status {
            Task { await sidecar.reconnect() }
        }
    }

    /// 取消切换：只还原侧栏显示的路径（其余状态从未被改过）。
    private func cancelWorkspaceSwitch() {
        guard let pending = pendingWorkspaceSwitch else { return }
        workspacePath = pending.previous
        pendingWorkspaceSwitch = nil
    }

    /// 确认框里给用户看的目录名：完整路径在标题栏副标题里已经有，这里只要名字。
    private func workspaceDisplayName(_ path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// 引导页选完工作区后落盘。
    ///
    /// 引导页本身就是一次显式确认，这里不再叠一层对话框；只有「真的换了目录 +
    /// 真实连接」才重建（否则点一下「稍后设置」就把当前会话断掉，或把演示连接
    /// 变成 needsKey）。
    private func applyOnboardingWorkspace(restart: Bool) {
        let standardized = URL(fileURLWithPath: workspacePath).standardizedFileURL.path
        let changed = SidecarService.canonicalPath(sidecar.workspaceRoot.path)
            != SidecarService.canonicalPath(standardized)
        commitWorkspaceSwitch(to: standardized,
                              reconnect: restart && changed && !sidecar.isDemoMode)
    }

    private func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            workspacePath = url.path
            applyWorkspace()
        }
    }

    /// 选择 dsh 会话 JSONL → SessionReducer 归约 → 弹窗回放（富内容真相源仍是 JSONL）。
    private func chooseAndReplayJSONL() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.title = "选择 dsh 会话 JSONL 轨迹"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let events = try JSONLFile.readAll(at: url)
            let state = SessionReducer.reduceAll(events: events)
            let kinds = Dictionary(grouping: events.map(\.kind), by: { $0 })
                .map { "\($0.key ?? "unknown"):\($0.value.count)" }
                .sorted()
                .joined(separator: "，")
            conversation.appendSystem("JSONL 读取成功：\(events.count) 条事件（\(kinds)）")
            replay = ReplayItem(state: state, title: url.lastPathComponent)
        } catch {
            conversation.appendSystem("JSONL 读取失败：\(error)")
        }
    }

    private func loadRules() {
        let descriptor = FetchDescriptor<ApprovalRuleRecord>()
        let records = (try? modelContext.fetch(descriptor)) ?? []
        // 只喂启用的规则：设置页里「停用」的规则必须立刻不再自动放行，
        // 而这里每次启动都会重建成同一条判定链（RuleSet 只认启用项）。
        conversation.ruleSet = RuleSet(rules: records.filter(\.isEnabled).map(\.asPolicyRule))
    }

    /// 设置（审批模式 / 沙箱 / 遥测 / 默认模型）从 SwiftData 加载并应用到 sidecar 与审批桥。
    private func loadSettings() {
        let stored = (try? modelContext.fetch(FetchDescriptor<AppSettings>()))?.first
        let settings = SidecarService.Settings(
            policyMode: stored?.policyMode ?? .strict,
            sandboxMode: stored?.sandboxMode ?? .workspaceWrite,
            telemetryEnabled: stored?.telemetryEnabled ?? false,
            // 漏传会让 settings.defaultModel 恒为默认档，DSH_COGNITERM_PROVIDER /
            // DSH_COGNITERM_MODEL 与设置页里选的值不一致——而 sidecar 每次 start
            // 都读它，静默用错模型（或指向不存在的 provider 导致会话起不来）。
            defaultModel: stored?.modelSelection ?? .deepSeekDefault
        )
        sidecar.update(settings: settings)
    }

    private func rememberRule(_ rule: PolicyEngine.ApprovalRule) {
        modelContext.insert(ApprovalRuleRecord(rule))
        try? modelContext.save()
        loadRules()
    }
}

/// 新建 / 编辑 SSH 会话的表单请求。
///
/// `prefill == nil` = 新建；非 nil = 从失败面板「编辑目标」进来，表单预填目标
/// 并在连接成功后关掉那条失败会话。用一个 `Identifiable` item 承载两种情况，
/// 是为了让同一时刻只有一个表单实例（两个 `sheet` 修饰符在 macOS 上会互相抢）。
private struct SSHSheetRequest: Identifiable {
    let id = UUID()
    let prefill: TerminalSession?
}

/// 待确认的工作区切换。
///
/// 同时记住切换前的路径：取消时要把侧栏显示的路径还原回去——确认前
/// 只改了这一个视图状态，sidecar / 对话 / 终端都还没被碰过。
private struct PendingWorkspaceSwitch: Identifiable {
    let id = UUID()
    /// 目标目录（已标准化）。
    let target: String
    /// 切换前的已应用目录。
    let previous: String
}
