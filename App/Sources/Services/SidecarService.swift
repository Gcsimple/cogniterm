import Foundation
import Combine
import CryptoKit
import AcpClient
import Persistence
import SessionLogReader

/// 一条排队等待发送的 prompt。
struct QueuedPrompt {
    let id = UUID()
    let text: String
}

/// 有界 FIFO prompt 队列。
///
/// 只负责**顺序与容量**；什么时候发送由 SidecarService 的泵决定——这样容量、
/// 顺序这些纯逻辑可以单测，不需要拉起 node/dsh。
struct PromptQueue {
    private(set) var items: [QueuedPrompt] = []
    let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
    }

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }
    var isFull: Bool { items.count >= capacity }

    /// 入队；队列满时返回 false（调用方负责告诉用户"这条没发出"）。
    mutating func enqueue(_ item: QueuedPrompt) -> Bool {
        guard !isFull else { return false }
        items.append(item)
        return true
    }

    mutating func dequeue() -> QueuedPrompt? {
        guard !items.isEmpty else { return nil }
        return items.removeFirst()
    }

    mutating func removeAll() {
        items.removeAll()
    }
}

/// Sidecar 生命周期与 ACP 连接的 App 层服务。
/// 真实模式：sandbox-exec(sidecar.sb) + node + dsh lib/bin.js --profile acp（--patch 关日志）。
/// 演示模式：LoopbackTransport + DemoPeer，无 runtime/API Key 也能走完整 UI/协议链路。
@MainActor
final class SidecarService: ObservableObject {
    /// 设置场景与主窗口共享同一实例（Settings 是独立 Scene）。
    static let shared = SidecarService()

    enum Status: Equatable {
        case stopped
        case starting
        /// 连接断开后正在自动重连（同一个 sidecar 连接的重建，不是首次启动）。
        /// 必须与 starting 分开：界面要能说清「不是第一次启动，是掉线后正在恢复」，
        /// 而且这段时间绝不能显示「已连接」。
        case restarting
        case ready
        case needsKey
        case failed(String)

        var label: String {
            switch self {
            case .stopped: return "未连接"
            case .starting: return "启动中…"
            case .restarting: return "正在重新连接…"
            case .ready: return "已连接"
            case .needsKey: return "需要配置模型（首次使用）"
            case .failed(let reason): return "连接失败：\(reason)"
            }
        }
    }

    /// 需要重连才生效的设置快照（对应 SwiftData AppSettings 行）。
    struct Settings: Equatable {
        var policyMode: PolicyMode = .strict
        var sandboxMode: SandboxMode = .workspaceWrite
        var telemetryEnabled: Bool = false
        /// 新会话的启动缺省模型（provider 路由 + 模型 id）。
        ///
        /// 旧版这里只有 `AgentModel`——等于把 provider 硬编码成 deepseek-official，
        /// 挂上自定义端点之后就无法让会话默认跑在本地模型上，也无法在没有
        /// DeepSeek Key 的机器上使用。
        var defaultModel: DefaultModelSelection = .deepSeekDefault
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var serverInfo: String = "未连接"
    @Published private(set) var sessionID: String?
    /// 当前会话的配置项（dsh 0.2 广告模型 / 推理强度）。
    ///
    /// 状态由三个来源整体替换，从不做增量合并：
    ///   session/new 的响应 → resume 的响应 → `config_option_update` 通知
    /// 也从不本地"猜"：切换成功与否以服务端返回的整份状态为准。
    @Published private(set) var configOptions: [SessionConfigOption] = []
    /// 首次使用且默认模型没有可用凭据 / 端点时置真，驱动 Onboarding 弹窗。
    @Published var needsOnboarding: Bool = false
    /// 当前连接是否指向演示对端（LoopbackTransport + DemoPeer）。
    ///
    /// 界面据此常驻「演示」标识：演示回复看起来和真实模型一样，不标出来
    /// 用户会以为 agent 真的连上了模型（实际没有终端工具、也不发网络请求）。
    @Published private(set) var isDemoMode: Bool = false
    @Published var diagnostics: [String] = []
    /// 当前生效设置（start 时读）；改动后需重连才作用于 sidecar。
    @Published private(set) var settings: Settings = Settings()

    // MARK: - prompt 单飞与排队
    //
    // 同一会话只允许一个在飞 prompt（dsh 的 session/prompt 是串行语义，并发发送
    // 会让流式消息交错、轮次边界不可辨）。后续请求进有界队列，按到达顺序发送。

    /// 队列上限。超过就明确拒绝（而不是无限吞下去）：用户至少要能看见"没发出去"。
    nonisolated static let promptQueueLimit = 8

    /// prompt 的宽松超时（秒）。长任务（跑测试 / 构建）本来就要几分钟，
    /// 超时只用来兜住"连接假死"——触发时发 `session/cancel` 收回这一轮，
    /// 把槽位让给队列，而不是让整个会话永远卡在 isWorking。
    var promptTimeout: TimeInterval = 600

    @Published private(set) var promptQueue = PromptQueue(capacity: SidecarService.promptQueueLimit)

    var queuedPromptCount: Int { promptQueue.count }

    /// 是否有 prompt 正在飞（单飞判定）。
    var isPromptInFlight: Bool { activePrompt != nil }

    private var promptTask: Task<Void, Never>?
    private var activePrompt: QueuedPrompt?
    /// 连接代次。stop()/重连时自增；在飞任务只在自己那一代里改状态，
    /// 避免旧连接的迟到结果覆盖新连接。
    private var promptGeneration = 0
    /// 这条连接是否成功建立过会话（用于区分「首次启动」与「掉线恢复」）。
    private var hasEstablishedSession = false
    /// 用户/界面主动发起的重建（reconnect）：这段时间到达的 prompt 也排队，
    /// 而不是撞上 .stopped 直接报错。
    private var isReconnecting = false
    /// 最近回喂过的终端输出指纹（有界 FIFO），用于去重。
    private var terminalFeedbackKeys: [String] = []
    nonisolated static let terminalFeedbackKeyLimit = 32

    /// 当前是否接受新 prompt：就绪直接发；启动/重连窗口排队；未配置或失败明确拒绝。
    var acceptsPrompt: Bool {
        switch status {
        case .ready, .starting, .restarting:
            return true
        case .stopped:
            return isReconnecting
        case .needsKey, .failed:
            return false
        }
    }

    /// supervisor 状态 → 界面状态的**全量**映射（纯函数，可测）。
    ///
    /// 关键约束：`running` 只代表「进程起来了」，不代表「会话接上了」。旧实现
    /// 直接沿用 `.ready`，于是崩溃重启后界面仍显示已连接，用户发消息必然失败。
    /// 这里 running 在握手完成前一律映射成 starting/restarting，由 establish()
    /// 在 initialize + resume/new 成功之后显式置 ready。
    ///
    /// `hasSession` = 重启前是否已有会话（决定显示「启动中」还是「重连中」）。
    nonisolated static func uiStatus(for state: SidecarState, hasSession: Bool) -> Status {
        switch state {
        case .idle, .stopped:
            return .stopped
        case .starting:
            return .starting
        case .restarting:
            return .restarting
        case .running:
            return hasSession ? .restarting : .starting
        case .failed:
            return .failed("agent 后台进程反复退出，已停止重试")
        }
    }

    /// 在 start 前由界面注入。
    weak var conversation: ConversationModel?

    let broker = PermissionBroker()

    private(set) var client: DshAcpClient?
    private var supervisor: SidecarSupervisor?
    private var notificationTask: Task<Void, Never>?
    /// 演示对端必须被强引用：LoopbackTransport.responder 只 weak 捕获 DemoPeer，
    /// 临时对象会在 `_ =` 处立即释放，之后所有请求静默无应答（writeLine 直接 return）。
    private var demoPeer: DemoPeer?
    private let keychain = KeychainService()

    /// 注册给每个会话的终端 MCP server 条目（session/new 与 session/resume 都挂）。
    ///
    /// 真模式：SidecarService.start() 里先启动 TerminalMCPServer 再握手——
    /// dsh 的 `failOnStartupError: true` 会在会话创建时连不上 server 就整体失败，
    /// 所以启动失败时这里必须是 nil（agent 退化为没有 run_in_terminal 工具），
    /// 绝不能拿一个死端点去注册。
    /// 演示模式：恒 nil（DemoPeer 不挂 MCP）。
    private var terminalMCPServers: [McpServerConfig]?

