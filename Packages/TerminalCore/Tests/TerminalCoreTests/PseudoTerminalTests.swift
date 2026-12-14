import XCTest
@testable import TerminalCore

final class PseudoTerminalTests: XCTestCase {

    func testRunsCommandCapturesOutputAndExitCode() {
        let pty = PseudoTerminal()
        let output = NSMutableData()
        let exited = expectation(description: "子进程退出")

        pty.onOutput = { chunk in
            output.append(chunk)
        }
        pty.onExit = { code in
            XCTAssertEqual(code, 7)
            exited.fulfill()
        }

        XCTAssertNoThrow(try pty.launch(.init(
            executablePath: "/bin/zsh",
            arguments: ["-c", "echo DSH_PTY_OK; exit 7"],
            columns: 120, rows: 40
        )))

        wait(for: [exited], timeout: 5)
        let text = String(data: output as Data, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("DSH_PTY_OK"), "应收到 PTY 回显，实际：\(text.debugDescription)")
        XCTAssertFalse(pty.isRunning)
    }

    func testResizeAndProcessGroupTermination() {
        let pty = PseudoTerminal()
        let exited = expectation(description: "sleep 被杀掉")
        pty.onExit = { code in
            // 被 SIGTERM 结束：128+15
            XCTAssertEqual(code, 143)
            exited.fulfill()
        }

        XCTAssertNoThrow(try pty.launch(.init(
            executablePath: "/bin/zsh",
            arguments: ["-c", "sleep 30"]
        )))

        pty.setSize(columns: 160, rows: 48)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            pty.terminate()
        }
        wait(for: [exited], timeout: 5)
    }

    func testSendInterruptWritesETX() {
        // 用 cat 验证 Ctrl-C：cat 收到 SIGINT 退出，shell 随后结束。
        let pty = PseudoTerminal()
        let exited = expectation(description: "cat 被 SIGINT 中断后 shell 退出")
        pty.onExit = { _ in exited.fulfill() }

        XCTAssertNoThrow(try pty.launch(.init(
            executablePath: "/bin/zsh",
            arguments: ["-c", "cat; exit 0"]
        )))

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            pty.sendInterrupt()
        }
        wait(for: [exited], timeout: 5)
    }

    /// 写入走专用串行队列：连续两次投递必须按顺序到达子进程。
    func testWritesAreDeliveredInSubmissionOrder() {
        let pty = PseudoTerminal()
        let output = NSMutableData()
        let exited = expectation(description: "子进程收到两次写入")
        pty.onOutput = { output.append($0) }
        pty.onExit = { _ in exited.fulfill() }

        XCTAssertNoThrow(try pty.launch(.init(
            executablePath: "/bin/zsh",
            arguments: ["-c", #"read a; read b; printf 'GOT=%s,%s\n' "$a" "$b""#]
        )))

        pty.write(Data("one\n".utf8))
        pty.write(Data("two\n".utf8))
        wait(for: [exited], timeout: 5)

        let text = String(decoding: output as Data, as: UTF8.self)
        XCTAssertTrue(text.contains("GOT=one,two"), "写入顺序必须保持，实际：\(text.debugDescription)")
    }

    /// 非阻塞写 + EAGAIN 重试：一次写入超过 PTY 内核缓冲的数据也不能丢。
    /// 先把行规程切 raw，否则 canonical 模式会等换行、`head -c` 永远拿不满。
    func testLargeNonBlockingWriteCompletesWithoutDroppingBytes() {
        let pty = PseudoTerminal()
        let output = NSMutableData()
        let exited = expectation(description: "head 读满后退出")
        pty.onOutput = { output.append($0) }
        pty.onExit = { _ in exited.fulfill() }

        XCTAssertNoThrow(try pty.launch(.init(
            executablePath: "/bin/zsh",
            arguments: ["-c", "stty raw -echo; head -c 32768 > /dev/null; printf 'DONE\\n'"]
        )))

        // 等 stty 生效再写，避免前几个字节走 canonical 处理。
        usleep(400_000)
        pty.write(Data(repeating: 0x41, count: 32_768))
        wait(for: [exited], timeout: 10)

        let text = String(decoding: output as Data, as: UTF8.self)
        XCTAssertTrue(text.contains("DONE"), "大段写入应完整送达，实际：\(text.debugDescription)")
    }
}
