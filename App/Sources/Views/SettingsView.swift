import SwiftUI
import SwiftData
import Persistence

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject var sidecar: SidecarService

    @State private var apiKey: String = ""
    @State private var statusMessage: String?
    @State private var policyMode: PolicyMode = .strict
    @State private var sandboxMode: SandboxMode = .workspaceWrite
    @State private var telemetryEnabled = false
    /// 默认模型的选择器 tag（`provider\u{1F}model`）。默认模型不是单一枚举：
    /// 挂上自定义端点后，可选的模型来自多个 provider（见 DefaultModelSelection 的说明）。
    @State private var defaultSelection: String = DefaultModelSelection.deepSeekDefault.selectionID
    /// 自定义端点清单的镜像，用于把它们的模型列进「默认模型」选择器。
    /// 端点区块自己管理写入，改动后通过 onChange 回调让这里重新读一次。
    @State private var endpoints: [ModelEndpoint] = ModelEndpointStore.load().usableEndpoints

    private let keychain = KeychainService()

    /// 模型展示名与说明。key 缺失时回落到 rawValue，不让 UI 空着。
    ///
    /// 说明只讲**用户拿它做什么决策**（快 / 强 / 贵），不写 dsh 目录 id ——
    /// 那个 id 是内部路由名，界面上的选择器已经用人话区分了档位，
    /// 把它摆出来只会让人以为需要理解它。
    private static let modelLabel: [AgentModel: String] = [
        .flash: "Flash（快，日常默认）",
        .pro: "Pro（强推理，成本更高）",
    ]

    private static let modelHint: [AgentModel: String] = [
        .flash: "DeepSeek-V41-Flash：日常编码的默认档，响应快。",
        .pro: "DeepSeek-V4-Pro：更强的推理与长链路编码能力，适合复杂或质量敏感的任务。",
    ]

    var body: some View {
        // 保存按钮**钉在底部**，不跟着 Form 滚。Settings 场景只有 480×460，
        // 表单内容（API Key + 模型 + 端点 + 策略）一定超出，按钮留在最后一行的
        // 话用户要看一眼才知道该滚到底——「改完不知道在哪保存」比多一个 bar 糟。
        VStack(spacing: 0) {
            Form {
                Section("DeepSeek API Key") {
                    SecureField("DEEPSEEK_API_KEY", text: $apiKey)
                    HStack {
                        Button("存入 Keychain") { saveKey() }
                        Button("从 Keychain 删除") { clearKey() }
                        Spacer()
                        if let statusMessage {
                            Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("只在本机使用：不写配置文件、不上报遥测。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("模型") {
                    Picker("默认模型", selection: $defaultSelection) {
                        ForEach(AgentModel.allCases, id: \.self) { model in
                            Text(Self.modelLabel[model] ?? model.rawValue)
                                .tag(DefaultModelSelection(providerID: DefaultModelSelection.deepSeekProvider,
                                                    modelID: model.rawValue).selectionID)
                        }
                        // 自定义端点的模型与内置档并列：分组名用端点显示名，
                        // 因为路由名（local-qwen）对用户没有意义。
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
                    // ⚠️ 必须是一个字面量：写成 `"a" + "b"` 时类型是 String，走的是
                    // `Text(_: StringProtocol)` 重载，markdown 不解析——那句里原来的
                    // `**新会话的启动缺省值**` 就在界面上原样显示了星号。
                    Text("影响新会话的默认模型，重连后生效；已经开着的会话用左侧「会话配置」里的选择器实时切换。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // 自定义端点：挂载之后 dsh 的模型选项会按 provider 分组列出它们，
                // 因此这里不需要再实现一份模型选择器。
                ModelEndpointsSection(sidecar: sidecar) {
                    endpoints = ModelEndpointStore.load().usableEndpoints
                }

                Section("策略") {
                    Picker("审批模式", selection: $policyMode) {
                        Text("严格（每次询问）").tag(PolicyMode.strict)
                        Text("规则（命中允许规则自动放行）").tag(PolicyMode.rules)
                        Text("闭关（一律拒绝）").tag(PolicyMode.closed)
                    }
                    Picker("沙箱隔离", selection: $sandboxMode) {
                        Text("只读").tag(SandboxMode.readOnly)
                        Text("工作区可写").tag(SandboxMode.workspaceWrite)
                        Text("关闭（不隔离，慎用）").tag(SandboxMode.off)
                    }
                    Toggle("启用遥测（默认关闭）", isOn: $telemetryEnabled)
                    Text("审批模式立即生效；沙箱与遥测需要重连才生效。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack(spacing: 8) {
                Spacer()
                Button("保存设置") { saveSettings() }
                    .buttonStyle(.borderedProminent)
                Button("保存并重连") {
                    saveSettings()
                    Task { await reconnect() }
                }
                .disabled(sidecar.status == .starting || sidecar.status == .restarting)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .onAppear(perform: load)
    }

    /// 当前选择对应的说明：内置档用固定文案，自定义端点说明它的实际落点
    /// （baseURL + 模型 id）——用户需要这个才能判断「到底会不会打到那台机器」。
    private var currentModelHint: String {
        guard let selection = DefaultModelSelection.split(defaultSelection) else { return "" }
        if selection.isBuiltinDeepSeek,
           let model = AgentModel(rawValue: selection.modelID) {
            return Self.modelHint[model] ?? ""
        }
        if let endpoint = endpoints.first(where: {
            ModelEndpoint.normalizedRouteID($0.id) == selection.providerID
        }) {
            return "\(endpoint.displayName)（\(endpoint.normalizedBaseURL)，模型 id: \(selection.modelID)）"
        }
        return "所属端点已不在清单里，重连会失败——请重新选择。"
    }

    private func load() {
        apiKey = keychain.read() ?? ""
        endpoints = ModelEndpointStore.load().usableEndpoints
        if let settings = try? modelContext.fetch(FetchDescriptor<AppSettings>()).first {
            policyMode = settings.policyMode
            sandboxMode = settings.sandboxMode
            telemetryEnabled = settings.telemetryEnabled
            defaultSelection = settings.modelSelection.selectionID
        }
        // 不触碰 sidecar.conversation：主窗口持有的会话引用必须保持有效，
        // 否则审批应答会因 weak 引用断裂而 fail-closed。
    }

    private func saveKey() {
        do {
            try keychain.save(apiKey)
            statusMessage = "已保存，重新连接后生效"
        } catch {
            statusMessage = "保存失败：\(error)"
        }
    }

    private func clearKey() {
        keychain.clear()
        apiKey = ""
        statusMessage = "已删除"
    }

    private func saveSettings() {
        let selection = DefaultModelSelection.split(defaultSelection) ?? .deepSeekDefault
        let settings = (try? modelContext.fetch(FetchDescriptor<AppSettings>()))?.first ?? AppSettings()
        settings.policyMode = policyMode
        settings.sandboxMode = sandboxMode
        settings.telemetryEnabled = telemetryEnabled
        settings.modelSelection = selection
        modelContext.insert(settings)
        try? modelContext.save()
        sidecar.update(settings: .init(policyMode: policyMode,
                                       sandboxMode: sandboxMode,
                                       telemetryEnabled: telemetryEnabled,
                                       defaultModel: selection))
        statusMessage = "设置已保存"
    }

    /// 停后用新设置重启 sidecar（沙箱/遥测在启动参数里生效）。
    ///
    /// 走 SidecarService.reconnect：重建窗口内到达的消息会排队、重连后按序发出，
    /// 而不是撞上 stopped 被丢掉。没有可用凭据时仍走 bootstrap，保留「稍后设置」
    /// 不再自动弹引导的既有语义。
    private func reconnect() async {
        if sidecar.canStart {
            await sidecar.reconnect()
        } else {
            await sidecar.stop()
            await sidecar.bootstrap()
        }
    }
}
