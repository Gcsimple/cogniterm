import SwiftUI
import SwiftData
import AppKit
import PolicyEngine
import Persistence

// MARK: - 外观

/// App 外观（跟随系统 / 浅色 / 深色）。
///
/// 存 UserDefaults 而不是 SwiftData：这是**窗口层**的显示偏好，主窗口与设置窗口
/// 都要读同一个值，`@AppStorage` 的变更通知正好跨得过 Scene 边界。
enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let defaultsKey = "appearanceMode"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// 当前落盘值。设置页的草稿与它不一致时底部会提示「有未应用的改动」。
    static var stored: AppAppearance {
        AppAppearance(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system
    }
}

// MARK: - 分区

/// 设置窗口的五个分区。顺序即阅读顺序：先日常（外观/工作区），再模型，
/// 再安全，再隐私，最后才是排错用的进阶。
enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case model
    case safety
    case privacy
    case advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .model: return "模型"
        case .safety: return "审批与安全"
        case .privacy: return "隐私"
        case .advanced: return "进阶"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .model: return "cpu"
        case .safety: return "checkmark.shield"
        case .privacy: return "hand.raised"
        case .advanced: return "wrench.and.screwdriver"
        }
    }
}

// MARK: - 设置窗口

/// 设置窗口。
///
/// 三条硬约束（2026-11 改版）：
/// 1. **只有底部一个主操作**「保存并应用」。旧版有「保存设置」「保存并重连」两个按钮，
///    用户点前者改沙箱/模型后界面说"已保存"，实际要下次启动才生效——正是"保存了
///    但没生效"的二义。现在改动先停在草稿里，应用时按差异自动重连并显示进度/结果。
/// 2. **窗口可缩放**：左侧分区列表 + 右侧可滚动内容，最小 780×620（内容多、窄到
///    480 时审批规则那几行会挤成两行）。
/// 3. **设置页正文不出现实现名词**：只讲用户能感知的东西（谁批准、能写哪、数据去哪）。
///    原始诊断信息只出现在「进阶」里，且明确标注为排错用。
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject var sidecar: SidecarService

    /// 已记住的自动放行规则。@Query 让停用/删除后的列表立即刷新。
    @Query(sort: \ApprovalRuleRecord.createdAt, order: .reverse)
    private var rules: [ApprovalRuleRecord]

    @State private var section: SettingsSection? = .general

    // MARK: 草稿（应用前都不落盘）
    @State private var apiKey = ""
    @State private var hasStoredKey = false
    @State private var clearKeyRequested = false
    @State private var policyMode: PolicyMode = .strict
    @State private var sandboxMode: SandboxMode = .workspaceWrite
    @State private var telemetryEnabled = false
    /// 默认模型的选择器 tag（`provider\u{1F}model`）。默认模型不是单一枚举：
    /// 挂上自定义端点后，可选的模型来自多个来源（见 DefaultModelSelection 的说明）。
    @State private var defaultSelection = DefaultModelSelection.deepSeekDefault.selectionID
    @State private var appearance: AppAppearance = .system
    @State private var workspacePath = ""
    /// 自定义端点清单的镜像，用于把它们的模型列进「默认模型」选择器。
    @State private var endpoints: [ModelEndpoint] = []
    /// 端点区块自己写文件（那是数据不是偏好），改完置真：底部主操作要据此自动重连。
    @State private var endpointsDirty = false

    // MARK: 应用状态
    @State private var baseline: Baseline?
    @State private var applying = false
    @State private var applyStep: String?
    @State private var result: ApplyResult?
    @State private var advancedExpanded = false
    @State private var showResetConfirmation = false

    private let keychain = KeychainService()

    /// 显式构造器。`@Query` 没有默认值，合成的成员初始化器会把它算成一个参数，
    /// 而它（连同其余 `private` 状态）属于 private 级别——CogniTermApp 的
    /// Settings Scene 在**另一个文件**里构造本视图，必须留一个 internal init。
    init(sidecar: SidecarService) {
        _sidecar = ObservedObject(wrappedValue: sidecar)
    }

    /// 已落盘的设置快照。草稿与它不同 = 有未应用的改动。
    private struct Baseline: Equatable {
        var policyMode: PolicyMode
        var sandboxMode: SandboxMode
        var telemetryEnabled: Bool
        var selection: String
        var appearance: AppAppearance
        var workspace: String
        var hasKey: Bool
        var clearKey: Bool
    }

    private struct ApplyResult: Equatable {
        enum Kind: Equatable { case success, warning, failure }
        var kind: Kind
        var message: String
    }

    // MARK: 模型展示名

    /// 说明只讲**用户拿它做什么决策**（快 / 强 / 贵），不写内部目录 id。
    private static let modelLabel: [AgentModel: String] = [
        .flash: "Flash（快，日常默认）",
        .pro: "Pro（强推理，成本更高）",
    ]

    private static let modelHint: [AgentModel: String] = [
        .flash: "DeepSeek-V41-Flash：日常编码的默认档，响应快。",
        .pro: "DeepSeek-V4-Pro：更强的推理与长链路编码能力，适合复杂或质量敏感的任务。",
    ]

    // MARK: - Body

    var body: some View {
        HStack(spacing: 0) {
            sectionList
            Divider()
            VStack(spacing: 0) {
                Form {
                    content
                }
                .formStyle(.grouped)

                Divider()
                actionBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 780, minHeight: 620)
        .onAppear(perform: load)
        .onChange(of: hasPendingChanges) { _, pending in
            // 改动一生效前面的结果就过期了；继续显示「已应用」会让人以为改的东西
            // 已经在跑，而实际还停在草稿里。
            if pending { result = nil }
        }
        .confirmationDialog("恢复默认设置？", isPresented: $showResetConfirmation) {
            Button("恢复默认设置", role: .destructive) { resetToDefaults() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会重置外观、默认工作区、命令审批、文件访问范围、匿名使用数据与默认模型。API Key、自定义端点与已记住的规则不受影响。改动要点「保存并应用」才生效。")
        }
        // 设置窗口跟主窗口用同一套外观（草稿不预览：没点应用就还不算数）。
        .preferredColorScheme(AppAppearance.stored.colorScheme)
    }

    private var currentSection: SettingsSection { section ?? .general }

    private var sectionList: some View {
        List(selection: $section) {
            ForEach(SettingsSection.allCases) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
        }
        .listStyle(.sidebar)
        .frame(minWidth: 168, idealWidth: 176, maxWidth: 200)
    }

    @ViewBuilder
    private var content: some View {
        switch currentSection {
        case .general: generalSection
        case .model: modelSection
        case .safety: safetySection
        case .privacy: privacySection
        case .advanced: advancedSection
        }
    }

    // MARK: - 通用

    @ViewBuilder
    private var generalSection: some View {
        Section("外观") {
            Picker("外观", selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            Text("只影响 App 自己的界面；终端里的配色仍听命令行程序自己的。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        Section("默认工作区") {
            HStack(spacing: 8) {
                Text(workspacePath.isEmpty ? "未设置" : workspacePath)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button("选择…") { chooseWorkspace() }
                Button("恢复默认") {
                    workspacePath = SidecarService.defaultWorkspaceURL().path
                }
                .disabled(workspacePath == SidecarService.defaultWorkspaceURL().path)
            }
            Text("新会话、文件浏览与 agent 的文件操作都以它为根目录。切换后会自动重新连接（正在跑的会话会重建，已排队的消息不会丢）。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 模型

    @ViewBuilder
    private var modelSection: some View {
        Section("默认模型") {
            Picker("默认模型", selection: $defaultSelection) {
                ForEach(AgentModel.allCases, id: \.self) { model in
                    Text(Self.modelLabel[model] ?? model.rawValue)
                        .tag(DefaultModelSelection(providerID: DefaultModelSelection.deepSeekProvider,
                                                   modelID: model.rawValue).selectionID)
                }
                // 自定义端点的模型与内置档并列：分组名用端点显示名，
                // 因为内部标识名对用户没有意义。
                ForEach(endpoints) { endpoint in
                    let route = ModelEndpoint.normalizedRouteID(endpoint.id)
                    ForEach(endpoint.models.filter { !$0.id.isEmpty }, id: \.id) { model in
                        Text("\(endpoint.displayName.isEmpty ? route : endpoint.displayName) · \(model.name ?? model.id)")
                            .tag(DefaultModelSelection(providerID: route, modelID: model.id).selectionID)
                    }
                }
            }
            Text(currentModelHint)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        Section("API Key") {
            HStack(spacing: 8) {
                SecureField("API Key", text: $apiKey,
                            prompt: Text(hasStoredKey ? "已保存在系统钥匙串，留空则不修改" : "sk-…"))
                if hasStoredKey && !clearKeyRequested {
                    Label("已保存", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if hasStoredKey {
                    Button(clearKeyRequested ? "已标记清除" : "清除") {
                        clearKeyRequested = true
                        apiKey = ""
                    }
                    .disabled(clearKeyRequested)
                }
            }
            Text("只保存在本机的系统钥匙串，不写配置文件、不随对话上传。保存后需要重新连接才生效。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        // 自定义端点：挂载之后 agent 的模型选项会按来源分组列出它们，
        // 因此这里不需要再实现一份模型选择器。
        ModelEndpointsSection(sidecar: sidecar) {
            endpoints = ModelEndpointStore.load().usableEndpoints
            // 端点文件是端点区块自己写的；主操作仍要负责「让改动生效」。
            endpointsDirty = true
        }
    }

    /// 当前选择对应的说明：内置档用固定文案，自定义端点说明它实际会连到哪里
    /// （地址 + 模型名）——用户需要这个才能判断「到底会不会打到那台机器」。
    private var currentModelHint: String {
        guard let selection = DefaultModelSelection.split(defaultSelection) else { return "" }
        if selection.isBuiltinDeepSeek,
           let model = AgentModel(rawValue: selection.modelID) {
            return Self.modelHint[model] ?? ""
        }
        if let endpoint = endpoints.first(where: {
            ModelEndpoint.normalizedRouteID($0.id) == selection.providerID
        }) {
            return "\(endpoint.displayName.isEmpty ? "自定义端点" : endpoint.displayName)（\(endpoint.normalizedBaseURL)，模型 \(selection.modelID)）"
        }
        return "所属端点已不在清单里，重新连接会失败——请重新选择。"
    }

    // MARK: - 审批与安全

    @ViewBuilder
    private var safetySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("命令审批")
                    .font(.callout.weight(.medium))
                Picker("命令审批", selection: $policyMode) {
                    Text("每次询问（最安全）").tag(PolicyMode.strict)
                    Text("按已记住的规则自动放行").tag(PolicyMode.rules)
                    Text("一律拒绝（只看不执行）").tag(PolicyMode.closed)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("文件访问范围")
                    .font(.callout.weight(.medium))
                Picker("文件访问范围", selection: $sandboxMode) {
                    Text("只读：不允许任何写入").tag(SandboxMode.readOnly)
                    Text("仅工作区可写（推荐）").tag(SandboxMode.workspaceWrite)
                    Text("整个磁盘可写（不推荐）").tag(SandboxMode.off)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
        } header: {
            Text("执行安全")
        } footer: {
            VStack(alignment: .leading, spacing: 3) {
                Text("命令审批立即生效；文件访问范围由系统隔离执行，改动会在保存并应用时自动重新连接后生效。")
                Text("超出范围的操作会被系统直接拒绝，即使你在审批卡上点了允许。")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }

        Section {
            if rules.isEmpty {
                Text("还没有记住的规则。在审批卡上选择「始终允许」后，规则会出现在这里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rules) { rule in
                    ruleRow(rule)
                }
            }
        } header: {
            Text("已记住的自动放行规则")
        } footer: {
            VStack(alignment: .leading, spacing: 3) {
                Text("只有在命令审批选「按已记住的规则自动放行」时才会用到这些规则。停用或删除立即生效，无需重新连接。")
                Text("命令按整词比较：`git status` 不会放行 `git push`。")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func ruleRow(_ rule: ApprovalRuleRecord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.pattern)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(toolLabel(rule.tool)) · \(rule.workspaceScoped ? "仅当前工作区" : "所有工作区") · \(rule.createdAt.formatted(date: .numeric, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("启用", isOn: Binding(
                get: { rule.isEnabled },
                set: { value in
                    rule.isEnabled = value
                    persistRuleChange()
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            Button(role: .destructive) {
                deleteRule(rule)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("删除后立即不再自动放行")
        }
        .padding(.vertical, 2)
    }

    /// 工具名 → 用户能懂的动作。规则里的 tool 是内部字段（bash/edit…），
    /// 直接摊在界面上等于让用户猜。
    private func toolLabel(_ tool: String) -> String {
        switch tool {
        case "bash": return "终端命令"
        case "edit", "write", "apply_patch": return "修改文件"
        case "read": return "读取文件"
        default: return "其他操作"
        }
    }

    // MARK: - 隐私

    @ViewBuilder
    private var privacySection: some View {
        Section {
            Toggle("发送匿名使用数据", isOn: $telemetryEnabled)
            Text("开启后会把运行统计（崩溃与性能计数、模型调用的请求日志）发给模型服务商；不包含命令内容、文件内容和对话内容。默认关闭，改动需重新连接才生效。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } header: {
            Text("遥测")
        } footer: {
            Text("关闭时两层都关：运行统计不外发，随模型请求附带的会话日志也一并关掉。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        Section("本机数据") {
            Text("API Key 存在 macOS 系统钥匙串；对话记录、终端输出与查看过的文件都只留在本机，不会主动上传。")
                .font(.callout)
            Text("命令是否执行由你逐条批准；审批规则列表在「审批与安全」里，随时可停用或删除。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 进阶（折叠）

    @ViewBuilder
    private var advancedSection: some View {
        Section {
            DisclosureGroup(isExpanded: $advancedExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("连接状态：\(sidecar.status.label)")
                            .font(.callout)
                        Spacer()
                        Button("重新连接") { Task { await reconnectManually() } }
                            .disabled(applying)
                    }

                    Text("配置目录：\(ModelEndpointStore.defaultFileURL().deletingLastPathComponent().path)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    ScrollView {
                        Text(sidecar.diagnostics.isEmpty ? "（暂无诊断输出）" : sidecar.diagnostics.joined(separator: "\n"))
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 150)

                    HStack {
                        Button("复制诊断") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(sidecar.diagnosticsReport(), forType: .string)
                        }
                        Button("打开配置目录") {
                            NSWorkspace.shared.open(ModelEndpointStore.defaultFileURL().deletingLastPathComponent())
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                Label("诊断与排错", systemImage: "stethoscope")
            }
        } header: {
            Text("进阶")
        } footer: {
            Text("这里的日志保留了内部实现细节，仅供排查问题或反馈时附上。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 底部主操作

    private var actionBar: some View {
        HStack(spacing: 12) {
            if applying {
                ProgressView().controlSize(.small)
            }
            statusLabel
            Spacer()
            Button("恢复默认设置") { showResetConfirmation = true }
                .disabled(applying)
            Button("保存并应用") {
                Task { await applyAll() }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(applying)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var statusLabel: some View {
        if applying {
            Text(applyStep ?? "正在应用…")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if let result {
            Text(result.message)
                .font(.callout)
                .foregroundStyle(result.kind == .failure ? Color.red
                                 : result.kind == .warning ? Color.orange
                                 : Color.secondary)
                .lineLimit(2)
        } else if hasPendingChanges {
            Text("有未应用的改动")
                .font(.callout)
                .foregroundStyle(.orange)
        } else {
            Text(needsReconnectToApply ? "已应用，重新连接后生效" : "已全部应用")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 差异判定

    private var currentDraft: Baseline {
        Baseline(policyMode: policyMode,
                 sandboxMode: sandboxMode,
                 telemetryEnabled: telemetryEnabled,
                 selection: defaultSelection,
                 appearance: appearance,
                 workspace: standardizedWorkspace,
                 hasKey: hasStoredKey,
                 clearKey: clearKeyRequested)
    }

    private var hasPendingChanges: Bool {
        guard let baseline else { return false }
        return currentDraft != baseline || endpointsDirty
            || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var standardizedWorkspace: String {
        let path = workspacePath.isEmpty
            ? SidecarService.defaultWorkspaceURL().path
            : workspacePath
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// 只有需要重建连接才能生效的项（沙箱/遥测/默认模型/工作区/端点/凭据）。
    /// 审批模式与外观是即时生效的，不算在内。
    private var needsReconnectToApply: Bool {
        guard let baseline else { return false }
        return currentDraft.sandboxMode != baseline.sandboxMode
            || currentDraft.telemetryEnabled != baseline.telemetryEnabled
            || currentDraft.selection != baseline.selection
            || currentDraft.workspace != baseline.workspace
            || currentDraft.hasKey != baseline.hasKey
            || keyDraftChanged
            || endpointsDirty
    }

    /// 输入框里有新 Key，或要求清除已存的 Key。两者都要重连才生效。
    private var keyDraftChanged: Bool {
        clearKeyRequested || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - 加载

    private func load() {
        apiKey = ""
        let storedKey = keychain.read()?.isEmpty == false
        hasStoredKey = storedKey
        clearKeyRequested = false
        endpoints = ModelEndpointStore.load().usableEndpoints
        endpointsDirty = false

        let loadedAppearance = AppAppearance.stored
        appearance = loadedAppearance

        let stored = try? modelContext.fetch(FetchDescriptor<AppSettings>()).first
        let loadedPolicy = stored?.policyMode ?? .strict
        let loadedSandbox = stored?.sandboxMode ?? .workspaceWrite
        let loadedTelemetry = stored?.telemetryEnabled ?? false
        let loadedSelection = (stored?.modelSelection ?? .deepSeekDefault).selectionID
        policyMode = loadedPolicy
        sandboxMode = loadedSandbox
        telemetryEnabled = loadedTelemetry
        defaultSelection = loadedSelection

        let loadedWorkspace = URL(fileURLWithPath: sidecar.workspaceRoot.path).standardizedFileURL.path
        workspacePath = loadedWorkspace

        // 用刚读到的值直接构造基线，不经过 @State 回读（读回的时序依赖实现，
        // 而基线一旦偏一，界面就会一直显示「有未应用的改动」）。
        baseline = Baseline(policyMode: loadedPolicy,
                            sandboxMode: loadedSandbox,
                            telemetryEnabled: loadedTelemetry,
                            selection: loadedSelection,
                            appearance: loadedAppearance,
                            workspace: loadedWorkspace,
                            hasKey: storedKey,
                            clearKey: false)
        // 不触碰 sidecar.conversation：主窗口持有的会话引用必须保持有效，
        // 否则审批应答会因 weak 引用断裂而 fail-closed。
    }

    // MARK: - 应用

    /// 唯一主操作：把草稿写盘、按差异让设置生效、必要时自动重连，并把结果说出来。
    private func applyAll() async {
        guard !applying else { return }
        applying = true
        applyStep = "正在保存…"
        result = nil
        // 必须在动 Key 之前取：保存成功会把输入框清空、把「清除」标记复位，
        // 之后再看就已经看不出「这次改过凭据」了。
        let keyChangedAtSubmit = keyDraftChanged
        defer {
            applying = false
            applyStep = nil
        }

        // 1) API Key（留空 = 不改；标记清除 = 删除）
        if clearKeyRequested {
            keychain.clear()
            hasStoredKey = false
            clearKeyRequested = false
        } else {
            let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                do {
                    try keychain.save(trimmed)
                    apiKey = ""
                    hasStoredKey = true
                } catch {
                    result = ApplyResult(kind: .failure, message: "API Key 保存失败：\(error)")
                    return
                }
            }
        }

        // 2) 偏好写盘（SwiftData + UserDefaults）
        let selection = DefaultModelSelection.split(defaultSelection) ?? .deepSeekDefault
        let settings = (try? modelContext.fetch(FetchDescriptor<AppSettings>()))?.first ?? AppSettings()
        modelContext.insert(settings)
        settings.policyMode = policyMode
        settings.sandboxMode = sandboxMode
        settings.telemetryEnabled = telemetryEnabled
        settings.modelSelection = selection
        do {
            try modelContext.save()
        } catch {
            result = ApplyResult(kind: .failure, message: "设置保存失败：\(error.localizedDescription)")
            return
        }
        UserDefaults.standard.set(appearance.rawValue, forKey: AppAppearance.defaultsKey)

        // 3) 即时生效的部分（审批模式直接进审批桥）
        sidecar.update(settings: .init(policyMode: policyMode,
                                       sandboxMode: sandboxMode,
                                       telemetryEnabled: telemetryEnabled,
                                       defaultModel: selection))

        // 4) 工作区：与主窗口共享同一份落盘值（@AppStorage("workspacePath")）。
        let workspaceChanged = SidecarService.canonicalPath(sidecar.workspaceRoot.path)
            != SidecarService.canonicalPath(standardizedWorkspace)
        if workspaceChanged {
            UserDefaults.standard.set(standardizedWorkspace, forKey: "workspacePath")
            sidecar.workspaceRoot = URL(fileURLWithPath: standardizedWorkspace)
            sidecar.conversation?.workspaceRoot = standardizedWorkspace
            // 不重启 shell：切工作区不该把正在跑的构建/ssh 一起干掉，只记下新目录。
            TerminalSession.shared.workspaceChanged(to: URL(fileURLWithPath: standardizedWorkspace))
        }

        let needsReconnect = needsReconnectToApply || keyChangedAtSubmit
        endpointsDirty = false
        baseline = currentDraft

        // 5) 需要重建连接的项：自动重连，并把进度/结果说清楚
        guard needsReconnect else {
            result = ApplyResult(kind: .success, message: "设置已应用")
            return
        }

        guard sidecar.canStart else {
            result = ApplyResult(kind: .warning,
                                 message: "设置已保存；填好 API Key 后才会连接并生效。")
            return
        }

        applyStep = "正在重新连接 agent…"
        await sidecar.reconnect()

        switch sidecar.status {
        case .ready:
            result = ApplyResult(kind: .success, message: "设置已应用，连接已重建")
        case .starting, .restarting, .stopped:
            result = ApplyResult(kind: .warning,
                                 message: "设置已保存，连接正在重建；就绪后生效（当前：\(sidecar.status.label)）")
        case .needsKey, .failed:
            let reason = sidecar.failureGuidance?.reason ?? sidecar.status.label
            result = ApplyResult(kind: .failure,
                                 message: "设置已保存，但重新连接失败：\(reason)可在「进阶」里重试或复制诊断。")
        }
    }

    private func reconnectManually() async {
        if sidecar.canStart {
            await sidecar.reconnect()
        } else {
            await sidecar.stop()
            await sidecar.bootstrap()
        }
    }

    // MARK: - 默认值

    private func resetToDefaults() {
        appearance = .system
        policyMode = .strict
        sandboxMode = .workspaceWrite
        telemetryEnabled = false
        defaultSelection = DefaultModelSelection.deepSeekDefault.selectionID
        workspacePath = SidecarService.defaultWorkspaceURL().path
        // 不在这里写结果文案：草稿一变，底栏就会切成「有未应用的改动」，
        // 那正是用户此刻需要知道的（还没生效）。
    }

    // MARK: - 审批规则

    /// 规则改动立即落到审批桥：删除/停用后**下一张卡**就不再自动放行，
    /// 不需要重连，也不用等设置页重新打开。
    private func persistRuleChange() {
        try? modelContext.save()
        refreshRuleSet()
    }

    private func deleteRule(_ rule: ApprovalRuleRecord) {
        modelContext.delete(rule)
        try? modelContext.save()
        refreshRuleSet()
    }

    private func refreshRuleSet() {
        let records = (try? modelContext.fetch(FetchDescriptor<ApprovalRuleRecord>())) ?? []
        let enabled = records.filter(\.isEnabled).map(\.asPolicyRule)
        sidecar.conversation?.ruleSet = RuleSet(rules: enabled)
    }

    // MARK: - 工作区选择

    private func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            workspacePath = url.path
        }
    }
}
