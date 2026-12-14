import XCTest
@testable import TerminalCore

final class BoundedOutputBufferTests: XCTestCase {

    func testDataUnderCapacityIsLossless() {
        var buffer = BoundedOutputBuffer(capacity: 64)
        buffer.append(Data("hello\nworld\n".utf8))
        XCTAssertEqual(buffer.text(), "hello\nworld\n")
        XCTAssertEqual(buffer.droppedBytes, 0)
        XCTAssertFalse(buffer.isEmpty)
    }

    func testOverCapacityKeepsHeadAndTailAndMarksTheGap() {
        var buffer = BoundedOutputBuffer(capacity: 100) // 头 50 / 尾 50
        let head = String(repeating: "H", count: 50)
        let middle = String(repeating: "M", count: 200)
        let tail = String(repeating: "T", count: 50)
        buffer.append(Data((head + middle + tail).utf8))

        let text = buffer.text()
        XCTAssertTrue(text.hasPrefix(head), "开头必须原样保留")
        XCTAssertTrue(text.hasSuffix(tail), "结尾必须原样保留")
        XCTAssertTrue(text.contains("已省略"), "中间被丢弃时必须显式标记，实际：\(text)")
        XCTAssertFalse(text.contains("MM"), "中间内容不应残留")
        XCTAssertGreaterThan(buffer.droppedBytes, 0)
        // 保留量不超过容量（标记本身额外占几十字节）。
        XCTAssertLessThanOrEqual(buffer.retainedBytes, buffer.capacity)
    }

    func testTruncationNeverSplitsUTF8Characters() {
        var buffer = BoundedOutputBuffer(capacity: 8) // 头 4 / 尾 4
        buffer.append(Data("你好世界".utf8)) // 每个汉字 3 字节，共 12 字节

        let text = buffer.text()
        XCTAssertFalse(text.contains("\u{FFFD}"), "截断不能产生半个字符，实际：\(text)")
        XCTAssertTrue(text.hasPrefix("你"), "完整字符可以保留")
        XCTAssertTrue(text.hasSuffix("界"), "尾部完整字符可以保留")
        XCTAssertTrue(text.contains("已省略"))
    }

    func testResetClearsRetainedAndDroppedCounters() {
        var buffer = BoundedOutputBuffer(capacity: 8)
        buffer.append(Data(repeating: 0x41, count: 100))
        buffer.reset()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.droppedBytes, 0)
        XCTAssertEqual(buffer.text(), "")
    }

    func testIncrementalAppendsAcrossManyChunksStayBounded() {
        var buffer = BoundedOutputBuffer(capacity: 32)
        for index in 0 ..< 100 {
            buffer.append(Data("chunk-\(index);".utf8))
        }
        XCTAssertLessThanOrEqual(buffer.retainedBytes, buffer.capacity)
        XCTAssertGreaterThan(buffer.droppedBytes, 0)
        XCTAssertTrue(buffer.text().contains("已省略"))
    }
}

final class TerminalInjectionGateTests: XCTestCase {

    func testIdleTerminalAllowsInjection() {
        XCTAssertNil(TerminalInjectionGate.block(hasUnsubmittedInput: false,
                                                 hasForegroundJob: false,
                                                 isCapturingOutput: false))
    }

    func testEachBlockerIsReported() {
        XCTAssertEqual(TerminalInjectionGate.block(hasUnsubmittedInput: true,
                                                   hasForegroundJob: false,
                                                   isCapturingOutput: false),
                       TerminalInjectionBlock.unsubmittedInput)
        XCTAssertEqual(TerminalInjectionGate.block(hasUnsubmittedInput: false,
                                                   hasForegroundJob: true,
                                                   isCapturingOutput: false),
                       TerminalInjectionBlock.foregroundJob)
        XCTAssertEqual(TerminalInjectionGate.block(hasUnsubmittedInput: false,
                                                   hasForegroundJob: false,
                                                   isCapturingOutput: true),
                       TerminalInjectionBlock.capturingOutput)
    }

    func testCaptureOutranksInputAndForegroundJob() {
        XCTAssertEqual(TerminalInjectionGate.block(hasUnsubmittedInput: true,
                                                   hasForegroundJob: true,
                                                   isCapturingOutput: true),
                       TerminalInjectionBlock.capturingOutput)
        XCTAssertEqual(TerminalInjectionGate.block(hasUnsubmittedInput: true,
                                                   hasForegroundJob: true,
                                                   isCapturingOutput: false),
                       TerminalInjectionBlock.unsubmittedInput)
    }

    func testBlockCarriesUserFacingMessage() {
        XCTAssertFalse(TerminalInjectionBlock.unsubmittedInput.userMessage.isEmpty)
        XCTAssertFalse(TerminalInjectionBlock.foregroundJob.userMessage.isEmpty)
        XCTAssertFalse(TerminalInjectionBlock.capturingOutput.userMessage.isEmpty)
    }
}

final class BoundedQueueTests: XCTestCase {

    func testQueueIsFIFO() {
        var queue = BoundedQueue<Int>(capacity: 3)
        XCTAssertTrue(queue.enqueue(1))
        XCTAssertTrue(queue.enqueue(2))
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(queue.dequeue(), 1)
        XCTAssertEqual(queue.dequeue(), 2)
        XCTAssertNil(queue.dequeue())
        XCTAssertTrue(queue.isEmpty)
    }

    func testQueueRejectsWhenFullWithoutDroppingExistingEntries() {
        var queue = BoundedQueue<String>(capacity: 2)
        XCTAssertTrue(queue.enqueue("a"))
        XCTAssertTrue(queue.enqueue("b"))
        XCTAssertTrue(queue.isFull)
        XCTAssertFalse(queue.enqueue("c"), "队满必须明确拒绝")
        XCTAssertEqual(queue.elements, ["a", "b"], "已入队的命令不能被静默挤掉")
    }

    func testQueueRemoveAllReportsElementsForCancellationCallbacks() {
        var queue = BoundedQueue<String>(capacity: 4)
        _ = queue.enqueue("a")
        _ = queue.enqueue("b")
        let snapshot = queue.elements
        queue.removeAll()
        XCTAssertEqual(snapshot, ["a", "b"])
        XCTAssertTrue(queue.isEmpty)
    }
}
