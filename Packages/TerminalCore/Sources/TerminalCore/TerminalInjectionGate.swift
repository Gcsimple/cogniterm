import Foundation

/// 为什么现在不能把 agent 的命令写进 PTY。
///
/// agent 的命令是「替用户敲一行并回车」，一旦终端里正停着别的东西，这行文本
/// 就会打进那个程序（vim 的插入模式、ssh 的密码提示、前台构建的交互询问），
/// 后果从"命令没跑成"到"把文件内容改坏"都有可能。所以注入前必须过三道门，
/// 不满足就排队，而不是硬写。
public enum TerminalInjectionBlock: Equatable, Sendable {
    /// 用户已经敲了一半、还没按回车的那一行。直接注入会把两行拼在一起。
    case unsubmittedInput
    /// 终端前台不是 shell 自己，而是某个作业（vim / ssh / 构建 / tail -f…）。
    case foregroundJob
    /// App 自己正在捕获上一条命令的输出。
    case capturingOutput

    /// 给界面看的短句（「终端正忙：…」的冒号后面）。
    public var userMessage: String {
        switch self {
        case .unsubmittedInput:
            return "你正在输入一行还没提交的命令"
        case .foregroundJob:
            return "终端里有前台程序在运行"
        case .capturingOutput:
            return "上一条命令的输出还在收集中"
        }
    }
}

/// 三道门的纯判定。输入全部由调用方给，便于单测；真机上的
/// 前台作业判定（`tcgetpgrp`）行为另见 `PseudoTerminal.hasForegroundJob`。
public enum TerminalInjectionGate {

    /// 返回 nil = 可以注入。优先级按"最容易让用户困惑"排：捕获中、半行输入、
    /// 前台作业。UI 只需要一个原因，排在前面的是当下最直接的那个。
    public static func block(hasUnsubmittedInput: Bool,
                             hasForegroundJob: Bool,
                             isCapturingOutput: Bool) -> TerminalInjectionBlock? {
        if isCapturingOutput { return .capturingOutput }
        if hasUnsubmittedInput { return .unsubmittedInput }
        if hasForegroundJob { return .foregroundJob }
        return nil
    }
}

/// 有界 FIFO。
///
/// 满了**拒绝新元素**而不是丢最老的：排队里的每一条都是用户刚批准过的命令，
/// 静默丢掉一条比明确拒绝更难查（用户看到批准成功、命令却没跑）。
public struct BoundedQueue<Element> {

    public let capacity: Int
    private var storage: [Element] = []

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    public var isFull: Bool { storage.count >= capacity }
    /// 快照（按入队顺序）。取消队列时用来逐个回调，避免漏掉任何人。
    public var elements: [Element] { storage }

    /// 返回 false = 队满，未入队。
    @discardableResult
    public mutating func enqueue(_ element: Element) -> Bool {
        guard !isFull else { return false }
        storage.append(element)
        return true
    }

    public mutating func dequeue() -> Element? {
        guard !storage.isEmpty else { return nil }
        return storage.removeFirst()
    }

    public mutating func removeAll() {
        storage.removeAll()
    }
}
