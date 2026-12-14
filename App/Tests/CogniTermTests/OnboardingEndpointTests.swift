import XCTest
import Persistence
@testable import CogniTerm

/// 首启引导里「自定义端点」的组装规则。
///
/// 这些值会同时决定三件用户可见的事：模型选择器里的 provider 分组名、
/// Keychain 的 account、以及启动时 `DSH_COGNITERM_PROVIDER` 指向的路由。
/// 拼错任何一处都不会报错，只会表现为「端点保存了但模型选择器里没有」。
final class OnboardingEndpointTests: XCTestCase {

    /// 有显示名就用显示名做路由（小写连字符）。
    func testRoutePrefersDisplayName() {
        XCTAssertEqual(
            OnboardingEndpointBuilder.routeID(
                displayName: "Local Qwen 3.8",
                baseURL: "http://localhost:8000/v1"
            ),
            "local-qwen-3-8"
        )
    }

    /// 显示名为空时退到主机名，而不是落成无意义的 `provider`。
    func testRouteFallsBackToHost() {
        XCTAssertEqual(
            OnboardingEndpointBuilder.routeID(
                displayName: "   ",
                baseURL: "http://192.168.1.8:8000/v1"
            ),
            "192-168-1-8"
        )
    }

    /// 纯中文显示名会被 `normalizedRouteID` 压成 "provider"：同样退到主机名，
    /// 否则所有中文命名的端点都会撞同一个路由。
    func testRouteFallsBackToHostForNonASCIIOnlyName() {
        XCTAssertEqual(
            OnboardingEndpointBuilder.routeID(
                displayName: "本地模型",
                baseURL: "http://localhost:8000/v1"
            ),
            "localhost"
        )
    }

    /// 组装出的端点必须能在 patch 里落地，并且默认模型二元组与路由一致。
    func testEndpointIsUsableAndSelectionMatchesRoute() {
        let endpoint = OnboardingEndpointBuilder.endpoint(
            displayName: "Local Qwen",
            baseURL: "http://localhost:8000/v1",
            modelID: " qwen3.8-27b ",
            contextWindow: 131_072,
            apiKeyAccount: nil
        )

        XCTAssertTrue(endpoint.isUsable)
        XCTAssertEqual(endpoint.id, "local-qwen")
        XCTAssertEqual(endpoint.models.first?.id, "qwen3.8-27b")
        XCTAssertEqual(endpoint.models.first?.contextWindow, 131_072)

        let selection = OnboardingEndpointBuilder.selection(for: endpoint, modelID: "qwen3.8-27b")
        XCTAssertEqual(selection.providerID, endpoint.id)
        XCTAssertEqual(selection.modelID, "qwen3.8-27b")
    }

    /// 空模型 id 的端点不可用：保存按钮在界面上也会被禁用。
    func testEmptyModelIsNotUsable() {
        let endpoint = OnboardingEndpointBuilder.endpoint(
            displayName: "本地 Qwen",
            baseURL: "http://localhost:8000/v1",
            modelID: "  ",
            contextWindow: nil,
            apiKeyAccount: nil
        )
        XCTAssertFalse(endpoint.isUsable)
    }
}
