import Foundation
import os

public enum SidecarState: String, Sendable, Equatable {
    case idle
    case starting
    case running
    case restarting
    case stopped
    case failed
}

public struct SidecarConfig: Sendable {
    public var executableURL: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var currentDirectoryURL: URL?
    /// stdin EOF 后等待 dsh 排空持久化的宽限时间。
    public var gracefulShutdownTimeout: TimeInterval
    public var maxRestarts: Int
    /// tool_call 关联缓存（分帧路径同步记录；见 AcpConnection.dispatch）。
    public var toolCallTracker: ToolCallTracker?

    public init(executableURL: URL,
                arguments: [String] = ["--profile", "acp"],
                environment: [String: String],
                currentDirectoryURL: URL? = nil,
                gracefulShutdownTimeout: TimeInterval = 5,
                maxRestarts: Int = 3,
                toolCallTracker: ToolCallTracker? = nil) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.currentDirectoryURL = currentDirectoryURL
        self.gracefulShutdownTimeout = gracefulShutdownTimeout
        self.maxRestarts = maxRestarts
        self.toolCallTracker = toolCallTracker
    }
}

/// Sidecar 生命周期监督：拉起、EOF 有界关闭、崩溃指数退避重启。
/// 重启恢复动作（session/list + resume）交给调用方注入，避免本层依赖会话语义。
public final class SidecarSupervisor: @unchecked Sendable {
    public private(set) var state: SidecarState = .idle {
        didSet { onStateChange?(state) }
    }
    public var onStateChange: ((SidecarState) -> Void)?
    public var onDiagnostic: ((String) -> Void)?
    /// 每次进程拉起后回调（首次启动与重启），调用方在此执行 initialize +
    /// session/resume（或 session/new）。
    ///
    /// `async throws` 且**在 `spawn` 内被等待**：握手成功之前 supervisor 不会把
    /// 控制权交还给 `start()`/重启循环。旧实现用 `Task { await onReady }` 甩出去，
    /// 重启后调用方还在用旧 client、UI 也仍显示「已连接」——正是要修的故障。
    /// 抛错表示这次拉起不可用：spawn 会终止进程并把 state 置为 failed，不再重试。
    public var onReady: ((DshAcpClient) async throws -> Void)?
    /// 崩溃事件（restartCount 已递增）。
    public var onCrash: ((Int, Int32?) -> Void)?

    private let config: SidecarConfig
    private let stateLock = OSAllocatedUnfairLock()
    private var transport: ProcessTransport?
    private var client: DshAcpClient?
    private var serverHandler: ServerRequestHandler?
    private var restartCount = 0
    private var intentionalStop = false
    /// 进程起来了但握手失败。与「崩溃」分开：崩溃按指数退避重试，握手失败
    /// 重试同一个二进制只会得到同样的结果（缺凭据/缺配置），直接停在 failed。
    private var setupFailed = false

    public init(config: SidecarConfig) {
        self.config = config
    }

    @discardableResult
    public func start(serverHandler: ServerRequestHandler? = nil) async throws -> DshAcpClient {
        stateLock.withLock {
            intentionalStop = false
            setupFailed = false
            restartCount = 0
            self.serverHandler = serverHandler
        }
        return try await spawn(serverHandler: serverHandler)
    }

    private func spawn(serverHandler: ServerRequestHandler?) async throws -> DshAcpClient {
        state = (restartCount == 0) ? .starting : .restarting
        let transport = ProcessTransport(config: .init(
            executableURL: config.executableURL,
            arguments: config.arguments,
            environment: config.environment,
            currentDirectoryURL: config.currentDirectoryURL
        ))
        let client = DshAcpClient(transport: transport, toolCallTracker: config.toolCallTracker)
        transport.onDiagnostic = { [weak self] line in self?.onDiagnostic?(line) }

        let observedClient = client
        transport.onEnded = { [weak self] in
            self?.handleExit(client: observedClient)
        }

        try await client.start(serverHandler: serverHandler)
        self.transport = transport
        self.client = client
        state = .running
        do {
            // 等握手完成再返回：调用方拿到的 client 一定是可用的，UI 也在
            // onReady 里显式置为 ready（不能只靠 state == .running 推断已连接）。
            try await onReady?(client)
        } catch {
            // 进程起来了但会话建不出来：留住进程只会留下一个没人管的 node。
            stateLock.withLock { setupFailed = true }
            transport.terminate()
            state = .failed
            throw error
        }
        return client
    }

    private func handleExit(client: DshAcpClient) {
        let (intentional, count, setupFailed) = stateLock.withLock {
            (intentionalStop, restartCount, self.setupFailed)
        }

        guard !intentional else {
            state = .stopped
            return
        }

        // 握手失败已经由 spawn 置为 failed：这里的退出是终止自己拉起的进程，
        // 不能再当崩溃走一轮退避重启（否则会无限重启同一个必然失败的配置）。
        guard !setupFailed else {
            state = .failed
            return
        }

        onCrash?(count + 1, nil)

        guard count < config.maxRestarts else {
            state = .failed
            return
        }

        let backoff = pow(2.0, Double(count)) // 1s, 2s, 4s...
        stateLock.withLock {
            restartCount = count + 1
        }
        // 退避期间也必须是 restarting：state 还停在 .running 的话，界面会把
        // 「进程没了、正在等重启」显示成「已连接」。
        state = .restarting

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            guard let self else { return }
            do {
                _ = try await self.spawn(serverHandler: self.serverHandler)
            } catch {
                self.state = .failed
            }
        }
    }

    /// 有界关闭序列：stdin EOF → 等待排空 → SIGTERM →（更极端时由调用方 SIGKILL）。
    public func gracefulShutdown() async {
        stateLock.withLock {
            intentionalStop = true
        }

        await client?.gracefulShutdown()

        let deadline = Date().addingTimeInterval(config.gracefulShutdownTimeout)
        while state != .stopped, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if state != .stopped {
            transport?.terminate()
            state = .stopped
        }
    }

    public func forceTerminate() {
        stateLock.withLock {
            intentionalStop = true
        }
        transport?.terminate()
        state = .stopped
    }
}