    /// 当前工作区根目录（sidecar 的 WORKSPACE_ROOT / 会话 cwd 都取它）。
    ///
    /// 2026-10-17 改：默认值从「整个 $HOME」改为 `~/CogniTerm`。原默认值的实证
    /// 故障：5 个会话里用户问「当前目录有什么文件夹」全部失败——dsh 的 glob 用
    /// `--no-ignore --hidden`（dsh-tool-fs-search/lib/index.js:589）**全量遍历**
    /// 工作区，扫整个 home 既撞 macOS TCC（`~/Library/Containers/*` 直接
    /// `Operation not permitted (os error 1)`）又必然 30s 超时，4 次以用户手动
    /// 中止会话收场。默认一个「够小、归 App 管、用户可见」的目录，agent 的
    /// 默认视野才可用；要看别处由用户显式选（NSOpenPanel 自带 TCC 授权链）。
    ///
    /// 不能写成 `= Self.defaultWorkspaceURL()`：存储属性初始化器里不能引用
    /// 协变的 Self（编译错 covariant 'Self'）。逻辑放 WorkspacePaths，这里转发。
    var workspaceRoot: URL = WorkspacePaths.defaultWorkspaceURL()

    /// 默认工作区（转发 WorkspacePaths，测试与 MainSplitView 共用）。
    nonisolated static func defaultWorkspaceURL() -> URL {
        WorkspacePaths.defaultWorkspaceURL()
    }

    // MARK: - runtime 布局
    //
    // 发布形态：node + dsh 随 App 内置在 Contents/Resources/runtime（构建期 vendor），
    // 用户零安装。开发/调试态可回退到 Application Support/CogniTerm/runtime。

    private var applicationSupportDirectory: URL {
        (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
    }

    private var installedRuntimeDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("CogniTerm/runtime", isDirectory: true)
    }

    /// dsh 用户态 HOME（profiles / 日志 / session JSONL），首启时由 dsh 自行初始化。
    private var dshHomeDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("CogniTerm/dsh-home", isDirectory: true)
    }

