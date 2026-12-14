import Foundation
import Combine

/// 菜单 / 快捷键 → 视图的一次性指令中转。
///
/// 为什么需要它：Scene 级 `.commands` 够不到 `MainSplitView` 的 `@State`
/// （比如「新建 SSH 会话」的 sheet 是否展开）。这和 `TerminalFocus`、
/// `TerminalQuoteStore` 是同一类问题——**菜单在视图树之外**，
/// 单例 + `@Published` 仍然是最短路径（环境值跨不过 Scene 边界）。
///
/// 为什么用自增计数而不是 Bool：同一指令连按两次不该被合并成一次。
/// 视图侧用 `onChange` 消费计数，消费完**不需要复位**——复位反而会丢掉
/// 「连点两下」里的第二下。搜索是唯一例外：它可能落在侧栏未挂载的时候，
/// 所以用「待处理标记 + 消费」而不是计数（见 `searchRequestPending`）。
@MainActor
final class AppCommandCenter: ObservableObject {
    static let shared = AppCommandCenter()
    private init() {}

    /// ⇧⌘N：请求打开「新建 SSH 会话」表单。
    @Published private(set) var newSSHSessionRequests = 0

    /// ⌘N：新建会话（同一连接上换一个空上下文，不重连）。
    ///
    /// 放在这里而不是菜单里直接调 `SidecarService.newSession()`：新建会话之后
    /// 视图侧还要收拢焦点、清掉侧栏选择，这些 @State 只有 MainSplitView 有。
    @Published private(set) var newSessionRequests = 0

    /// ⌥⌘F：打开「最近会话」搜索。搜索框在侧栏的弹层里，菜单够不到它的 @State。
    ///
    /// 用「待处理标记」而不是计数器：侧栏可能处于隐藏状态（视图未挂载），
    /// 计数器变化在挂载时不会被补发，搜索就静默丢掉了；标记则由真正打开
    /// 弹层的 SidebarView 消费（`consumeSearchRequest`），与挂载顺序无关。
    @Published private(set) var searchRequestPending = false

    /// ⌘L：把键盘焦点交给输入框（空会话的 CTA 走同一条指令）。
    @Published private(set) var focusComposerRequests = 0

    func requestNewSSHSession() {
        newSSHSessionRequests += 1
    }

    func requestNewSession() {
        newSessionRequests += 1
    }

    func requestSearch() {
        searchRequestPending = true
    }

    /// 由 SidebarView 在真正拉起搜索弹层时调用（只消费一次）。
    func consumeSearchRequest() {
        searchRequestPending = false
    }

    func requestFocusComposer() {
        focusComposerRequests += 1
    }
}
