import Foundation
import Darwin
import CptyShim

/// 自管 PTY：forkpty 拉起 shell，master 端读写，SIGCHLD 回收，TIOCSWINSZ 调整尺寸。
/// 与 SwiftTerm 无关，可命令行单测；UI 层把 master 输出喂给终端视图。
public final class PseudoTerminal {
    public struct Config: Sendable {
        public var executablePath: String
        public var arguments: [String]
        public var workingDirectory: URL?
        /// nil = 沿用白名单后的当前环境（去除 DYLD_*）。
        public var environment: [String: String]?
        public var columns: Int
        public var rows: Int

        public init(executablePath: String = "/bin/zsh",
                    arguments: [String] = [],
                    workingDirectory: URL? = nil,
                    environment: [String: String]? = nil,
                    columns: Int = 100,
                    rows: Int = 40) {
            self.executablePath = executablePath
            self.arguments = arguments
            self.workingDirectory = workingDirectory
            self.environment = environment
            self.columns = columns
            self.rows = rows
        }
    }

    public private(set) var childPID: pid_t = -1
    public private(set) var slaveDevicePath: String?
    public private(set) var isRunning = false

    public var onOutput: ((Data) -> Void)?
    public var onExit: ((Int32) -> Void)?
    /// 写入失败/持续阻塞时的回调（在写队列上调用，实现方自己跳主线程）。
    public var onWriteError: ((String) -> Void)?

    private var masterFD: Int32 = -1
    private let queue = DispatchQueue(label: "com.cogniterm.pty")
    /// PTY 写入的专用串行队列。主线程只投递，绝不在这里阻塞 UI：
    /// 一次大段粘贴（几十 KB）在 PTY 缓冲满时会让 `write` 等程序读走才返回。
    private let writeQueue = DispatchQueue(label: "com.cogniterm.pty.write", qos: .userInitiated)
    /// 保护 `masterFD`：读队列负责回收/关闭，写队列要取 fd 写入。
    private let fdLock = NSLock()
    private var readSource: DispatchSourceRead?
    private var exited = false

    public init() {}

