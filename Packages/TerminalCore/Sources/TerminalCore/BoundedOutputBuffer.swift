import Foundation

/// 有界输出缓冲：只保留输出的**开头**与**结尾**，中间被丢掉的部分用一条
/// 明确标记说明（而不是静默截断）。
///
/// 为什么需要它：审批卡的「在终端运行」会把 PTY 输出整段记下来准备回喂。
/// `cat 大文件`、`yes`、`find /` 能吐几百 MB，无界 String 拼接会把 App 的
/// 内存吃满，而且回喂给 agent 的 prompt 也装不下。保留头尾是因为两头才有
/// 诊断价值：开头有命令回显与最初几行报错，结尾有退出状态与最终结论。
///
/// 容量按字节计（默认 64KB），头尾各分一半。超出后覆盖尾部环形缓冲，
/// 丢弃量累计到 `droppedBytes`，渲染时插在头尾之间。
///
/// 线程模型：本身不加锁，调用方（`TerminalOutputPump`）在自己的锁里用它。
public struct BoundedOutputBuffer: Sendable {

    /// 默认容量（字节）。64KB ≈ 数千行普通输出，足够看清一条命令的头尾。
    public static let defaultCapacity = 64 * 1024

    private var head: [UInt8] = []
    /// 尾部环形缓冲。定长，覆盖写最老的字节。
    private var tail: [UInt8]
    private var tailCount = 0
    private var tailWriteIndex = 0
    private let headLimit: Int
    private let tailLimit: Int

    /// 被丢弃的字节数（只用于生成截断标记，不保证精确到 UTF-8 字符边界）。
    public private(set) var droppedBytes = 0

    public init(capacity: Int = BoundedOutputBuffer.defaultCapacity) {
        let clamped = max(capacity, 2)
        headLimit = clamped / 2
        tailLimit = clamped - headLimit
        tail = Array(repeating: 0, count: tailLimit)
    }

    public var capacity: Int { headLimit + tailLimit }
    public var isEmpty: Bool { head.isEmpty && tailCount == 0 }
    /// 当前实际保留的字节数（不含标记）。
    public var retainedBytes: Int { head.count + tailCount }

    public mutating func reset() {
        head.removeAll(keepingCapacity: true)
        tailCount = 0
        tailWriteIndex = 0
        droppedBytes = 0
    }

    public mutating func append(_ data: Data) {
        append(contentsOf: [UInt8](data))
    }

    public mutating func append(contentsOf bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }

        var cursor = 0
        if head.count < headLimit {
            let take = min(headLimit - head.count, bytes.count)
            head.append(contentsOf: bytes[0 ..< take])
            cursor = take
        }

        let remaining = bytes.count - cursor
        guard remaining > 0 else { return }

        if remaining >= tailLimit {
            // 整体超过尾部容量：旧尾巴全部作废，只留最后 tailLimit 字节。
            droppedBytes += tailCount + (remaining - tailLimit)
            tailCount = tailLimit
            tailWriteIndex = 0
            let start = bytes.count - tailLimit
            for index in 0 ..< tailLimit {
                tail[index] = bytes[start + index]
            }
            return
        }

        droppedBytes += max(0, tailCount + remaining - tailLimit)
        var index = cursor
        while index < bytes.count {
            tail[tailWriteIndex] = bytes[index]
            tailWriteIndex = (tailWriteIndex + 1) % tailLimit
            if tailCount < tailLimit { tailCount += 1 }
            index += 1
        }
    }

    /// 头 + 截断标记 + 尾。没有丢弃时就是原文。
    public func text() -> String {
        var out = headText
        if droppedBytes > 0 {
            out += "\n…（输出过长，已省略 \(droppedBytes) 字节）…\n"
        }
        out += tailText
        return out
    }

    // MARK: - 内部

    /// 头：按 UTF-8 解出来，剥掉末尾因切断产生的替换字符。
    ///
    /// 不按首字节长度反推（那样在"容量恰好切在一个 3 字节字符的第 2 个字节，
    /// 且前一个字符是 ASCII"时会残留两个孤立续字节）。解码后去掉 `U+FFFD`
    /// 对任何切法都成立。
    private var headText: String {
        var text = String(decoding: head, as: UTF8.self)
        while text.last == "\u{FFFD}" { text.removeLast() }
        return text
    }

    /// 尾：按写入顺序展开，剥掉开头不完整的字符。
    private var tailText: String {
        guard tailCount > 0 else { return "" }
        let start = (tailWriteIndex - tailCount + tailLimit) % tailLimit
        var bytes = [UInt8]()
        bytes.reserveCapacity(tailCount)
        for offset in 0 ..< tailCount {
            bytes.append(tail[(start + offset) % tailLimit])
        }
        var text = String(decoding: bytes, as: UTF8.self)
        while text.first == "\u{FFFD}" { text.removeFirst() }
        return text
    }
}