    private func isRuntimeUsable(_ dir: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: dir.appendingPathComponent("node-darwin-arm64/bin/node").path)
        && FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js").path)
    }

    private var bundledRuntimeDirectory: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let dir = resources.appendingPathComponent("runtime", isDirectory: true)
        return isRuntimeUsable(dir) ? dir : nil
    }

    /// 当前实际使用的 runtime（内置优先）。
    private var runtimeDirectory: URL {
        bundledRuntimeDirectory ?? installedRuntimeDirectory
    }

    var isRuntimeAvailable: Bool {
        isRuntimeUsable(runtimeDirectory)
    }

    var hasAPIKey: Bool {
        guard let key = keychain.read() else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 能否拉起 sidecar —— 看的是**默认 provider 有没有可用凭据**。
    ///
    /// 旧版只认 DeepSeek Key，于是「全部跑本地模型」的部署被卡在 onboarding：
    /// 明明配好了本地端点，App 仍一直提示「需要 API Key」，怎么点都起不来。
    /// 现在按默认模型落在哪个 provider 分流：
    /// - 内置 DeepSeek → 必须有 Key；
    /// - 自定义端点 → 该端点要在清单里且可用（凭据缺失时 pi-ai 用占位值，不算阻碍）。
    ///
    /// 仍然 fail-closed：默认 provider 找不到对应端点就拒绝启动，而不是默默
    /// 回落到 DeepSeek 让用户以为在用本地模型。
    var canStart: Bool {
        let provider = settings.defaultModel.providerID
        if provider == DefaultModelSelection.deepSeekProvider { return hasAPIKey }
        return ModelEndpointStore.load().usableEndpoints.contains {
            ModelEndpoint.normalizedRouteID($0.id) == provider
        }
    }

    private var nodeURL: URL {
        runtimeDirectory.appendingPathComponent("node-darwin-arm64/bin/node")
    }

    /// dsh CLI 入口。
    private var cliURL: URL {
        runtimeDirectory.appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js")
    }

    /// 收编 dsh 为 agentic core 的覆盖层（App/Resources/patches/cogniterm-core.patch.yml）。
    ///
    /// dsh 的 profile 是「声明式插件树」：$DSH_HOME/profiles/<name> 里 bundles 逐层合成，
    /// 再叠 profile 自己的 cordis.patch.yml，最后叠命令行 --patch。我们把收编策略放在
    /// 这一层而不是改 $DSH_HOME——用户改不动默认策略，且 dsh 升级时基线自动跟随。
    ///
    /// 实证：macOS 上 `--profile acp --patch <本文件> --dump-config` 合成成功，
    /// 插件启用数 84 → 72（关掉 web / subagent / workflow / session-log 上报），
    /// agent-loop、tools、sandbox、approval、permission、skill 等核心能力零误伤。
    private var corePatchURL: URL? {
        Self.patchURL(named: Self.corePatchFileName)
    }

    /// 隐私补丁（关闭随模型请求上报的会话日志）。与 corePatch 的 session-log
    /// 禁用重复，属双保险：corePatch 因故缺失时这一层仍兜底。
    private var noTelemetryPatchURL: URL? {
        Self.patchURL(named: "no-telemetry.yml")
    }

    /// 用户自定义模型端点的覆盖层文件名。
    ///
    /// 由 App 在每次 `start()` 前依据 `model-endpoints.json` 重新生成，落在
    /// Application Support（外层沙箱对 `HOME_DIR` 放行只读、对 `APP_SUPPORT_COGNITERM`
    /// 额外放行写，所以 dsh 读得到）。
    ///
    /// 为什么生成文件而不是塞进包内 patch：端点是用户配置，包内资源只读且随版本走。
    /// 为什么不是环境变量 + `!!js`：`providers` 是嵌套字典 + 模型数组，拼 JS 表达式
    /// 既不好读也不好排错；生成的文件还能用 `--dump-config` 直接核对合成结果。
    nonisolated static let providerPatchFileName = "user-providers.patch.yml"

    private var providerPatchURL: URL {
        applicationSupportDirectory
            .appendingPathComponent("CogniTerm", isDirectory: true)
            .appendingPathComponent(Self.providerPatchFileName)
    }

    /// 把渲染好的覆盖层写盘。失败只记诊断、不阻断启动——自定义模型是增强，
    /// 不该让 App 起不来（与「core patch 缺失必须 fail-closed」是两件事）。
    private func writeProviderPatch(_ yaml: String) throws {
        let url = providerPatchURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try yaml.write(to: url, atomically: true, encoding: .utf8)
    }

    /// 收编覆盖层的资源文件名。**必须写全名**，含 `.patch` 段。
    ///
    /// `nonisolated`：`SidecarService` 整体是 `@MainActor`，但这个常量与下面的
    /// 纯函数都不碰实例状态，测试要在非 MainActor 上下文里直接断言。
    nonisolated static let corePatchFileName = "cogniterm-core.patch.yml"

    /// 在给定 Resources 目录里按**完整文件名**解析资源。
    ///
    /// ⚠️ 不要用 `Bundle.url(forResource:withExtension:)`：它把**最后一个 `.` 之后**
    ///    当成扩展名。文件名是 `cogniterm-core.patch.yml` 时，它会去找
    ///    `cogniterm-core.patch` + 扩展名 `yml` → **永远 nil**；而同目录的
    ///    `no-telemetry.yml` 正常命中。2026-10-16 的真实事故就是这么来的：
    ///    App 一直以「未找到 core patch」的降级路径启动，收编策略（身份提示词、
    ///    审批/沙箱语义对齐、能力裁剪、模型绑定）**全部静默失效**——而 bundle 里
    ///    文件确实存在，任何"文件在不在"的构建期检查都查不出来。
    ///    实测：`Bundle.url(forResource:"cogniterm-core", withExtension:"yml")` → nil。
    ///
    /// 抽成 `(name, resources)` 纯函数是为了可测：测试可从 app bundle 反推
    /// Resources 目录直接断言，不必依赖运行时 `Bundle.main`。
    nonisolated static func patchURL(named fileName: String, in resources: URL) -> URL? {
        let url = resources.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 打包后的 yml 落在 Contents/Resources 根（patches 是普通 group，非 folder
    /// reference，Xcode 会把子目录内容平铺）。
    nonisolated private static func patchURL(named fileName: String) -> URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        return patchURL(named: fileName, in: resources)
    }

    // MARK: - 零配置启动

    /// App 首启入口：dsh 首启自行初始化 profile；凭据齐备直连，否则弹一次 Onboarding。
    /// 用户选过「稍后设置」就不再自动弹（主界面保留「打开配置引导」入口）。
    func bootstrap() async {
        let fm = FileManager.default
        try? fm.createDirectory(at: dshHomeDirectory, withIntermediateDirectories: true)
        if canStart {
            await start()
        } else {
            status = .needsKey
            // 「稍后设置」过就不再每次启动都弹：用户已经看过引导，主界面留了入口。
            needsOnboarding = !isOnboardingDeferred
        }
    }

    /// Onboarding 保存 Key 后立即连接。
    ///
    /// 返回是否连上；**不自行关闭引导**——连接失败时调用方要把错误留在引导页里，
    /// 直接关掉的话用户只看到侧栏一行「连接失败」，不知道是 Key 的问题还是环境的问题。
    @discardableResult
    func saveKeyAndConnect(_ key: String) async -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            try keychain.save(trimmed)
        } catch {
            status = .failed("无法保存 API Key：\(error)")
            return false
        }
        // 重新打开引导改 Key 时旧连接还在：先停再起，否则 start() 的 isBusy 会直接返回，
        // 用户看到的仍是旧凭据建立的连接。
        await reconnect()
        guard case .ready = status else { return false }
        completeOnboarding()
        return true
    }

    func enterDemo() async {
        await startDemo()
        guard case .ready = status else { return }
        // 演示也是「已经做过选择」：记成稍后设置，避免下次启动又自动弹引导。
        deferOnboarding()
    }

    // MARK: - 引导的关闭与恢复

    /// 用户主动「稍后设置」/关闭引导后记住，下次启动不再自动弹（主界面仍有入口）。
    private static let onboardingDeferredKey = "cogniterm.onboarding.deferred"

    var isOnboardingDeferred: Bool {
        UserDefaults.standard.bool(forKey: Self.onboardingDeferredKey)
    }

    /// 关闭引导但不配置：保留连接状态，主界面显示「打开配置引导」入口。
    func deferOnboarding() {
        UserDefaults.standard.set(true, forKey: Self.onboardingDeferredKey)
        needsOnboarding = false
    }

    /// 完成一次真实配置（DeepSeek Key / 自定义端点）：清掉「稍后设置」标记。
    func completeOnboarding() {
        UserDefaults.standard.set(false, forKey: Self.onboardingDeferredKey)
        needsOnboarding = false
    }

    /// 引导里选出的默认模型要立即成为启动缺省值（下次 start 读 settings）。
    func setDefaultModel(_ selection: DefaultModelSelection) {
        var copy = settings
        copy.defaultModel = selection
        update(settings: copy)
    }

    /// 用当前设置重建连接（引导保存配置、或已连接时切换工作区后调用）。
    ///
    /// 标记 `isReconnecting`：重建窗口（stop 之后、ready 之前）到达的 prompt 会
    /// 进队列，而不是撞上 .stopped 被直接拒绝。
    func reconnect() async {
        isReconnecting = true
        await stop()
        await start()
        isReconnecting = false
        if !acceptsPrompt {
            // 重连失败：排队消息不能无声地留在一个起不来的连接上。
            discardQueuedPrompts(reason: "重连没有成功")
        }
    }

    /// 设置变更（审批模式 / sidecar 沙箱 / 遥测 / 默认模型）。立即生效的部分同步到 UI，
    /// 作用于 sidecar 的部分（沙箱、遥测、模型）在下次 start 时注入。
    func update(settings: Settings) {
        self.settings = settings
        conversation?.policyMode = settings.policyMode
    }

    /// 沙箱模式 → 外层 seatbelt profile 文件名。
    ///
    /// 两档墙对应两档信任（2026-10-17 定，根因见 sidecar-writable.sb 头注）：
    ///   - read-only：confined 档（`sidecar.sb`）——写仅限 WORKSPACE_ROOT 单根，
    ///     HOME 只读。内核级「基本不动」。
    ///   - workspace-write / 关闭沙箱：writable 档（`sidecar-writable.sb`）——
    ///     HOME 全量写 + 凭据墙 deny。dsh 内层才是细粒度策略的位置
    ///     （默认单根 + escalation 逐次审批），外层只兜底。
    ///
    /// 为什么 workspace-write 不能继续用 confined 档：dsh 内层支持逐次
    /// escalation（写工作区外路径 → 审批卡允许 → 本次放宽），而 confined 档的
    /// WORKSPACE_ROOT 是启动时静态注入的单根，跟不动内层决策——用户点了「允许」
    /// 照样被 sandbox-exec EPERM（审批赢了，内核墙没赢）。
    ///
    /// `nonisolated` 纯函数：测试要直接断言映射，不启动 sidecar。
    nonisolated static func sandboxProfileName(for mode: SandboxMode) -> String {
        switch mode {
        case .readOnly: return "sidecar.sb"
        case .workspaceWrite, .off: return "sidecar-writable.sb"
        }
    }

    /// 按当前沙箱模式取外层 profile；缺失即 fail-closed（绝不裸连）。
    ///
    /// 选哪个档位写进诊断——切换沙箱模式要重连才生效，用户需要能从诊断里
    /// 确认这次启动实际用的哪面墙。
    private func requireSandboxProfile() throws -> URL {
        let name = Self.sandboxProfileName(for: settings.sandboxMode)
        if let url = Self.patchURL(named: name,
                                   in: Bundle.main.resourceURL ?? Bundle.main.bundleURL) {
            diagnostics.append("[launcher] 外层沙箱 profile：\(name)（沙箱模式 \(settings.sandboxMode.rawValue)）")
            return url
        }
        diagnostics.append("[launcher] 缺少外层沙箱 profile：\(name)")
        struct ProfileMissing: Error {}
        throw ProfileMissing()
    }

    /// 收编覆盖层必须存在；缺失即视为部署不完整（fail-closed）。
    /// 与 requireSandboxProfile 同理：这两样都不是"可选项"，而是 App 行为的定义。
    private func requireCorePatch() throws -> URL {
        if let url = corePatchURL { return url }
        let expected = Bundle.main.resourceURL?
            .appendingPathComponent(Self.corePatchFileName).path ?? Self.corePatchFileName
        diagnostics.append("[launcher] 期望补丁：\(expected)")
        diagnostics.append("[launcher] 实际 Resources：\(Bundle.main.resourceURL?.path ?? "nil")")
        struct CorePatchMissing: Error {}
        throw CorePatchMissing()
    }

    // MARK: - 真实 runtime

    func start() async {
        guard !isBusy else { return }
        isDemoMode = false

        guard canStart else {
            status = .needsKey
            needsOnboarding = true
            diagnostics.append(
                "[launcher] 拒绝启动：默认模型 provider=\(settings.defaultModel.providerID) "
                + "缺少可用凭据（内置 DeepSeek 需要 Key；自定义端点需要在「模型端点」里可用）"
            )
            return
        }

        guard FileManager.default.isExecutableFile(atPath: nodeURL.path),
              FileManager.default.fileExists(atPath: cliURL.path) else {
            status = .failed("内置运行环境缺失，请重新安装完整版本的 CogniTerm")
            diagnostics.append("[launcher] 期望 Node：\(nodeURL.path)")
            diagnostics.append("[launcher] 期望 CLI：\(cliURL.path)")
            return
        }

        if let conversation {
            await broker.setAnswerer(conversation.makeAnswerer())
            // fs/read_text_file：workspace 边界 + 1MB 上限（fail-closed）。
            let root = workspaceRoot.standardizedFileURL.path
            await broker.setFileSystemReader { path, line, limit in
                try WorkspaceFileReader(workspaceRoot: root).read(path: path, line: line, limit: limit)
            }
        }

        // 终端 MCP server：agent 的 run_in_terminal 工具经它注入我们的 PTY。
        // 必须**先于**下面的握手（session/new）启动——dsh 对客户端提供的
        // mcpServers 用 failOnStartupError: true，会话创建时连不上就整体失败。
        // 启动失败不阻断 sidecar：agent 退化为没有终端工具（诊断里记一笔）。
        do {
            try await TerminalMCPServer.shared.start()
            terminalMCPServers = TerminalMCPServer.shared.serverConfig.map { [$0] }
            diagnostics.append("[launcher] 终端 MCP server：\(TerminalMCPServer.shared.endpointDescription)")
        } catch {
            terminalMCPServers = nil
            diagnostics.append("[launcher] 终端 MCP server 启动失败，agent 将没有 run_in_terminal 工具：\(error)")
        }

        // 外层 seatbelt 粗墙（网络白名单 / ~/.ssh / Keychain 拒绝）；
        // 描述文件缺失即 fail-closed，绝不裸连。
        let profile: URL
        do {
            profile = try requireSandboxProfile()
        } catch {
            status = .failed("安全沙箱配置文件缺失，已停止启动")
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        var arguments = [
            "-f", profile.path,
            "-D", "WORKSPACE_ROOT=\(workspaceRoot.standardizedFileURL.path)",
            "-D", "HOME_DIR=\(home)",
            "-D", "HOME_SSH=\(home)/.ssh",
            "-D", "HOME_GNUPG=\(home)/.gnupg",
            "-D", "HOME_KEYCHAINS=\(home)/Library/Keychains",
            // 凭据墙的完整字面路径（SBPL 双参 literal 在 macOS 27 会误匹配 $HOME 本身）。
            "-D", "AWS_CREDS=\(home)/.aws/credentials",
            "-D", "NETRC=\(home)/.netrc",
            // 写授权目录同样必须单参注入完整路径（双参 subpath 会误匹配 $HOME）。
            "-D", "NPM_CACHE_DIR=\(home)/.npm",
            "-D", "USER_CACHE_DIR=\(home)/.cache",
            "-D", "USER_LOGS_DIR=\(home)/Library/Logs",
            "-D", "APP_SUPPORT_COGNITERM=\(home)/Library/Application Support/CogniTerm",
            "-D", "RUNTIME_DIR=\(runtimeDirectory.path)",
            // App bundle 根。必须注入：dsh 的 `--patch` 文件在 Contents/Resources
            // **根**，不在 RUNTIME_DIR（…/Resources/runtime）之下。开发期 app 在
            // $HOME 内，被 HOME 读放行顺带覆盖所以无感；装到 /Applications 后
            // 没这条 sb 就放行不到它，sidecar 启动即崩（2026-10-16 实测）。
            "-D", "APP_BUNDLE=\(Bundle.main.bundleURL.path)",
            nodeURL.path, cliURL.path, "--profile", "acp",
        ]
        // agentic core 覆盖层：缺失即 fail-closed，绝不静默降级。
        // 它承载的不是「偏好」而是**语义**——身份与系统提示词、审批策略/沙箱模式
        // 的对齐、能力裁剪（web / subagent / workflow / 自带 bash）。
        // 丢了它 App 会以 raw dsh 的默认策略启动，与我们收编的设计不一致；
        // 而"能跑"会让人误以为一切正常（2026-10-16 的真实事故）。
        let corePatch: URL
        do {
            corePatch = try requireCorePatch()
        } catch {
            status = .failed("内置 agent 配置文件缺失，已停止启动")
            return
        }
        // 顺序有意义：--patch 按出现顺序叠加，后者覆盖前者。
        arguments += ["--patch", corePatch.path]
        // 遥测两层开关：会话日志插件（随模型请求上报轨迹）由补丁控制，
        // OTel 由 DSH_TELEMETRY_DISABLED 控制。默认两层都关；用户在设置里
        // 显式开启时，用 telemetry-on.yml 把 core 补丁关掉的插件重新打开，
        // 并且不注入那个环境变量。两个开关必须同时受界面那一个开关控制，
        // 否则会出现「界面说开了，实际只开了一半」。
        if settings.telemetryEnabled {
            if let patch = Self.patchURL(named: "telemetry-on.yml") {
                arguments += ["--patch", patch.path]
                diagnostics.append("[launcher] 遥测已按用户设置启用（OTel + 会话日志上报）")
            } else {
                diagnostics.append("[launcher] 警告：未找到包内 telemetry-on.yml，本次只放行 OTel，会话日志仍关闭")
            }
        } else {
            if let patch = noTelemetryPatchURL {
                arguments += ["--patch", patch.path]
            } else {
                diagnostics.append("[launcher] 警告：未找到包内 no-telemetry.yml，仅靠 DSH_TELEMETRY_DISABLED 兜底")
            }
        }

        // 自定义模型端点（本地 Qwen / 内网网关 / 任意 OpenAI 兼容端点）。
        //
        // dsh-base 把 `llm-pi-ai` 挂成休眠态（零路由），这里给出的 providers 会让
        // 路由注册出来；因为 dsh-acp 的 model 选项是**按 provider 分组列出全部模型**，
        // 所以挂上之后会话内的模型选择器会直接多出「本地 Qwen3.8-27B」这样的分组，
        // 不需要再去点重启。要改端点本身才需要重连。
        let customEndpoints = ModelEndpointStore.load().usableEndpoints
        if let yaml = ProviderPatch.render(endpoints: customEndpoints) {
            do {
                try writeProviderPatch(yaml)
                arguments += ["--patch", providerPatchURL.path]
                let names = customEndpoints.map(\.displayName).joined(separator: "、")
                diagnostics.append("[launcher] 已挂载 \(customEndpoints.count) 个自定义模型端点：\(names)")
            } catch {
                diagnostics.append("[launcher] 自定义模型端点覆盖层写入失败，本次仅用内置模型：\(error)")
            }
        }

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(runtimeDirectory.path)/node-darwin-arm64/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["DEEPSEEK_API_KEY"] = keychain.read() ?? ""
        // dsh 内层沙箱模式（dsh-sandbox-policy 读 DSH_PERMISSION_MODE：
        // read-only / workspace-write / danger-full-access）。
        environment["DSH_PERMISSION_MODE"] = settings.sandboxMode.dshPermissionMode
        // 模型：core patch 里 **两处** 都读这个变量——
        //   agent-default-model（别的入口的缺省值）
        //   acp（真正决定 CogniTerm 会话模型的落点；dsh-acp README:
        //        "Every session the server creates uses the provider and
        //         model configured here"）
        // 只绑 agent-default-model 是无效的：dsh-acp 不消费 agentDefaultModel。
        // 名字带 COGNITERM 前缀而非裸 DSH_MODEL，避免与用户自己 shell 里的
        // 同名变量互相干扰（我们只改子进程环境，但诊断日志会打印环境）。
        environment["DSH_COGNITERM_MODEL"] = settings.defaultModel.modelID
        // provider 同样走环境变量：core patch 的 `acp` 与 `agent-default-model`
        // 两处都读它。指向自定义端点时这里是该端点的路由名。
        environment["DSH_COGNITERM_PROVIDER"] = settings.defaultModel.providerID
        // 自定义端点的凭据：pi-ai 的 `apiKeyEnv` 是一个 credential ref，按请求解析，
        // 所以只要把同名变量注入子进程环境即可，不需要把 key 写进 patch。
        //
        // **这个变量必须始终有值**（实证 2026-10-19，headless 真跑）：
        // pi-ai 对 `openai-completions` 路由无条件要求凭据——变量缺失时请求直接失败
        // `PI_AI_ERROR: No API key for provider: <route>`，即使上游是根本不校验
        // Authorization 的本地 vLLM。所以界面留空的端点注入占位值（上游会忽略这个头），
        // 而不是跳过不注入。
        for endpoint in customEndpoints {
            let stored = endpoint.apiKeyAccount.flatMap { KeychainService(account: $0).read() }
            let key = (stored?.isEmpty == false) ? stored! : ModelEndpoint.placeholderAPIKey
            environment[endpoint.apiKeyEnvName] = key
        }
        stripProxyEnvironment(&environment)
        if settings.telemetryEnabled {
            environment.removeValue(forKey: "DSH_TELEMETRY_DISABLED")
        } else {
            environment["DSH_TELEMETRY_DISABLED"] = "1"
        }
        environment["NODE_NO_WARNINGS"] = "1"
        // dsh 用户态目录：profiles 补丁/会话记录全部落在 Application Support，随包只读。
        environment["DSH_HOME"] = dshHomeDirectory.path

        let config = SidecarConfig(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            currentDirectoryURL: workspaceRoot,
            // tool_call 关联缓存与 ConversationModel 共享同一实例：
            // 连接层在分帧路径同步记录，审批请求到达时命令文本必已入库。
            toolCallTracker: conversation?.toolCalls
        )

        let supervisor = SidecarSupervisor(config: config)
        supervisor.onStateChange = { [weak self, weak supervisor] state in
            Task { @MainActor in
                guard let self, let supervisor, self.supervisor === supervisor else { return }
                self.applySupervisorState(state)
            }
        }
        supervisor.onDiagnostic = { [weak self] line in
            Task { @MainActor in
                self?.diagnostics.append("[stderr] \(line)")
            }
        }
        supervisor.onCrash = { [weak self] count, _ in
            Task { @MainActor in
                self?.diagnostics.append("[supervisor] sidecar 第 \(count) 次崩溃，退避重启")
            }
        }
        // 首次启动与崩溃重启走**同一条**恢复路径：initialize → session/resume
        // （首次没有旧会话则 session/new）。旧实现只在 start() 里握手，重启回来的
        // 新 client 从未 initialize，SidecarService.client 还指着死连接。
        supervisor.onReady = { [weak self] client in
            guard let self else { return }
            try await self.establish(client)
        }
        self.supervisor = supervisor
        status = .starting

        do {
            _ = try await supervisor.start(serverHandler: broker)
        } catch {
            // establish 已经把具体原因写进 status；这里只兜底。
            if case .failed = status { return }
            status = .failed("agent 启动失败：\(error)")
        }
    }

    /// supervisor 的状态变化 → 界面状态。
    ///
    /// `.running` 不再直接等于「已连接」：进程起来但会话还没接上时必须显示
    /// 启动中/重连中（establish 成功后才置 ready）。`.failed` 保留 establish
    /// 写下的**具体**原因，不被通用的「反复退出」覆盖。
    private func applySupervisorState(_ state: SidecarState) {
        if state == .failed {
            if case .failed = status { return }
            status = Self.uiStatus(for: state, hasSession: sessionID != nil)
            diagnostics.append("[supervisor] 重试次数已用尽，停止自动重启")
            return
        }
        // 握手完成后再到的 .starting/.running 通知不能把 ready 打回启动中。
        if state == .running || state == .starting, status == .ready { return }
        status = Self.uiStatus(for: state, hasSession: sessionID != nil)
    }

    /// 连接失败时给用户看的「原因」与「下一步」。
    ///
    /// 失败原因里带着路径、包名、错误串，直接甩给用户等于让他读日志。这里把它
    /// 归纳成两句话：**发生了什么** + **可以做什么**。原始信息不丢，走「复制诊断」。
    struct FailureGuidance: Equatable {
        /// 一句话说清发生了什么（不含内部术语）。
        var reason: String
        /// 下一步动作建议（用户能执行的动作）。
        var nextStep: String
    }

    var failureGuidance: FailureGuidance? {
        guard case .failed(let detail) = status else { return nil }
        return Self.guidance(for: detail)
    }

    /// 纯函数：把失败详情翻成用户语言。可测、无副作用。
    nonisolated static func guidance(for detail: String) -> FailureGuidance {
        // 按「用户下一步该怎么办」分类，而不是按错误来源分类。
        if detail.contains("Key") || detail.contains("API Key") || detail.contains("凭据") {
            return FailureGuidance(
                reason: "模型凭据不可用。",
                nextStep: "打开配置引导，重新填写或测试你的模型连接。"
            )
        }
        if detail.contains("沙箱") || detail.contains("配置文件缺失") {
            return FailureGuidance(
                reason: "App 的内置配置文件缺失，安全隔离无法建立。",
                nextStep: "重新安装完整版本的 CogniTerm；复制诊断可查看缺失的文件名。"
            )
        }
        if detail.contains("运行环境缺失") || detail.contains("内置") {
            return FailureGuidance(
                reason: "App 内置的运行文件不完整。",
                nextStep: "重新安装完整版本的 CogniTerm，或复制诊断信息反馈问题。"
            )
        }
        if detail.contains("反复退出") || detail.contains("崩溃") {
            return FailureGuidance(
                reason: "agent 后台进程启动后立刻退出，已停止自动重试。",
                nextStep: "点「重试连接」；若仍然失败，复制诊断信息一起反馈。"
            )
        }
        if detail.contains("超时") || detail.contains("timeout") {
            return FailureGuidance(
                reason: "连接 agent 超时。",
                nextStep: "确认网络可用后点「重试连接」。"
            )
        }
        return FailureGuidance(
            reason: detail.isEmpty ? "连接 agent 失败。" : detail,
            nextStep: "点「重试连接」；若仍然失败，复制诊断信息一起反馈。"
        )
    }

    /// 「复制诊断」的内容：足够定位问题，又不含凭据。
    ///
    /// 明确不含 Keychain 里的 Key、环境变量值（代理那几条在 diagnostics 里
    /// 只记变量名与来源，不含其它密钥）。
    func diagnosticsReport() -> String {
        var lines: [String] = []
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "未知"
        lines.append("CogniTerm \(version) (\(build))")
        lines.append("状态：\(status.label)")
        lines.append("工作区：\(workspaceRoot.path)")
        lines.append("演示模式：\(isDemoMode ? "是" : "否")")
        if queuedPromptCount > 0 { lines.append("排队中的消息：\(queuedPromptCount) 条") }
        if isPromptInFlight { lines.append("有一轮消息正在处理") }
        if isOnboardingDeferred { lines.append("引导：已选择稍后设置") }
        lines.append("诊断：")
        if diagnostics.isEmpty {
            lines.append("（无）")
        } else {
            lines.append(contentsOf: diagnostics)
        }
        return lines.joined(separator: "\n")
    }

    /// 重试连接：失败态下的唯一动作，等价于 stop + start（必要时先补齐引导）。
    func retryConnection() async {
        if case .needsKey = status {
            needsOnboarding = true
            return
        }
        await reconnect()
    }

    // MARK: - 演示模式

    func startDemo() async {
        guard !isBusy else { return }
        // 演示对端不挂 MCP：终端工具依赖真实 sidecar + PTY，演示模式没有。
        terminalMCPServers = nil
        if let conversation {
            await broker.setAnswerer(conversation.makeAnswerer())
        }

        let transport = LoopbackTransport()
        demoPeer = DemoPeer(transport: transport)
        let demoClient = DshAcpClient(transport: transport, toolCallTracker: conversation?.toolCalls)

        // 演示连接与之前的真实会话无关：清掉恢复标记，否则 establish 会拿旧
        // sessionId 去 resume 一个演示对端（对端不认，界面还会显示旧会话号）。
        hasEstablishedSession = false
        sessionID = nil

        do {
            try await demoClient.start(serverHandler: broker)
            // 与真实连接走同一条 establish：演示也要 initialize + session/new，
            // 否则状态/选项集/通知订阅三种行为会在两条路径上慢慢分叉。
            isDemoMode = true
            try await establish(demoClient)
        } catch {
            isDemoMode = false
            status = .failed("演示模式启动失败：\(error)")
        }
    }

    func stop() async {
        // 在飞 prompt 属于这条连接：中止它，但排队消息在「主动重连」时保留
        // （重连完成后按原顺序继续），用户主动断开/切换时清空。
        let abortedInFlight = activePrompt != nil
        promptGeneration += 1
        promptTask?.cancel()
        promptTask = nil
        activePrompt = nil
        if abortedInFlight {
            // 被中止的这条不会自动重发（可能已经动过工具），要明确告诉用户。
            conversation?.appendSystem(isReconnecting
                ? "连接重建中：正在处理的那条消息已中止，重连完成后可以重新发送。"
                : "连接已断开：正在处理的那条消息已中止。")
        }
        if !isReconnecting {
            discardQueuedPrompts(reason: "连接已断开")
            terminalFeedbackKeys.removeAll()
        }
        conversation?.setWorking(false)
        notificationTask?.cancel()
        notificationTask = nil
        if let supervisor {
            await supervisor.gracefulShutdown()
            self.supervisor = nil
        } else {
            await client?.gracefulShutdown()
        }
        client = nil
        demoPeer = nil
        isDemoMode = false
        sessionID = nil
        hasEstablishedSession = false
        // 终端 MCP server **不随 stop 关闭**：它服务的是"App 生命周期内的所有
        // 会话"而不是单个 sidecar 连接。重新连接时 start() 幂等复用同一监听
        // （端点不变，session/new 重新注册即可）。进程退出时监听自然消亡。
        terminalMCPServers = nil
        // 选项集是**会话态**，跟着会话一起消失：留着会让人以为切了还在。
        configOptions = []
        serverInfo = "未连接"
        status = .stopped
    }

    // MARK: - 会话配置项（configOptions）

    /// 按 id 取配置项（如 `SessionConfigID.model`）。
    func configOption(id: String) -> SessionConfigOption? {
        configOptions.first { $0.id == id }
    }

    /// 模型选择项：先按 category 找（UX 语义，ACP 推荐），再回落 id。
    var modelConfigOption: SessionConfigOption? {
        configOptions.first { $0.category == "model" } ?? configOption(id: SessionConfigID.model)
    }

    /// 实时切换一个配置项（`session/set_config_option`）。
    ///
    /// 改的是**当前会话后续轮次**的取值，不改启动参数、不触发重连——
    /// 与设置页的「默认模型」（`DSH_COGNITERM_MODEL`，下次 start 生效）是两件事。
    /// 成功后用服务端返回的整份状态替换本地状态；失败只记诊断，不乐观更新。
    func setConfigOption(id: String, value: String) async {
        guard let client, let sessionID else {
            conversation?.appendSystem("尚未建立会话，无法切换 \(id)")
            return
        }
        let option = configOption(id: id)
        do {
            let options = try await client.setConfigOption(sessionId: sessionID, configId: id, value: value)
            configOptions = options
            let applied = options.first { $0.id == id }
            conversation?.appendSystem(
                "会话\(option?.label ?? id)已切换为 \(applied?.currentLabel ?? value)（对后续轮次生效）")
        } catch {
            diagnostics.append("[set_config_option] id=\(id) value=\(value) → \(error)")
            conversation?.appendSystem("切换 \(option?.label ?? id) 失败：\(error)。可以换个选项，或重新连接后再试。")
        }
    }

    // MARK: - 会话控制

    /// 在同一 sidecar 连接上开**新会话**（不重连、不断传输）。
    ///
    /// 与 applyWorkspace() 的 stop+start 的区别：那个是「换工作区必须重建 sidecar」
    /// （sb 的 WORKSPACE_ROOT 与 dsh 内层 sandbox workspaceRoot 都是启动时定死的），
    /// 这个只是同一连接上新开 session——用户想「忘掉当前上下文重新聊」时用。
    /// 旧 UI 根本没有新会话入口，想重新开始只能断开再连接（顺带重读 Keychain、
    /// 重握手、重播种 profile），既慢又容易让人以为出了故障。
    func newSession() async {
        guard let client else {
            conversation?.appendSystem("尚未连接 agent，无法创建会话。请先重新连接。")
            return
        }
        do {
            let session = try await client.newSession(cwd: workspaceRoot, mcpServers: terminalMCPServers)
            guard let sid = session.sessionId else {
                throw AcpError.decode("session/new missing sessionId")
            }
            self.sessionID = sid
            applyConfigOptions(session.configOptions, reason: "session/new")
            conversation?.beginSession()
            // 排队消息属于旧会话语境，不能带进新会话（用户要的是"重新开始"）。
            discardQueuedPrompts(reason: "已开始新会话")
            terminalFeedbackKeys.removeAll()
            conversation?.appendSystem("已开始新会话（工作区 \(workspaceRoot.path)）")
        } catch {
            diagnostics.append("[newSession] \(error)")
            conversation?.appendSystem("创建会话失败：\(error)。请重新连接后再试。")
        }
    }

    /// 统一发送入口：把一条用户消息落进对话流并交给 agent。
    ///
    /// Composer、空会话示例任务、终端回喂共用这一条路径，避免各处各写一份
    /// 「appendUser → setWorking → prompt → handlePromptResult」而慢慢分叉。
    ///
    /// 语义（稳定性底座 A）：
    ///   - 同一会话**单飞**：已有在飞 prompt 时进有界队列，按到达顺序发送；
    ///   - 启动/重连窗口内到达的消息也排队，重连完成后自动发出（不直接抛错）；
    ///   - 未配置模型 / 连接失败 / 队列满：明确拒绝并说明原因（不静默吞掉）。
    @discardableResult
    func sendPrompt(_ text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if !acceptsPrompt {
            switch status {
            case .needsKey:
                conversation?.appendSystem("还没有可用的模型配置，消息没有发出。请先打开配置引导填入凭据或选择端点。")
            case .failed:
                conversation?.appendSystem("agent 连接失败，消息没有发出。请点「重试连接」后再发送。")
            default:
                conversation?.appendSystem("agent 还没连接，消息没有发出。请先完成配置或重新连接。")
            }
            return false
        }

        guard enqueue(trimmed) else { return false }
        conversation?.appendUser(trimmed)
        drainPromptQueue()
        return true
    }

    /// 终端输出回喂：与用户消息同一条发送路径（单飞 + 排队），并带幂等键。
    ///
    /// 幂等键 = SHA-256(命令 + 输出)。同一段回喂可能从两条通道各来一次
    /// （审批卡「在终端运行」的捕获回调 + MCP 迟到输出的收敛回调），
    /// 没有去重就会向 agent 重复发同一段上下文、对话流也重复记两条。
    /// 重复到达时只记**一条**系统消息，不再发 prompt。
    func sendTerminalFeedback(command: String, output: String) {
        let key = Self.terminalFeedbackKey(command: command, output: output)
        if terminalFeedbackKeys.contains(key) {
            conversation?.appendSystem("这段终端输出已经回传过（指纹 \(key.prefix(8))），本次没有重复发送。")
            return
        }
        guard acceptsPrompt else {
            conversation?.appendSystem("agent 未连接，终端输出没有回传给 agent（命令已在终端执行）。可以重新连接后再问。")
            return
        }
        let prompt = """
        以下命令已在你的终端里执行完毕：
        `\(command)`
        终端实际输出：
        ```
        \(output)
        ```
        请基于以上输出继续。
        """
        guard enqueue(prompt) else { return }
        rememberTerminalFeedback(key)
        conversation?.appendSystem("正在把终端输出回喂给 agent…")
        drainPromptQueue()
    }

    /// 终端回喂的幂等键（命令 + 输出的 SHA-256）。
    ///
    /// 用哈希而不是拼接原文：输出可能上万行，存原文既占内存又不好比较；
    /// 命令与输出之间插 0 字节分隔，避免 ("ab","c") 与 ("a","bc") 撞同一个键。
    nonisolated static func terminalFeedbackKey(command: String, output: String) -> String {
        var data = Data(command.utf8)
        data.append(0)
        data.append(contentsOf: output.utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 入队（不触发发送）。队列满时给用户明确回复并返回 false。
    private func enqueue(_ text: String) -> Bool {
        guard promptQueue.enqueue(QueuedPrompt(text: text)) else {
            conversation?.appendSystem(
                "排队已满（最多 \(Self.promptQueueLimit) 条），这条没有发出。等前面的消息完成后再试。")
            return false
        }
        return true
    }

    /// 队列泵：只在就绪、有会话、没有在飞 prompt 时取队首发送。
    ///
    /// 故意不 `await` 完整的 prompt：`sendPrompt` 要在入队后立刻返回，
    /// 用户才能继续输入下一条（它会进队列），而不是被上一轮锁住输入框。
    private func drainPromptQueue() {
        guard activePrompt == nil, promptTask == nil else { return }
        guard case .ready = status, let sessionID, let client else { return }
        guard let item = promptQueue.dequeue() else { return }

        activePrompt = item
        conversation?.setWorking(true)
        let generation = promptGeneration
        promptTask = Task { [weak self] in
            await self?.runPrompt(item, client: client, sessionID: sessionID, generation: generation)
        }
    }

    private func runPrompt(_ item: QueuedPrompt,
                           client: DshAcpClient,
                           sessionID: String,
                           generation: Int) async {
        do {
            let result = try await client.prompt(sessionId: sessionID, text: item.text, timeout: promptTimeout)
            guard generation == promptGeneration else { return }
            conversation?.handlePromptResult(result)
        } catch is CancellationError {
            // stop()/主动取消：不要往新会话里补一条旧轮次的失败消息。
            return
        } catch AcpError.timeout(let method) {
            guard generation == promptGeneration else { return }
            diagnostics.append("[prompt] \(method) 超时（\(Int(promptTimeout))s），发送 session/cancel")
            // 超时与 cancel 联动：本地先收回这一轮，再让服务端停下（stopReason=cancelled）。
            try? await client.cancel(sessionId: sessionID)
            conversation?.setWorking(false)
            conversation?.appendSystem(
                "这一轮超过 \(Self.durationText(promptTimeout)) 没有完成，已请求中断。"
                + "可以重新发送；若反复超时，先检查模型连接是否可用。")
        } catch let error as AcpError {
            guard generation == promptGeneration else { return }
            diagnostics.append("[prompt] \(error)")
            conversation?.setWorking(false)
            switch error {
            case .ended, .notStarted:
                // 崩溃/重连：排队的消息会等连接恢复后继续；这条已经飞出去的不自动重发，
                // 避免与可能已执行过的工具调用重复产生副作用。
                conversation?.appendSystem("连接中断，这条消息没有完成。重连完成后可以重新发送；队列里的其它消息会自动继续。")
            default:
                conversation?.appendSystem("发送失败：\(error)。可以重试；若一直失败，请重新连接或检查模型配置。")
            }
        } catch {
            guard generation == promptGeneration else { return }
            diagnostics.append("[prompt] \(error)")
            conversation?.setWorking(false)
            conversation?.appendSystem("发送失败：\(error)。可以重试；若一直失败，请重新连接或检查模型配置。")
        }
        finishPrompt(item, generation: generation)
    }

    /// 收尾一个在飞 prompt：清槽位，就绪则继续泵下一条，否则停下等待重连。
    private func finishPrompt(_ item: QueuedPrompt, generation: Int) {
        guard generation == promptGeneration else { return }
        if activePrompt?.id == item.id { activePrompt = nil }
        promptTask = nil
        guard case .ready = status else {
            conversation?.setWorking(false)
            return
        }
        if promptQueue.isEmpty {
            conversation?.setWorking(false)
        } else {
            drainPromptQueue()
        }
    }

    private func rememberTerminalFeedback(_ key: String) {
        terminalFeedbackKeys.append(key)
        if terminalFeedbackKeys.count > Self.terminalFeedbackKeyLimit {
            terminalFeedbackKeys.removeFirst(terminalFeedbackKeys.count - Self.terminalFeedbackKeyLimit)
        }
    }

    /// 清空排队（用户主动断开 / 重连失败 / 界面「清空排队」）。
    func discardQueuedPrompts(reason: String) {
        guard !promptQueue.isEmpty else { return }
        let count = promptQueue.count
        promptQueue.removeAll()
        conversation?.appendSystem("\(reason)：\(count) 条排队中的消息已取消（未发送）。")
    }

    /// Composer 上的「清空排队」。
    func clearQueuedPrompts() {
        discardQueuedPrompts(reason: "已清空排队")
    }

    /// 中断当前 prompt 轮次（session/cancel）；dsh 会以 stopReason=cancelled 收尾。
    ///
    /// 与排队联动：用户按停止是「这一轮 + 后面排的都不要了」，只取消在飞的那条
    /// 而让队列继续发，会让人以为停止键没生效。
    func cancelCurrent() async {
        discardQueuedPrompts(reason: "已中断当前轮次")
        guard let sessionID, let client else { return }
        do {
            try await client.cancel(sessionId: sessionID)
            conversation?.setWorking(false)
        } catch {
            diagnostics.append("[cancel] \(error)")
        }
    }

    /// 「N 分 M 秒」/「N 秒」的人话时长。
    nonisolated static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) 秒" }
        let minutes = total / 60
        let rest = total % 60
        return rest == 0 ? "\(minutes) 分钟" : "\(minutes) 分 \(rest) 秒"
    }

    /// 当前工作区的历史会话，**从本地落盘索引读**。
    ///
    /// 为什么不用 ACP 的 `session/list`：它内部有 `createdAt` 并按它排序，但响应里
    /// 只回 `{sessionId, cwd}`——标题和时间都在服务端被裁掉了，UI 只能显示
    /// `会话 <uuid 前 8 位>`，用户认不出是哪次对话。而这两样 dsh 都落在本地明文里
    /// （projcache 的 `title` / `identity.createdAt` + 轨迹文件 mtime）。
    /// 顺带解决了另一个问题：空会话（每次握手顺手建的那种，本机占 56%）在本地
    /// 一眼能认出来，可以默认不列。
    ///
    /// 仍然按工作区过滤：`session/resume` 会校验 cwd，列出别的目录的会话点一下就失败。
    /// 但全量列表允许把过滤关掉（`onlyCurrentWorkspace: false`）——那是**清理**场景：
    /// 换过工作区之后，旧目录的会话既看不见也删不掉，会永远留在磁盘上。
    func recentSessions(includeBlank: Bool = false,
                        onlyCurrentWorkspace: Bool = true) -> [SessionSummary] {
        let all = SessionIndex.load(dshHome: dshHomeDirectory, includeBlank: includeBlank)
        guard onlyCurrentWorkspace else { return all }
        let current = Self.canonicalPath(workspaceRoot.path)
        return all.filter { summary in
            guard let cwd = summary.cwd, !cwd.isEmpty else { return false }
            return Self.canonicalPath(cwd) == current
        }
    }

    /// 这条会话能不能在当前工作区里 resume（dsh 会校验 cwd）。
    func canResume(_ summary: SessionSummary) -> Bool {
        guard let cwd = summary.cwd, !cwd.isEmpty else { return false }
        return Self.canonicalPath(cwd) == Self.canonicalPath(workspaceRoot.path)
    }

    /// 路径比较用：解析符号链接 + 去尾斜杠。
    ///
    /// 不这么做的话 `/tmp/x` 与 `/private/tmp/x`、`/Users/me/CogniTerm/` 与
    /// 不带斜杠的写法会被判成两个工作区，历史列表就空给你看。
    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 恢复一个历史会话：resume 后切换当前 sessionID 并重置展示面。
    ///
    /// 注意 `session/resume` **不回放历史消息**（dsh-acp 没有 replay 路径），
    /// 所以 UI 必须先让用户看轨迹（`SessionArchive`）再决定要不要在这里继续——
    /// 否则用户"恢复"的是一段自己看不见的上下文。
    func resumeSession(_ summary: SessionSummary) async {
        guard let client else { return }
        do {
            let result = try await client.resume(sessionId: summary.sessionId, cwd: workspaceRoot, mcpServers: terminalMCPServers)
            sessionID = summary.sessionId
            applyConfigOptions(result.configOptions, reason: "session/resume")
            conversation?.beginSession()
            // 排队消息属于旧会话：恢复历史会话时不能把它们带进另一段上下文。
            discardQueuedPrompts(reason: "已切换会话")
            terminalFeedbackKeys.removeAll()
            conversation?.appendSystem("已在该会话的上下文里继续：\(summary.displayTitle)")
        } catch {
            diagnostics.append("[resume] \(error)")
            conversation?.appendSystem("恢复会话失败：\(error)。请重新连接后再试，或换一条会话。")
        }
    }

    /// 删掉一条历史会话（移入废纸篓，可恢复）。
    ///
    /// 只动磁盘，不碰当前连接：dsh 那边同一个 sessionId 若已被 resume，删掉目录不会
    /// 影响内存里的会话，但下次 resume 会失败——所以 UI 侧禁止删「当前会话」。
    @discardableResult
    func deleteSession(_ summary: SessionSummary) throws -> [URL] {
        try SessionStore.trash(summary, dshHome: dshHomeDirectory)
    }

    /// 解压并归约一个会话轨迹，供「先看再决定要不要继续」的预览用。
    ///
    /// 放到 detached 任务里：大会话解压后可能上兆，不能占主线程。
    func replayState(for summary: SessionSummary) async throws -> SessionViewState {
        guard let trajectory = summary.trajectory else {
            throw SessionArchive.Failure.empty
        }
        return try await Task.detached(priority: .userInitiated) {
            try SessionArchive.replayState(at: trajectory)
        }.value
    }

    // MARK: - 握手与通知订阅

    /// 建立/恢复一条连接上的会话。首次启动与崩溃重启共用。
    ///
    /// 恢复顺序（重启时）：initialize → `session/resume`（原 sessionID + 原 cwd）；
    /// resume 失败才 `session/new`，并在对话流**明确说明上下文已重置**——用户必须
    /// 知道 agent 已经忘了之前的对话，而不是以为还在同一个上下文里继续。
    ///
    /// 失败即抛错：supervisor 会把这次拉起判为 failed 并终止进程，不会无限重启
    /// 一个必然失败的配置。
    private func establish(_ client: DshAcpClient) async throws {
        // 旧 client 已被 transport 断开；先切到新 client，诊断/后续调用才有落点。
        self.client = client
        let isRecovery = hasEstablishedSession && sessionID != nil
        let previousSessionID = sessionID
        do {
            let info = try await client.initialize(
                clientName: "CogniTerm",
                clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
            )
            // 协议版本属于诊断信息，不进入用户可见的状态行。
            diagnostics.append("[acp] 协议版本 v\(info.protocolVersion)")
            serverInfo = "agent \(info.serverInfo.name) \(info.serverInfo.version)"

            if isRecovery, let previousSessionID {
                // 旧连接上的待审批 continuation 永远不会回来了：先 fail-closed 作废，
                // 否则 PermissionBroker 的串行链会堵在这条死请求上。
                conversation?.discardPendingApprovals(reason: "连接已重建，未处理的审批")
                do {
                    let resumed = try await client.resume(sessionId: previousSessionID,
                                                          cwd: workspaceRoot,
                                                          mcpServers: terminalMCPServers)
                    applyConfigOptions(resumed.configOptions, reason: "session/resume（重连恢复）")
                    conversation?.appendSystem("agent 已重新连接，原会话上下文已恢复，可以接着刚才的话题继续。")
                } catch {
                    diagnostics.append("[recover] session/resume 失败：\(error)")
                    let session = try await client.newSession(cwd: workspaceRoot,
                                                              mcpServers: terminalMCPServers)
                    let sid = try {
                        guard let id = session.sessionId else {
                            throw AcpError.decode("session/new missing sessionId")
                        }
                        return id
                    }()
                    sessionID = sid
                    applyConfigOptions(session.configOptions, reason: "session/new（恢复失败后重置）")
                    // 不调 beginSession：轨迹要留着，用户还得看得见之前的对话。
                    conversation?.appendSystem(
                        "agent 已重新连接，但原会话无法恢复（会话记录不可用或已被清理），"
                        + "上下文已重置：现在开始的是一个新会话。上面的对话记录仍在，但 agent 不再记得它们。")
                }
            } else {
                let session = try await client.newSession(cwd: workspaceRoot,
                                                          mcpServers: terminalMCPServers)
                let sid = try {
                    guard let id = session.sessionId else {
                        throw AcpError.decode("session/new missing sessionId")
                    }
                    return id
                }()
                sessionID = sid
                applyConfigOptions(session.configOptions, reason: "session/new")
                conversation?.beginSession()
            }
            observeNotifications(client)
            hasEstablishedSession = true
            status = .ready
            // 启动/重连窗口里排队的 prompt：按到达顺序开始发送。
            drainPromptQueue()
        } catch {
            diagnostics.append("[acp] 握手失败：\(error)")
            status = .failed("agent 启动失败：\(error)")
            throw error
        }
    }

    /// 用一份服务端给的完整选项集替换本地状态。
    ///
    /// `nil` 与 `[]` 不是一回事，必须分开处理：**nil** 表示这个响应里根本没有
    /// `configOptions`（对端未实现该扩展），**空数组**才是"实现了但没有可选项"。
    /// 把 nil 一律当空数组，会让"对端不支持"和"对端支持但列表为空"两种完全不同的
    /// 情况在 UI 上长得一模一样——都是空白，没人能从界面看出区别。
    /// 两者都记进诊断（不静默）。
    ///
    /// 非 private 是为了可测：nil 分支只能靠构造"对端不回该字段"的响应触发，
    /// 而这条分支的语义（清空 vs 判别为不支持）正是最容易写错的地方。
    func applyConfigOptions(_ options: [SessionConfigOption]?, reason: String) {
        guard let options else {
            configOptions = []
            diagnostics.append("[config] \(reason) 未返回 configOptions（对端可能未实现会话配置项）")
            return
        }
        configOptions = options
        if options.isEmpty {
            diagnostics.append("[config] \(reason) 返回了空的 configOptions（对端支持但当前无选项）")
        }
    }

    private func observeNotifications(_ client: DshAcpClient) {
        notificationTask?.cancel()
        notificationTask = Task { [weak self, weak client] in
            guard let client else { return }
            // self 与 conversation 同为 @MainActor，同执行体不需要 await；
            // connection 是非隔离 actor，取其 AsyncStream 需要 await。
            for await note in await client.connection.notifications {
                self?.consume(note)
            }
        }
    }

    /// 通知单一入口：会话配置项在这里收（SidecarService 是 configOptions 的唯一持有者），
    /// 其余事件转发给展示面。**不做两份状态**——重复持有必然出现两边不一致。
    ///
    /// 非 private 是为了可测：这段路由的可观测行为（哪些通知改状态、哪些丢弃）只能
    /// 端到端断言，靠"读代码觉得对"是不够的。
    func consume(_ note: AcpConnection.Notification) {
        if note.method == AcpMethod.sessionUpdate,
           let data = note.params,
           let params = try? JSONDecoder.acp.decode(SessionNotificationParams.self, from: data),
           let update = params.update,
           update.sessionUpdate == SessionUpdateEvent.Kind.configOptionUpdate {
            // 服务端主动广播（dsh 在拓扑变化后发）。sessionId 对不上就丢弃：
            // 切换到工作区/恢复会话时老会话的迟到通知不能覆盖当前会话的选项集。
            if params.sessionId != nil && params.sessionId != sessionID {
                diagnostics.append("[config] 丢弃非当前会话的 config_option_update（\(params.sessionId ?? "")）")
            } else if let options = update.sessionConfigOptions {
                applyConfigOptions(options, reason: "config_option_update")
            } else {
                // 广播解析不出来 = 这一条坏了，不是"状态被重置"。保留上一份可用状态，
                // 清空反而会让用户失去选择器却看不到任何原因。
                diagnostics.append("[config] config_option_update 载荷无法解析，保留上一份选项集")
            }
        }
        conversation?.handleNotification(method: note.method, data: note.params)
    }

    private var isBusy: Bool {
        switch status {
        case .starting, .restarting, .ready: return true
        case .stopped, .needsKey, .failed: return false
        }
    }
}

