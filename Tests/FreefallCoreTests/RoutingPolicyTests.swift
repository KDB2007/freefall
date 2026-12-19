import XCTest
@testable import FreefallCore

final class RoutingPolicyTests: XCTestCase {

    // MARK: - decide

    func testDisabledAlwaysStandard() {
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(), enabled: false), .standard)
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(consecutiveFailures: 3), enabled: false), .standard)
    }

    func testCleanEvidenceUsesFastTier() {
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(), enabled: true), .fast)
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(lastTurnMs: 5_000), enabled: true), .fast)
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(lastTurnMs: RoutingPolicy.slowTurnThresholdMs), enabled: true), .fast)
    }

    func testFailureEscalates() {
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(consecutiveFailures: 1), enabled: true), .escalated)
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(consecutiveFailures: 2, lastTurnMs: 1_000), enabled: true), .escalated)
    }

    func testStepLimitEscalates() {
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(lastTaskHitStepLimit: true), enabled: true), .escalated)
    }

    func testSlowPreviousTurnStaysStandard() {
        let slow = RoutingPolicy.slowTurnThresholdMs + 1
        XCTAssertEqual(RoutingPolicy.decide(evidence: RoutingEvidence(lastTurnMs: slow), enabled: true), .standard)
    }

    func testEscalationBeatsSlowTurn() {
        let evidence = RoutingEvidence(consecutiveFailures: 1, lastTurnMs: RoutingPolicy.slowTurnThresholdMs + 60_000)
        XCTAssertEqual(RoutingPolicy.decide(evidence: evidence, enabled: true), .escalated)
    }

    // MARK: - resolveModel

    func testResolveFastFallsBackToStandardWhenUnset() {
        XCTAssertEqual(RoutingPolicy.resolveModel(tier: .fast, standardModel: "haiku", fastModel: ""), "haiku")
        XCTAssertEqual(RoutingPolicy.resolveModel(tier: .fast, standardModel: "haiku", fastModel: "  "), "haiku")
    }

    func testResolveTiers() {
        XCTAssertEqual(RoutingPolicy.resolveModel(tier: .fast, standardModel: "haiku", fastModel: "opencode/deepseek-v4.1-flash-free"),
                       "opencode/deepseek-v4.1-flash-free")
        XCTAssertEqual(RoutingPolicy.resolveModel(tier: .standard, standardModel: "haiku", fastModel: "opencode/deepseek-v4.1-flash-free"),
                       "haiku")
        XCTAssertEqual(RoutingPolicy.resolveModel(tier: .escalated, standardModel: "haiku", fastModel: "opencode/deepseek-v4.1-flash-free"),
                       "sonnet")
    }

    // MARK: - escalatedModel

    func testClaudeLadder() {
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "haiku"), "sonnet")
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "sonnet"), "opus")
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "opus"), "opus")
    }

    func testFreeOpenCodeModelEscalatesToSonnet() {
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "opencode/deepseek-v4.1-flash-free"), "sonnet")
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "deepseek-v4.1-flash-free"), "sonnet")
    }

    func testAPIClaudeTailClimbs() {
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "openrouter/haiku"), "openrouter/sonnet")
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "openrouter/sonnet"), "openrouter/opus")
    }

    func testUnknownModelsUnchanged() {
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: "openrouter/deepseek/deepseek-v4.1-flash"), "openrouter/deepseek/deepseek-v4.1-flash")
        XCTAssertEqual(RoutingPolicy.escalatedModel(for: " minimax/MiniMax-M3 "), "minimax/MiniMax-M3")
    }
}
