import SwiftUI
import AppKit
import SwiftData
import Persistence

/// 首次启动引导：三条路任选一条开始，并且都要先确认 agent 的工作区。
///
/// 1. DeepSeek Key（存 Keychain，之后自动连接）
/// 2. 自定义 OpenAI 兼容端点（内联表单 → 测试连接拉模型 → 保存后设为默认并重连）
/// 3. 演示模式（内置对端，不需要任何凭据；主界面常驻「演示」标识）
///
/// 不想现在配置也可以「稍后设置」：关闭后主界面保留「打开配置引导」入口，
/// 下次启动也不再自动弹（见 `SidecarService.deferOnboarding`）。
struct OnboardingView: View {
    @ObservedObject var sidecar: SidecarService
    /// 工作区与主界面共用同一个 @AppStorage 值。
    @Binding var workspacePath: String
    /// 关闭/保存时把引导里选的工作区落到 sidecar。
    /// `restart` 为真表示「若已连接则按新工作区重建」，用于「稍后设置」离开引导。
    var onWorkspaceApplied: (Bool) -> Void

    @Environment(\.modelContext) private var modelContext

    /// 三条路径。用分段控件而不是三个按钮：用户一眼看全所有出口。
    private enum Path: String, CaseIterable, Identifiable {
        case deepSeek
        case custom
        case demo

        var id: String { rawValue }

        var title: String {
            switch self {
            case .deepSeek: return "DeepSeek Key"
            case .custom: return "自定义端点"
            case .demo: return "演示模式"
            }
        }
    }

    @State private var path: Path = .deepSeek

    // DeepSeek
    @State private var apiKey: String = ""
    @State private var showKey = false

    // 自定义端点
    @State private var customName: String = ""
    @State private var customBaseURL: String = ""
    @State private var customKey: String = ""
    @State private var showCustomKey = false
    @State private var modelID: String = ""
    @State private var contextWindowText: String = "262144"
    @State private var fetchedModels: [String] = []
    @State private var customStatus: String?
    @State private var fetching = false