    public func launch(_ config: Config = Config()) throws {
        var windowSize = winsize(ws_row: UInt16(config.rows),
                                 ws_col: UInt16(config.columns),
                                 ws_xpixel: 0, ws_ypixel: 0)

        // argv
        let argvStrings = [config.executablePath] + config.arguments
        let cArgv = argvStrings.map { strdup($0) }
        defer { cArgv.forEach { free($0) } }
        var argv = cArgv + [nil]

        // envp（execve 需要；未显式给定时过滤掉 DYLD_* 注入）
        let env = config.environment ?? PseudoTerminal.sanitizedEnvironment()
        let cEnv = env.map { strdup("\($0.key)=\($0.value)") }
        defer { cEnv.forEach { free($0) } }
        var envp = cEnv + [nil]

        var masterFD: Int32 = -1
        let pid = forkpty(&masterFD, nil, nil, &windowSize)
        guard pid >= 0 else {
            throw POSIXError(POSIXError.Code(rawValue: errno) ?? .EAGAIN)
        }

        if pid == 0 {
            // 子进程
            if let cwd = config.workingDirectory {
                _ = chdir(cwd.path)
            }
            execve(config.executablePath, argv, envp)
            // 仅当 exec 失败到达这里
            _ = Darwin.exit(127)
        }

        // 父进程
        fdLock.lock()
        self.masterFD = masterFD
        fdLock.unlock()
        self.childPID = pid
        // 非阻塞写：`write` 在 PTY 缓冲满时返回 EAGAIN 而不是把写队列挂住。
        // 读侧由 DispatchSource 驱动，本来就只有可读时才回调，不受影响。
        let flags = fcntl(masterFD, F_GETFL)
        if flags >= 0 {
            _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(masterFD, F_GETPATH, &buffer) == 0 {
            self.slaveDevicePath = String(cString: buffer)
        }
        isRunning = true
        startReading(masterFD: masterFD)
    }

    /// 写入 PTY。**主线程只投递**：真正的写循环在专用串行队列上跑，
    /// 顺序与调用顺序一致（键盘、粘贴、注入命令共用这一条漏斗）。
    public func write(_ data: Data) {
        guard !data.isEmpty else { return }
        writeQueue.async { [weak self] in
            self?.writeOnQueue(data)
        }
    }

    /// 前台是否有作业占着终端（前台进程组 != shell 自己）。
    ///
    /// 这是注入门控的第二道门。`tcgetpgrp` 对 bash 是精确的；对 zsh 实测
    /// 有 1.0~1.6 秒的滞后（作业结束后要过一会儿才把前台组交还 shell），
    /// 所以门控只能「多等一会儿」，不能反向假设终端空闲。
    ///
    /// 查询失败（fd 已关、不是 tty）返回 false：宁可放行由调用方按其它门
    /// 判断，也不要因为一次查询失败把 agent 的命令永久卡在队列里。
    public var hasForegroundJob: Bool {
        fdLock.lock()
        let fd = masterFD
        fdLock.unlock()
        guard fd >= 0, childPID > 0 else { return false }
        let foreground = tcgetpgrp(fd)
        guard foreground > 0 else { return false }
        return foreground != childPID
    }

    public func sendInterrupt() {
        // 交给终端行规程生成 SIGINT（比直接 kill 更接近真实按键）。
        write(Data([0x03]))
    }

    public func setSize(columns: Int, rows: Int) {
        fdLock.lock()
        let fd = masterFD
        fdLock.unlock()
        guard fd >= 0 else { return }
        _ = dsh_set_winsize(fd, UInt16(rows), UInt16(columns))
    }

    /// 结束进程组：forkpty 的子进程是会话首进程，-pid 覆盖其整个进程组。
    public func terminate(signal: Int32 = SIGTERM) {
        guard childPID > 0 else { return }
        kill(-childPID, signal)
    }

    public func forceKill() {
        terminate(signal: SIGKILL)
    }

    // MARK: - private

    /// 在写队列上把整段数据写完。
    ///
    /// fd 是 O_NONBLOCK 的：PTY 缓冲满时 `write` 返回 EAGAIN，这里短睡后重试。
    /// 最多重试约 1 秒——再久说明终端确实不收（前台程序不读输入），继续等只会
    /// 让后面的键盘输入也堵在这条队列上，于是报错并丢弃剩余字节。
    private func writeOnQueue(_ data: Data) {
        var offset = 0
        var eagainRetries = 0
        let maxEAGAINRetries = 500 // 500 × 2ms ≈ 1s

        while offset < data.count {
            fdLock.lock()
            let fd = masterFD
            fdLock.unlock()
            guard fd >= 0 else { return } // 会话已结束：安静丢弃

            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            }

            if written > 0 {
                offset += written
                eagainRetries = 0
                continue
            }
            if written < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    eagainRetries += 1
                    if eagainRetries <= maxEAGAINRetries {
                        usleep(2_000)
                        continue
                    }
                    onWriteError?("PTY 写入持续阻塞（EAGAIN），已丢弃 \(data.count - offset) 字节")
                    return
                }
                onWriteError?("PTY 写入失败（errno \(errno)），已丢弃 \(data.count - offset) 字节")
                return
            }
            return // written == 0：不该发生，避免死循环
        }
    }

    private func startReading(masterFD: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let estimated = source.data
            var buffer = Data(count: estimated > 0 ? Int(estimated) : 4096)
            let byteCount = buffer.count
            let count = buffer.withUnsafeMutableBytes { ptr in
                Darwin.read(masterFD, ptr.baseAddress, byteCount)
            }
            if count > 0 {
                self.onOutput?(buffer.prefix(count))
            } else if count == 0 {
                // 会话首进程退出后 master 收到 EOF——在此沙箱中比进程信号源更可靠。
                self.readSource?.cancel()
                self.reap()
            }
        }
        readSource = source
        source.resume()
    }

    private func reap() {
        queue.async { [weak self] in
            guard let self, self.childPID > 0 else { return }
            var status: Int32 = 0
            while waitpid(self.childPID, &status, 0) == -1 && errno == EINTR {}
            self.handleExit(status: status)
        }
    }

    private func handleExit(status: Int32) {
        guard !exited else { return }
        exited = true
        isRunning = false
        readSource?.cancel()
        fdLock.lock()
        let fd = masterFD
        masterFD = -1
        fdLock.unlock()
        if fd >= 0 { close(fd) }
        let code: Int32
        if PseudoTerminal.wifExited(status) {
            code = PseudoTerminal.wExitStatus(status)
        } else if PseudoTerminal.wifSignaled(status) {
            code = 128 + PseudoTerminal.wTermSig(status)
        } else {
            code = -1
        }
        onExit?(code)
    }

    // wait 状态位（sys/wait.h 宏在 Swift 不可用，按位定义展开）。
    private static func wifExited(_ status: Int32) -> Bool { (status & 0o177) == 0 }
    private static func wExitStatus(_ status: Int32) -> Int32 { (status >> 8) & 0o377 }
    private static func wifSignaled(_ status: Int32) -> Bool {
        let core = status & 0o177
        return core != 0o177 && core != 0
    }
    private static func wTermSig(_ status: Int32) -> Int32 { status & 0o177 }

    private static func sanitizedEnvironment() -> [String: String] {
        ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("DYLD_")
        }
    }
}