/// App 沙箱设置 → dsh 内层沙箱模式（dsh-sandbox-policy 的 DSH_PERMISSION_MODE）。
extension SandboxMode {
    var dshPermissionMode: String {
        switch self {
        case .readOnly: return "read-only"
        case .workspaceWrite: return "workspace-write"
        case .off: return "danger-full-access"
        }
    }
}

/// 默认工作区路径（独立命名空间：SidecarService 的存储属性初始化器不能用
/// 协变 Self，MainSplitView / 测试也要共用同一份逻辑）。
enum WorkspacePaths {
    /// `~/CogniTerm`（不存在则创建）。
    ///
    /// 之所以是用户主目录下的**可见**目录而不是 Application Support 里的隐藏
    /// 目录：这是个终端产品，用户会在 Finder 里找「我的工作区」，藏起来等于没有。
    static func defaultWorkspaceURL() -> URL {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("CogniTerm", isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    /// 一次性修掉旧版留下的坏工作区：`$HOME/log`。
    ///
    /// 早期版本的「工作区」是个自由输入框，输入 `log` 会被解析成 `$HOME/log`（相对路径
    /// 按 cwd 展开）并**静默**把工作区带到一个放日志的目录——还会顺手建一个同名空目录。
    /// 输入框已经删掉（改成只能走 NSOpenPanel），但当时写进 UserDefaults 的值还在，
    /// 表现为侧栏顶着一行 `~/log`、终端起在 `~/log`、历史列表也只能看见那批会话。
    ///
    /// 只认这一个已知产物，别的一概不动：这个值不可能来自正常操作（面板返回的永远是
    /// 绝对路径 + 目录选择），所以命中即恢复默认。用户真要 `~/log` 还能再选一次。
    @discardableResult
    static func repairLegacyResidue(_ path: inout String, defaults: UserDefaults = .standard) -> Bool {
        let key = "workspacePathResidueRepaired"
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)

        let legacy = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("log", isDirectory: true)
            .standardizedFileURL.path
        guard URL(fileURLWithPath: path).standardizedFileURL.path == legacy else { return false }

        path = defaultWorkspaceURL().path
        return true
    }
}

/// sidecar 子进程环境必须剔掉的代理类变量。
///
/// 为什么这是硬要求而不是洁癖：sidecar 走 `ProcessInfo.processInfo.environment`
/// 全量继承，而启动 App 的进程常常带着**临时的 loopback 代理**（本机开发环境就是如此：
/// 每次工具调用注入 `HTTP(S)_PROXY=http://127.0.0.1:<临时端口>`，端口归该次调用所有、
/// 调用一结束就消失）。dsh 会把这些变量当"请求走哪条路"的依据，于是：
///   死端口 → `connect ECONNREFUSED`（约 10ms，请求根本没出机器）
///   → dsh-llm 归类为 TRANSPORT → 退避重试 5 次全挂 → turn/end error
///   → ACP 把 prompt 判失败返回 -32603。
///
/// 实测对照（同一探针、同一 runtime，唯一变量是这几个变量）：
///   带死代理：`Internal error: turn failed: DeepSeek Messages transport failed`
///   不带代理：正常拿到 DeepSeek 的 HTTP 应答。
///
/// 另外 sidecar.sb 的设计契约就是"直连 api.deepseek.com"（只放行 `*:443` 出站），
/// 代理既非设计意图也非用户偏好。若将来真要支持代理，应做成显式设置项，
/// 而不是靠继承环境悄悄生效。
private let proxyEnvironmentNames = [
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
    "http_proxy", "https_proxy", "all_proxy", "no_proxy",
    "NODE_USE_ENV_PROXY",
]

extension SidecarService {
    /// 从待注入 sidecar 的环境里剔除代理类变量，并记录被剔除的内容（不静默）。
    func stripProxyEnvironment(_ environment: inout [String: String]) {
        for name in proxyEnvironmentNames {
            if let value = environment.removeValue(forKey: name) {
                diagnostics.append("[launcher] 已剔除继承的代理变量 \(name)=\(value)（sidecar 按设计直连模型端点）")
            }
        }
    }
}