    @State private var errorMessage: String?
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Picker("开始方式", selection: $path) {
                        ForEach(Path.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    pathContent

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()
                    workspaceSection
                }
                .padding(20)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 620)
        // 关闭必须走「稍后设置」：那里会先把工作区落到 sidecar，Esc 直接消失会留下
        // 一个「界面已经换了目录、sidecar 还指着旧目录」的状态。
        .interactiveDismissDisabled(true)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 3) {
                Text("欢迎使用 CogniTerm")
                    .font(.title3.bold())
                Text("先确定 agent 的工作区，再选一种连接方式。之后随时可以在主界面重新打开这里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                finishLater()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("稍后设置")
            .disabled(busy)
        }
        .padding(20)
    }

    @ViewBuilder
    private var pathContent: some View {
        switch path {
        case .deepSeek:
            deepSeekSection
        case .custom:
            customSection
        case .demo:
            demoSection
        }
    }

    // MARK: - DeepSeek

    private var deepSeekSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("DeepSeek API Key")
                .font(.headline)
            Text("Key 只保存在本机 Keychain，不写配置文件、不上报遥测。保存后立即连接。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                if showKey {
                    TextField("sk-…", text: $apiKey)
                } else {
                    SecureField("sk-…", text: $apiKey)
                }
                Button {
                    showKey.toggle()
                } label: {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .help(showKey ? "隐藏" : "显示")
            }
            .onSubmit(connectDeepSeek)

            Button("获取 API Key") {
                if let url = URL(string: "https://platform.deepseek.com/api_keys") {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
        }
    }

    // MARK: - 自定义端点

    private var customSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("自定义 OpenAI 兼容端点")
                .font(.headline)
            Text("vLLM / SGLang / 内网网关都行。先测试连接拉模型，保存后会自动设为默认模型并重连。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("显示名", text: $customName, prompt: Text("本地 Qwen3.8-27B"))

            TextField("Base URL", text: $customBaseURL, prompt: Text("http://localhost:8000/v1"))

            HStack {
                if showCustomKey {
                    TextField("API Key（本地无鉴权可留空）", text: $customKey)
                } else {
                    SecureField("API Key（本地无鉴权可留空）", text: $customKey)
                }
                Button {
                    showCustomKey.toggle()
                } label: {
                    Image(systemName: showCustomKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .help(showCustomKey ? "隐藏" : "显示")
            }

            HStack(spacing: 8) {
                TextField("模型 id", text: $modelID, prompt: Text("qwen3.8-27b"))
                Button(fetching ? "测试中…" : "测试连接并拉取模型") {
                    Task { await fetchModels() }
                }
                .disabled(fetching || normalizedBaseURL.isEmpty)
            }

            if !fetchedModels.isEmpty {
                HStack(spacing: 8) {
                    Text("端点返回 \(fetchedModels.count) 个模型")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Menu("从结果中选择…") {
                        ForEach(fetchedModels, id: \.self) { id in
                            Button(id) { modelID = id }
                        }
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                TextField("上下文窗口", text: $contextWindowText)
                    .frame(width: 120)
                Text("token。不确定就保留 262144；填大了服务端会直接 400。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let customStatus {
                Text(customStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 演示

    private var demoSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("演示模式")
                .font(.headline)
            Text("不需要 API Key，也不需要 runtime。回复来自内置对端，用来完整走一遍界面与审批链路；它不会连接真实模型，也没有终端工具。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label("进入后主界面会常驻「演示」标识。", systemImage: "wand.and.stars")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    // MARK: - 工作区

    private var workspaceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("工作区")
                .font(.headline)

            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text(workspaceDisplay)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(workspacePath)
                Spacer(minLength: 8)
                Button("选择项目目录…") { chooseWorkspace() }
                    .controlSize(.small)
                if !isDefaultWorkspace {
                    Button("恢复默认") { useDefaultWorkspace() }
                        .controlSize(.small)
                }
            }

            Text("agent 的文件读写以这个目录为边界：目录内按你设置的文件访问范围读写，目录外写入需要逐次审批。"
                 + "在终端里 cd 到别处不会改变 agent 的边界——两边是分开的。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("默认是 ~/CogniTerm（App 管理、Finder 里可见）。要处理已有项目就切到项目目录。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 底部动作

    private var footer: some View {
        HStack(spacing: 10) {
            Button("稍后设置") { finishLater() }
                .disabled(busy)

            Spacer()

            if busy {
                ProgressView()
                    .controlSize(.small)
            }

            Button(primaryTitle) { runPrimary() }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || !canRunPrimary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var primaryTitle: String {
        switch path {
        case .deepSeek: return "保存并连接"
        case .custom: return "保存端点并连接"
        case .demo: return "进入演示模式"
        }
    }

    private var canRunPrimary: Bool {
        switch path {
        case .deepSeek:
            return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .custom:
            return !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !normalizedBaseURL.isEmpty
                && !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .demo:
            return true
        }
    }

    private func runPrimary() {
        switch path {
        case .deepSeek: connectDeepSeek()
        case .custom: saveCustomEndpoint()
        case .demo: enterDemo()
        }
    }

    // MARK: - 动作

    private func connectDeepSeek() {
        guard !busy else { return }
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("sk-") else {
            errorMessage = "Key 格式似乎不正确（通常以 sk- 开头），请检查后重试。"
            return
        }
        errorMessage = nil
        busy = true

        // 选择 DeepSeek 路径意味着默认模型要回到内置档：否则机器上还留着
        // 一个已不存在的自定义 provider，canStart 会一直 false。
        let selection = DefaultModelSelection.deepSeekDefault
        sidecar.setDefaultModel(selection)
        persistDefaultModel(selection)
        onWorkspaceApplied(false)

        Task {
            let ok = await sidecar.saveKeyAndConnect(trimmed)
            busy = false
            if !ok {
                errorMessage = sidecar.status.label
            }
        }
    }

    private func saveCustomEndpoint() {
        guard let baseURL = validatedBaseURL() else { return }
        let trimmedName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        let window = Int(contextWindowText.trimmingCharacters(in: .whitespaces))
        let endpoint = OnboardingEndpointBuilder.endpoint(
            displayName: trimmedName,
            baseURL: baseURL,
            modelID: trimmedModel,
            contextWindow: (window ?? 0) > 0 ? window : nil,
            apiKeyAccount: nil
        )

        var store = ModelEndpointStore.load()
        var saved = endpoint
        if let existing = store.endpoint(withID: endpoint.id) {
            // 引导页没有超时设置：编辑已有端点时保留原值；key 留空也沿用原 account，
            // 避免「只是想改个模型」把已保存的凭据清掉。
            saved.timeoutMs = existing.timeoutMs
            saved.apiKeyAccount = existing.apiKeyAccount
            saved.enabled = true
        }

        let plainKey = customKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !plainKey.isEmpty {
            let account = "provider-key-\(saved.id)"
            do {
                try KeychainService(account: account).save(plainKey)
                saved.apiKeyAccount = account
            } catch {
                errorMessage = "Key 保存失败：\(error)。请检查系统钥匙串权限后重试。"
                return
            }
        }

        if let index = store.endpoints.firstIndex(where: { $0.id == saved.id }) {
            store.endpoints[index] = saved
        } else {
            store.endpoints.append(saved)
        }
        do {
            try store.save()
        } catch {
            errorMessage = "端点保存失败：\(error.localizedDescription)。请检查填写内容后重试。"
            return
        }

        let selection = OnboardingEndpointBuilder.selection(for: saved, modelID: trimmedModel)
        sidecar.setDefaultModel(selection)
        persistDefaultModel(selection)
        onWorkspaceApplied(false)
        errorMessage = nil
        busy = true

        Task {
            await sidecar.reconnect()
            busy = false
            if case .ready = sidecar.status {
                sidecar.completeOnboarding()
            } else {
                errorMessage = sidecar.status.label
            }
        }
    }

    private func enterDemo() {
        errorMessage = nil
        busy = true
        onWorkspaceApplied(false)
        Task {
            // 旧连接（真实或上一次演示）必须先停：startDemo 的 isBusy 守卫会直接返回。
            await sidecar.stop()
            await sidecar.enterDemo()
            busy = false
            if case .failed(let reason) = sidecar.status {
                errorMessage = "演示模式启动失败：\(reason)。可以重试，或改为配置真实模型。"
            }
        }
    }

    private func finishLater() {
        onWorkspaceApplied(true)
        sidecar.deferOnboarding()
    }

    // MARK: - 模型发现

    private func fetchModels() async {
        fetching = true
        defer { fetching = false }
        let key = customKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let ids = try await ModelDiscovery.listModels(
                baseURL: normalizedBaseURL,
                apiKey: key.isEmpty ? nil : key
            )
            fetchedModels = ids
            if ids.isEmpty {
                customStatus = "连接成功，但端点没有返回任何模型（检查 Base URL 是否带 /v1）"
            } else {
                if modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let first = ids.first {
                    modelID = first
                }
                customStatus = "连接成功，拉到 \(ids.count) 个模型；选中后保存"
            }
        } catch {
            fetchedModels = []
            customStatus = "测试失败：\(error.localizedDescription)。检查地址、Key 和网络后重试。"
        }
    }

    // MARK: - 工作区与持久化

    private var normalizedBaseURL: String {
        var value = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    private func validatedBaseURL() -> String? {
        let value = normalizedBaseURL
        guard let parsed = URL(string: value),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsed.host?.isEmpty == false else {
            errorMessage = "Base URL 需要 http:// 或 https:// 开头并带主机名。"
            return nil
        }
        return value
    }

    private var isDefaultWorkspace: Bool {
        URL(fileURLWithPath: effectiveWorkspacePath).standardizedFileURL.path
            == SidecarService.defaultWorkspaceURL().standardizedFileURL.path
    }

    private var effectiveWorkspacePath: String {
        workspacePath.isEmpty ? SidecarService.defaultWorkspaceURL().path : workspacePath
    }

    private var workspaceDisplay: String {
        let path = effectiveWorkspacePath
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + String(path.dropFirst(home.count)) }
        return path
    }

    private func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择工作区"
        if panel.runModal() == .OK, let url = panel.url {
            workspacePath = url.standardizedFileURL.path
        }
    }

    private func useDefaultWorkspace() {
        workspacePath = SidecarService.defaultWorkspaceURL().path
    }

    /// 端点作为默认模型要落进 SwiftData：启动时 `MainSplitView.loadSettings`
    /// 用的是库里那一行，只改 sidecar 的内存快照会在下次启动被覆盖回 DeepSeek。
    private func persistDefaultModel(_ selection: DefaultModelSelection) {
        let stored = (try? modelContext.fetch(FetchDescriptor<AppSettings>()))?.first
        let settings = stored ?? AppSettings()
        settings.modelSelection = selection
        modelContext.insert(settings)
        try? modelContext.save()
    }
}

// MARK: - 引导页的端点组装（纯函数，便于单测）

enum OnboardingEndpointBuilder {
    /// 路由名：优先用显示名；显示名为空时退到 Base URL 的主机名。
    ///
    /// 不做静默改名——路由名会进模型选择器的分组标题，也会成为 Keychain account
    /// 的一部分，用主机名兜底至少能让人认出「这是哪台机器」。
    static func routeID(displayName: String, baseURL: String) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let normalized = ModelEndpoint.normalizedRouteID(trimmed)
            // `normalizedRouteID` 只保留 ASCII；纯中文显示名会被压成兜底值 "provider"。
            // 这时退到主机名，避免所有中文命名都撞成同一个路由。
            if normalized != "provider" || trimmed.lowercased() == "provider" {
                return normalized
            }
        }
        if let host = URL(string: baseURL)?.host, !host.isEmpty {
            return ModelEndpoint.normalizedRouteID(host)
        }
        return "custom-endpoint"
    }

    static func endpoint(displayName: String,
                         baseURL: String,
                         modelID: String,
                         contextWindow: Int?,
                         apiKeyAccount: String?) -> ModelEndpoint {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let route = routeID(displayName: displayName, baseURL: baseURL)
        return ModelEndpoint(
            id: route,
            displayName: trimmedName.isEmpty ? route : trimmedName,
            baseURL: baseURL,
            models: [ModelSpec(id: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
                               contextWindow: contextWindow)],
            timeoutMs: nil,
            apiKeyAccount: apiKeyAccount,
            enabled: true
        )
    }

    static func selection(for endpoint: ModelEndpoint, modelID: String) -> DefaultModelSelection {
        DefaultModelSelection(
            providerID: ModelEndpoint.normalizedRouteID(endpoint.id),
            modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
