import Foundation
import XCTest
@testable import T3Code

final class ExtensionContractTests: XCTestCase {
    func testStaleActivityKeepsOutcomesButStopsClaimingLiveWork() {
        let rows = [T3AgentActivityPhase.running, .waitingForApproval, .completed, .failed].enumerated().map { index, phase in
            T3RelayAgentActivityAggregateRow(environmentId: "env", threadId: "\(index)",
                projectTitle: "Project", threadTitle: "Task", modelTitle: "Model",
                phase: phase, status: phase.rawValue, updatedAt: "2026-10-01T12:00:00Z", deepLink: "/")
        }
        let aggregate = T3RelayAgentActivityAggregateState(title: "T3", subtitle: "2 active", activeCount: 2,
            updatedAt: "2026-10-01T12:00:00Z", activities: rows)
        XCTAssertEqual(aggregate.presented(isStale: false), aggregate)
        let stale = aggregate.presented(isStale: true)
        XCTAssertEqual(stale.activeCount, 0)
        XCTAssertEqual(stale.activities.map(\.phase), [.stale, .stale, .completed, .failed])
        XCTAssertEqual(stale.activities[0].status, "Out of date")
    }
}
