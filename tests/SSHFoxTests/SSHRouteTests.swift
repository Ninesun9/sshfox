import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class SSHRouteTests: XCTestCase {
    // 验证没有配置跳板时返回空列表。
    func testDirectConnectionReturnsNoGateways() throws {
        let target = SSHHost(
            name: "target",
            hostname: "target.example.com",
            username: "target-user"
        )

        let gateways = try SSHRoute.gateways(
            for: target,
            hosts: [target]
        )

        XCTAssertTrue(gateways.isEmpty)
    }

    // 验证两跳链路按照由外向内的顺序返回。
    func testTwoHopRouteReturnsGatewaysFromOuterToInner() throws {
        var outerGateway = SSHHost(
            name: "outer",
            hostname: "outer.example.com",
            username: "outer-user"
        )
        var innerGateway = SSHHost(
            name: "inner",
            hostname: "inner.example.com",
            username: "inner-user"
        )
        var target = SSHHost(
            name: "target",
            hostname: "target.example.com",
            username: "target-user"
        )

        outerGateway.hostPublicKeys = ["mock"]
        innerGateway.hostPublicKeys = ["mock"]
        innerGateway.jumpHostID = outerGateway.id
        target.jumpHostID = innerGateway.id

        let gateways = try SSHRoute.gateways(
            for: target,
            hosts: [target, innerGateway, outerGateway]
        )

        XCTAssertEqual(gateways.map(\.id), [outerGateway.id, innerGateway.id])
    }

    // 验证目标主机将自身设置为跳板时会被拒绝。
    func testTargetSelfLoopThrows() {
        var target = SSHHost(
            name: "target",
            hostname: "target.example.com",
            username: "target-user"
        )
        target.jumpHostID = target.id

        XCTAssertThrowsError(
            try SSHRoute.gateways(
                for: target,
                hosts: [target]
            )
        )
    }

    // 验证跳板之间形成环时会被拒绝。
    func testGatewayCycleThrows() {
        var firstGateway = SSHHost(
            name: "first",
            hostname: "first.example.com",
            username: "first-user"
        )
        var secondGateway = SSHHost(
            name: "second",
            hostname: "second.example.com",
            username: "second-user"
        )
        var target = SSHHost(
            name: "target",
            hostname: "target.example.com",
            username: "target-user"
        )

        firstGateway.hostPublicKeys = ["mock"]
        secondGateway.hostPublicKeys = ["mock"]
        firstGateway.jumpHostID = secondGateway.id
        secondGateway.jumpHostID = firstGateway.id
        target.jumpHostID = firstGateway.id

        XCTAssertThrowsError(
            try SSHRoute.gateways(
                for: target,
                hosts: [target, firstGateway, secondGateway]
            )
        )
    }

    // 验证路由引用的中间跳板被删除后不会建立连接。
    func testDeletedIntermediateGatewayThrows() {
        var outerGateway = SSHHost(
            name: "outer",
            hostname: "outer.example.com",
            username: "outer-user"
        )
        var middleGateway = SSHHost(
            name: "middle",
            hostname: "middle.example.com",
            username: "middle-user"
        )
        var target = SSHHost(
            name: "target",
            hostname: "target.example.com",
            username: "target-user"
        )

        outerGateway.hostPublicKeys = ["mock"]
        middleGateway.hostPublicKeys = ["mock"]
        middleGateway.jumpHostID = outerGateway.id
        target.jumpHostID = middleGateway.id

        XCTAssertThrowsError(
            try SSHRoute.gateways(
                for: target,
                hosts: [target, outerGateway]
            )
        )
    }

    // 验证没有受信任主机密钥的跳板会被拒绝。
    func testUntrustedGatewayThrows() {
        let gateway = SSHHost(
            name: "gateway",
            hostname: "gateway.example.com",
            username: "gateway-user"
        )
        var target = SSHHost(
            name: "target",
            hostname: "target.example.com",
            username: "target-user"
        )
        target.jumpHostID = gateway.id

        XCTAssertThrowsError(
            try SSHRoute.gateways(
                for: target,
                hosts: [target, gateway]
            )
        )
    }

    func testDestinationSyntax() {
        for valid in ["localhost", "db-1.private.", "127.0.0.1", "::1", "2001:db8::7"] {
            XCTAssertTrue(ForwardRule.validDestination(valid), valid)
        }
        for bad in ["", "db..local", "db..", "db:22", "256.0.0.1", "a\0b", "http://db", "[::1]", "db\n", "-db", String(repeating: "a", count: 64)] {
            XCTAssertFalse(ForwardRule.validDestination(bad), bad)
        }
    }

    func testPortLimitsAndReverseTarget() {
        var rule = ForwardRule(hostID: UUID(), reverse: false, listenPort: 8080, destination: "db.internal", targetPort: 443)
        XCTAssertTrue(rule.valid)
        rule.reverse = true
        XCTAssertFalse(rule.valid)
        rule.destination = "127.0.0.1"
        XCTAssertTrue(rule.valid)
        rule.targetPort = 65536
        XCTAssertFalse(rule.valid)
        rule.targetPort = 80
        rule.listenPort = 0
        XCTAssertFalse(rule.valid)
    }
}
