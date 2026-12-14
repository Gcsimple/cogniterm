import XCTest
@testable import CogniTerm
import AcpClient

/// 稳定性底座 A 的纯逻辑回归：supervisor 状态映射、prompt 有界队列、终端回喂幂等键。
///
/// 这些是崩溃重启恢复里最容易「看起来对」的部分——状态映射错了会让界面在
/// 重连期间显示「已连接」，队列无界会吞掉用户消息，幂等键少了会让同一段
/// 终端输出被回喂两次。它们不依赖真实 node/dsh，测试环境（macOS + Xcode）
/// 直接跑即可。
@MainActor
final class SidecarRecoveryTests: XCTestCase {

    // MARK: - supervisor 状态 → 界面状态

    /// 全量映射：每个 supervisor 状态都有确定的界面状态，且**永远不直接给
    /// `ready`**（ready 只能由 establish 在 initialize + session/resume 之后置）。
    ///
    /// 原故障：崩溃重启后 state 变回 `.running`，界面据此仍显示「已连接」，
    /// 而此刻新 client 还没 initialize、也没有会话，用户发消息必然失败。
    func testSupervisorStateMappingNeverReportsConnectedDuringRestart() {
        XCTAssertEqual(SidecarService.uiStatus(for: .idle, hasSession: false), .stopped)
        XCTAssertEqual(SidecarService.uiStatus(for: .stopped, hasSession: true), .stopped)
        XCTAssertEqual(SidecarService.uiStatus(for: .starting, hasSession: false), .starting)
        XCTAssertEqual(SidecarService.uiStatus(for: .restarting, hasSession: true), .restarting)

        // 进程起来了 ≠ 会话接上了。
        XCTAssertEqual(SidecarService.uiStatus(for: .running, hasSession: false), .starting)
        XCTAssertEqual(SidecarService.uiStatus(for: .running, hasSession: true), .restarting)

        if case .failed = SidecarService.uiStatus(for: .failed, hasSession: true) {
            // ok
        } else {
            XCTFail("failed 必须映射成 failed")
        }

        let allStates: [SidecarState] = [.idle, .starting, .running, .restarting, .stopped, .failed]
        for state in allStates {
            XCTAssertNotEqual(SidecarService.uiStatus(for: state, hasSession: false), .ready,
                              "\(state) 不能在握手完成前显示已连接")
            XCTAssertNotEqual(SidecarService.uiStatus(for: state, hasSession: true), .ready,
                              "\(state) 不能在握手完成前显示已连接")
        }
    }

    // MARK: - 有界队列

    /// 容量、顺序与显式拒绝：满了就返回 false（由调用方告诉用户没发出），
    /// 绝不静默丢弃或无限增长。
    func testPromptQueueIsBoundedAndFIFO() {
        var queue = PromptQueue(capacity: 2)
        XCTAssertTrue(queue.enqueue(QueuedPrompt(text: "第一条")))
        XCTAssertTrue(queue.enqueue(QueuedPrompt(text: "第二条")))
        XCTAssertTrue(queue.isFull)
        XCTAssertFalse(queue.enqueue(QueuedPrompt(text: "第三条")),
                       "队列满必须明确拒绝")
        XCTAssertEqual(queue.count, 2)

        XCTAssertEqual(queue.dequeue()?.text, "第一条")
        XCTAssertEqual(queue.dequeue()?.text, "第二条")
        XCTAssertNil(queue.dequeue())
        XCTAssertTrue(queue.isEmpty)
    }

    /// 清空排队（停止/切换会话/重连失败）后队列必须真的空，且可以继续入队。
    func testPromptQueueRemoveAllKeepsCapacityUsable() {
        var queue = PromptQueue(capacity: SidecarService.promptQueueLimit)
        for index in 0..<SidecarService.promptQueueLimit {
            XCTAssertTrue(queue.enqueue(QueuedPrompt(text: "消息 \(index)")))
        }
        XCTAssertFalse(queue.enqueue(QueuedPrompt(text: "溢出")))

        queue.removeAll()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(queue.enqueue(QueuedPrompt(text: "重新开始")))
    }

    // MARK: - 终端回喂幂等键

    /// 同命令同输出 → 同键；命令或输出任一不同 → 不同键。
    /// 命令与输出之间有 0 字节分隔，边界拼接不能撞键。
    func testTerminalFeedbackKeyDeduplicatesOnlyIdenticalPairs() {
        let key = SidecarService.terminalFeedbackKey(command: "ls -la", output: "a\nb")
        XCTAssertEqual(key, SidecarService.terminalFeedbackKey(command: "ls -la", output: "a\nb"))
        XCTAssertEqual(key.count, 64, "SHA-256 十六进制长度")
        XCTAssertNotEqual(key, SidecarService.terminalFeedbackKey(command: "ls -la", output: "a\nc"))
        XCTAssertNotEqual(key, SidecarService.terminalFeedbackKey(command: "ls", output: "a\nb"))
        XCTAssertNotEqual(SidecarService.terminalFeedbackKey(command: "ab", output: "c"),
                          SidecarService.terminalFeedbackKey(command: "a", output: "bc"))
    }

    // MARK: - 文案

    func testDurationTextIsHumanReadable() {
        XCTAssertEqual(SidecarService.durationText(45), "45 秒")
        XCTAssertEqual(SidecarService.durationText(120), "2 分钟")
        XCTAssertEqual(SidecarService.durationText(630), "10 分 30 秒")
    }
}
