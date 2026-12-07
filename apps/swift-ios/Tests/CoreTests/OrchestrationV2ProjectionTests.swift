import Foundation
import XCTest
@testable import T3Code

final class OrchestrationV2ProjectionTests: XCTestCase {
    func testUnknownItemsAreSkippedInSnapshotsAndHistoryWithoutLosingCursors() throws {
        let known = V2Fixture.assistant("answer", ordinal: 2)
        // No known base fields are needed on an unknown variant.
        let unknown: JSONValue = .object(["type": .string("future_item")])
        let state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(items: [unknown, known]))
        XCTAssertEqual(state.projection.turnItems.map(\.id), ["answer"])
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["answer"])
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.first?.text, "Answer")
        for rows in [[V2Fixture.row(unknown)], [V2Fixture.row(unknown), V2Fixture.row(known)]] {
            let page = try JSONValue.object([
                "snapshotSequence": .number(12), "items": .array(rows),
                "nextCursor": .string("older"), "hasMoreHistory": .bool(true),
            ]).decode(OrchestrationV2ThreadHistoryPage.self)
            XCTAssertEqual(page.items.count, rows.count - 1)
            XCTAssertEqual(page.nextCursor, "older")
            XCTAssertTrue(page.hasMoreHistory)
            XCTAssertEqual(page.snapshotSequence, 12)
        }
    }

    func testAllUnknownHistoryPageAdvancesHistoryCursorButNotLiveSequence() throws {
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.patch(V2Fixture.snapshot(), [
            "historyCursor": .string("cursor"), "hasMoreHistory": .bool(true),
        ]))
        let page: JSONValue = .object([
            "snapshotSequence": .number(9),
            "items": .array([.object(["item": .object(["type": .string("future_item")])])]),
            "nextCursor": .string("older"), "hasMoreHistory": .bool(true),
        ])
        XCTAssertTrue(try state.appendHistory(page, beforeCursor: "cursor"))
        XCTAssertEqual(state.historyCursor, "older")
        XCTAssertTrue(state.hasMoreHistory)
        XCTAssertEqual(state.snapshotSequence, 10)
        XCTAssertTrue(state.projection.visibleTurnItems.isEmpty)
        let final = V2Fixture.patch(page, ["nextCursor": .null, "hasMoreHistory": .bool(false)])
        XCTAssertTrue(try state.appendHistory(final, beforeCursor: "older"))
        XCTAssertNil(state.historyCursor)
        XCTAssertFalse(state.hasMoreHistory)
    }

    func testMalformedKnownItemsAndDiscriminatorsFailEveryArrayBoundary() throws {
        let malformed = V2Fixture.patch(V2Fixture.assistant("bad", ordinal: 1), ["text": .number(2)])
        for item in [malformed, .object([:]), .object(["type": .null]), .object(["type": .number(4)])] {
            for key in ["turnItems", "visibleTurnItems"] {
                let rows = key == "turnItems" ? [item] : [V2Fixture.row(item)]
                XCTAssertThrowsError(try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(fields: [key: .array(rows)])))
            }
            XCTAssertThrowsError(try JSONValue.object([
                "snapshotSequence": .number(10), "items": .array([V2Fixture.row(item)]),
                "nextCursor": .null, "hasMoreHistory": .bool(false),
            ]).decode(OrchestrationV2ThreadHistoryPage.self))
        }
    }

    func testUnknownLiveItemConsumesSequenceAndLaterKnownItemStillApplies() throws {
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot())
        let result = state.apply([
            V2Fixture.event("turn-item.updated", payload: .object(["type": .string("future_item")]), sequence: 11),
            V2Fixture.event("turn-item.updated", payload: V2Fixture.assistant("answer", ordinal: 1), sequence: 12),
        ])
        XCTAssertFalse(result.refreshRequired)
        XCTAssertEqual(state.snapshotSequence, 12)
        XCTAssertEqual(state.projection.turnItems.map(\.id), ["answer"])
        for bad in [V2Fixture.patch(V2Fixture.assistant("bad", ordinal: 2), ["text": .null]),
                    .object([:]), .object(["type": .number(1)])] {
            XCTAssertTrue(state.apply([V2Fixture.event("turn-item.updated", payload: bad, sequence: 13)]).refreshRequired)
            XCTAssertEqual(state.snapshotSequence, 12)
        }
        let unknown = V2Fixture.event("turn-item.updated", payload: .object(["type": .string("future_item")]), sequence: 13)
        let wrongThread = V2Fixture.patch(unknown, ["event": V2Fixture.patch(unknown["event"] ?? .null, ["threadId": .string("other")])])
        XCTAssertTrue(state.apply([wrongThread]).refreshRequired)
        XCTAssertEqual(state.snapshotSequence, 12)
        var badEnvelope = try XCTUnwrap(unknown["event"]).v2Object
        badEnvelope.removeValue(forKey: "id")
        XCTAssertTrue(state.apply([V2Fixture.patch(unknown, ["event": .object(badEnvelope)])]).refreshRequired)
        XCTAssertEqual(state.snapshotSequence, 12)
    }

    func testSecretRequestsDecodeAndUpdateWithoutRuntimeRequests() throws {
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(items: [V2Fixture.assistant("answer", ordinal: 1)]))
        for (index, status) in ["pending", "saved", "declined", "cancelled"].enumerated() {
            let secret = V2Fixture.item("secret", type: "secret_request", ordinal: 2, fields: [
                "label": .string("API key"), "reason": .string("Authenticate the service"),
                "placeholder": .string("Paste key"), "secretStatus": .string(status),
            ])
            let snapshot = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(items: [secret]))
            guard case let .secretRequest(request) = snapshot.projection.turnItems.first?.content else {
                return XCTFail("Expected typed secret metadata")
            }
            XCTAssertEqual(request.status.rawValue, status)
            XCTAssertEqual(request.label, "API key")
            XCTAssertFalse(state.apply([V2Fixture.event("turn-item.updated", payload: secret, sequence: 11 + index)]).refreshRequired)
            let activity = try XCTUnwrap(state.normalizedSnapshot().thread.activities.first { $0.kind == "secret.request" })
            XCTAssertEqual(activity.v2Item?["secretStatus"], .string(status))
            XCTAssertEqual(activity.v2Timeline?.sourceThreadID, "thread")
            XCTAssertEqual(activity.v2Timeline?.itemID, "secret")
            XCTAssertEqual(state.normalizedSnapshot().thread.messages.first?.text, "Answer")
        }
        let bad = V2Fixture.item("bad", type: "secret_request", ordinal: 3, fields: [
            "label": .string("API key"), "reason": .string("Required"), "secretStatus": .string("unknown"),
        ])
        XCTAssertThrowsError(try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(items: [bad])))
    }

    func testInheritedAndSyntheticSecretRowsRetainSourceIdentityAndStatus() throws {
        let secret = V2Fixture.item("secret", type: "secret_request", ordinal: 1, fields: [
            "threadId": .string("parent"), "label": .string("API key"),
            "reason": .string("Connect"), "secretStatus": .string("pending"),
        ])
        for visibility in ["inherited", "synthetic"] {
            let snapshot = V2Fixture.snapshot(fields: ["visibleTurnItems": .array([V2Fixture.row(secret, visibility: visibility)])])
            let activity = try XCTUnwrap(OrchestrationV2ThreadState(snapshot: snapshot).normalizedSnapshot().thread.activities.first)
            XCTAssertEqual(activity.kind, "secret.request")
            XCTAssertEqual(activity.v2Timeline?.sourceThreadID, "parent")
            XCTAssertEqual(activity.v2Timeline?.itemID, "secret")
            XCTAssertEqual(activity.v2Timeline?.visibility, visibility)
            XCTAssertEqual(activity.v2Item?["secretStatus"], .string("pending"))
        }
    }

    func testRealContractFixturesMatchClientRuntimeProjectionAndHistory() throws {
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.load("v2-thread-bounded-snapshot"))
        let frames = try XCTUnwrap(try V2Fixture.load("v2-thread-stream-events").v2Array)
        let result = state.apply(frames)
        XCTAssertFalse(result.refreshRequired)
        XCTAssertTrue(result.synchronized)
        let expected = try V2Fixture.load("v2-thread-after-events-snapshot")
        XCTAssertEqual(state.projection.raw, expected["projection"])
        XCTAssertEqual(state.snapshotSequence, expected["snapshotSequence"]?.v2Int)
        XCTAssertEqual(state.latestLocalTurnOrdinal, expected["latestLocalTurnOrdinal"]?.v2Int)
        let cursor = try XCTUnwrap(state.historyCursor)
        XCTAssertTrue(try state.appendHistory(V2Fixture.load("v2-thread-older-history"), beforeCursor: cursor))
        let withHistory = try V2Fixture.load("v2-thread-with-history-snapshot")
        XCTAssertEqual(state.projection.raw, withHistory["projection"])
        XCTAssertEqual(state.snapshotSequence, withHistory["snapshotSequence"]?.v2Int)
        XCTAssertNil(state.historyCursor)
        XCTAssertFalse(state.hasMoreHistory)
    }

    func testSocketSnapshotUsesSameTypedDecoderAsBoundedHTTP() throws {
        let state = try OrchestrationV2ThreadState(snapshot: V2Fixture.load("v2-thread-stream-snapshot"))
        let http = try OrchestrationV2ThreadState(snapshot: V2Fixture.load("v2-thread-bounded-snapshot"))
        XCTAssertEqual(state.projection, http.projection)
        XCTAssertEqual(state.normalizedSnapshot(), http.normalizedSnapshot())
    }

    func testUnknownEventsAdvanceCursorAndMalformedKnownEventsRequestRefresh() throws {
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot())
        let result = state.apply([
            V2Fixture.event("future.event", payload: .null, sequence: 11),
            V2Fixture.event("run.updated", payload: .object(["id": .string("broken")]), sequence: 12),
            V2Fixture.event("future.event", payload: .null, sequence: 13),
        ])
        XCTAssertTrue(result.refreshRequired)
        XCTAssertEqual(state.snapshotSequence, 11)
        XCTAssertTrue(state.projection.runs.isEmpty)
        XCTAssertFalse(result.changed)
    }

    func testBatchReplaysOnlyNewCommittedItemsAndKeepsStableDisplayIDs() throws {
        let first = V2Fixture.assistant("answer", ordinal: 1, text: "Hello")
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(items: [first]))
        let id = try XCTUnwrap(state.normalizedSnapshot().thread.messages.first?.id)
        let result = state.apply([
            V2Fixture.event("turn-item.updated", payload: V2Fixture.patch(first, ["text": .string("ignored")]), sequence: 10),
            V2Fixture.event("turn-item.updated", payload: V2Fixture.patch(first, ["text": .string("Hello, ")]), sequence: 11),
            V2Fixture.event("turn-item.updated", payload: V2Fixture.patch(first, ["text": .string("Hello, world")]), sequence: 12),
            .object(["kind": .string("synchronized")]),
        ])
        XCTAssertFalse(result.refreshRequired)
        XCTAssertTrue(result.synchronized)
        XCTAssertFalse(result.requiresTimelineRebuild)
        XCTAssertEqual(result.changedItemIDs, ["answer"])
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.first?.id, id)
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.first?.text, "Hello, world")
        XCTAssertEqual(state.projection.visibleTurnItems.count, 1)
        XCTAssertEqual(state.projection.raw["turnItems"]?.v2Array?.first?["text"], .string("Hello, world"))
    }

    func testVisibilityMatchesRollbackCancelledQueueAndSupersededInterruptRules() throws {
        let answer = V2Fixture.assistant("answer", ordinal: 1)
        let cancelledUnstarted = V2Fixture.user("queued-cancelled", ordinal: 2, intent: "queued_turn", runID: "queue-cancelled")
        let cancelledStarted = V2Fixture.user("queued-started", ordinal: 3, intent: "queued_turn", runID: "queue-started")
        let heldQueued = V2Fixture.user("queued-held", ordinal: 4, intent: "queued_turn", runID: "queue-held")
        let stop = V2Fixture.item("stop", type: "run_interrupt_result", ordinal: 5, fields: ["message": .string("Interrupted")])
        let cancelledRequest = V2Fixture.item("cancelled-request", type: "run_interrupt_request", ordinal: 6, fields: [
            "status": .string("cancelled"), "message": .string("Cancelled stop"),
        ])
        let runs = [
            V2Fixture.run(),
            V2Fixture.patch(V2Fixture.run("queue-cancelled", status: "cancelled", ordinal: 2), ["startedAt": .null]),
            V2Fixture.run("queue-started", status: "cancelled", ordinal: 3),
            V2Fixture.run("queue-held", status: "queued", ordinal: 4),
        ]
        let attempt = V2Fixture.attempt(status: "superseded")
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(
            items: [answer, cancelledUnstarted, cancelledStarted, heldQueued, stop, cancelledRequest],
            fields: ["runs": .array(runs), "attempts": .array([attempt])]
        ))
        // Unstarted cancelled and queued runs stay hidden; started cancelled run stays visible.
        // A cancelled run_interrupt_request does not unmask a superseded run_interrupt_result.
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["answer", "queued-started", "cancelled-request"])
        let startedHeld = state.apply([
            V2Fixture.event("run.updated", payload: V2Fixture.run("queue-held", status: "starting", ordinal: 4), sequence: 11),
        ])
        XCTAssertTrue(startedHeld.requiresTimelineRebuild)
        XCTAssertTrue(startedHeld.changedItemIDs.contains("queued-held"))
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["answer", "queued-started", "queued-held", "cancelled-request"])
        XCTAssertTrue(state.normalizedSnapshot().thread.messages.contains { $0.id == "message-queued-held" })
        let request = V2Fixture.item("request", type: "run_interrupt_request", ordinal: 7, fields: ["message": .string("Stop")])
        _ = state.apply([V2Fixture.event("turn-item.updated", payload: request, sequence: 12),
                         V2Fixture.event("turn-item.updated", payload: stop, sequence: 13)])
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["answer", "queued-started", "queued-held", "stop", "cancelled-request", "request"])
        _ = state.apply([V2Fixture.event("run.updated", payload: V2Fixture.run(status: "rolled_back"), sequence: 14)])
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["queued-started", "queued-held"])
    }

    func testHeadAdditiveDomainEventsUpdateProjectionAndRespectUpdatedAtRules() throws {
        let initialUpdatedAt = V2Fixture.now
        let later = "2026-09-01T12:05:00.000Z"
        let threadActivity = "2026-09-01T12:03:00.000Z"
        let initialPR = V2Fixture.watchedPullRequest(42)
        let snapshot = V2Fixture.snapshot(fields: [
            "thread": V2Fixture.patch(V2Fixture.thread, ["pullRequests": .array([initialPR])]),
            "runs": .array([V2Fixture.run()]),
        ])
        var state = try OrchestrationV2ThreadState(snapshot: snapshot)

        func event(_ type: String, payload: JSONValue, sequence: Int, occurredAt: String = later) -> JSONValue {
            let base = V2Fixture.event(type, payload: payload, sequence: sequence)
            return V2Fixture.patch(base, ["event": V2Fixture.patch(base["event"] ?? .null, ["occurredAt": .string(occurredAt)])])
        }

        // 1. thread.visit-recorded patches lastVisitedAt + opens without bumping projection.updatedAt.
        let visit = event("thread.visit-recorded", payload: .object([
            "lastVisitedAt": .string(later),
            "opens": .object(["count": .number(2), "lastOpenedAt": .string(later)]),
        ]), sequence: 11)
        XCTAssertFalse(state.apply([visit]).refreshRequired)
        XCTAssertEqual(state.projection.thread.lastVisitedAt, later)
        XCTAssertEqual(state.projection.thread.raw["opens"]?["count"], .number(2))
        XCTAssertEqual(state.projection.updatedAt, initialUpdatedAt)

        // 2. thread.tags-updated and thread.tool-overrides-updated skip projection.updatedAt bump.
        let tagged = V2Fixture.patch(state.projection.thread.raw, ["tags": .array([.string("urgent")])])
        XCTAssertFalse(state.apply([event("thread.tags-updated", payload: tagged, sequence: 12)]).refreshRequired)
        XCTAssertEqual(state.projection.thread.raw["tags"], .array([.string("urgent")]))
        XCTAssertEqual(state.projection.updatedAt, initialUpdatedAt)

        let overridden = V2Fixture.patch(state.projection.thread.raw, ["toolOverrides": .object(["bash": .bool(false)])])
        XCTAssertFalse(state.apply([event("thread.tool-overrides-updated", payload: overridden, sequence: 13)]).refreshRequired)
        XCTAssertEqual(state.projection.thread.raw["toolOverrides"]?["bash"], .bool(false))
        XCTAssertEqual(state.projection.updatedAt, initialUpdatedAt)

        // 3. thread.pull-request-link-updated replaces matching PR link without bumping projection.updatedAt.
        let updatedPR = V2Fixture.patch(initialPR, [
            "host": .string("GITHUB.COM"),
            "repository": .string("Example/Repo"),
            "snapshot": .object([
                "state": .string("merged"), "title": .string("Ship it"),
                "headBranch": .string("feat"), "baseBranch": .string("main"),
                "isDraft": .bool(false), "updatedAt": .string(later), "syncedAt": .string(later),
            ]),
        ])
        XCTAssertFalse(state.apply([event("thread.pull-request-link-updated", payload: updatedPR, sequence: 14)]).refreshRequired)
        XCTAssertEqual(state.projection.thread.pullRequests?.first?.snapshot?.state, .merged)
        XCTAssertEqual(state.projection.updatedAt, initialUpdatedAt)

        // 4. thread.issue-synced keeps thread.updatedAt rather than occurredAt.
        let syncedIssue = V2Fixture.patch(state.projection.thread.raw, [
            "updatedAt": .string(threadActivity),
            "issues": .array([.object(["id": .string("LIN-1")])]),
        ])
        XCTAssertFalse(state.apply([event("thread.issue-synced", payload: syncedIssue, sequence: 15)]).refreshRequired)
        XCTAssertEqual(state.projection.updatedAt, threadActivity)

        // 5. thread.guest-share-updated bumps projection.updatedAt to occurredAt.
        let shared = V2Fixture.patch(state.projection.thread.raw, ["guestShare": .object(["shareId": .string("share-1")])])
        XCTAssertFalse(state.apply([event("thread.guest-share-updated", payload: shared, sequence: 16)]).refreshRequired)
        XCTAssertEqual(state.projection.thread.raw["guestShare"]?["shareId"], .string("share-1"))
        XCTAssertEqual(state.projection.updatedAt, later)

        // 6. run.output-submitted sets run.output, and subsequent run.updated without output preserves it.
        let outputPayload: JSONValue = .object([
            "runId": .string("run"),
            "output": .object(["value": .object(["ok": .bool(true)]), "submittedAt": .string(later)]),
        ])
        XCTAssertFalse(state.apply([event("run.output-submitted", payload: outputPayload, sequence: 17)]).refreshRequired)
        XCTAssertEqual(state.projection.runs.first?.output?["value"]?["ok"], .bool(true))
        XCTAssertFalse(state.apply([event("run.updated", payload: V2Fixture.run(status: "completed"), sequence: 18)]).refreshRequired)
        XCTAssertEqual(state.projection.runs.first?.status, "completed")
        XCTAssertEqual(state.projection.runs.first?.output?["value"]?["ok"], .bool(true))

        // 7. provider-thread.updated updates activeProviderThreadId unless it is a queued placeholder.
        let placeholder: JSONValue = .object([
            "id": .string("pt-placeholder"), "driver": .string("codex"), "providerInstanceId": .string("codex"),
            "providerSessionId": .null, "appThreadId": .string("thread"), "ownerNodeId": .null,
            "nativeThreadRef": .null, "nativeConversationHeadRef": .null, "status": .string("not_loaded"),
            "firstRunOrdinal": .null, "lastRunOrdinal": .null, "handoffIds": .array([]), "forkedFrom": .null,
            "createdAt": .string(initialUpdatedAt), "updatedAt": .string(later),
        ])
        XCTAssertFalse(state.apply([event("provider-thread.updated", payload: placeholder, sequence: 19)]).refreshRequired)
        XCTAssertNil(state.projection.thread.activeProviderThreadId)

        let activeProviderThread = V2Fixture.patch(placeholder, [
            "id": .string("pt-active"), "status": .string("active"), "firstRunOrdinal": .number(1),
        ])
        XCTAssertFalse(state.apply([event("provider-thread.updated", payload: activeProviderThread, sequence: 20)]).refreshRequired)
        XCTAssertEqual(state.projection.thread.activeProviderThreadId, "pt-active")
    }

    func testLinkHandoffAndFeedbackRequestsDecodeAndPresentCleanly() throws {
        let link = V2Fixture.item("link", type: "link_request", ordinal: 1, fields: [
            "url": .string("https://remote.example.com"), "reason": .string("Inspect production logs"),
            "label": .string("Prod VPS"), "requestedAccess": .string("read-only"), "linkStatus": .string("pending"),
        ])
        let handoff = V2Fixture.item("handoff-req", type: "handoff_request", ordinal: 2, fields: [
            "environmentId": .string("env-remote"), "label": .string("Build box"),
            "handoffStatus": .string("pending"),
        ])
        let feedback = V2Fixture.item("feedback", type: "feedback_request", ordinal: 3, fields: [
            "preview": .object([
                "kind": .string("bug"), "subject": .string("Reconnect delay"),
                "expected": .string("Instant"), "actual": .string("Slow"),
                "workaround": .string("Retry"), "trace": .null,
            ]),
            "feedbackStatus": .string("pending"),
        ])
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(items: [link, handoff, feedback]))
        XCTAssertEqual(state.projection.turnItems.count, 3)
        if case let .linkRequest(decodedLink) = state.projection.turnItems[0].content {
            XCTAssertEqual(decodedLink.status, .pending)
            XCTAssertEqual(decodedLink.label, "Prod VPS")
        } else { XCTFail("Expected linkRequest") }
        if case let .handoffRequest(decodedHandoff) = state.projection.turnItems[1].content {
            XCTAssertEqual(decodedHandoff.status, .pending)
            XCTAssertEqual(decodedHandoff.label, "Build box")
        } else { XCTFail("Expected handoffRequest") }
        if case let .feedbackRequest(decodedFeedback) = state.projection.turnItems[2].content {
            XCTAssertEqual(decodedFeedback.status, .pending)
            XCTAssertEqual(decodedFeedback.preview["subject"], .string("Reconnect delay"))
        } else { XCTFail("Expected feedbackRequest") }

        let activities = state.normalizedSnapshot().thread.activities
        XCTAssertEqual(activities.map(\.kind), ["link.request", "handoff.request", "feedback.request"])
        XCTAssertEqual(activities.map(\.summary), ["Prod VPS", "Build box", "Reconnect delay"])

        let updatedLink = V2Fixture.patch(link, ["linkStatus": .string("linked"), "linkedLabel": .string("Prod VPS")])
        XCTAssertFalse(state.apply([V2Fixture.event("turn-item.updated", payload: updatedLink, sequence: 11)]).refreshRequired)
        XCTAssertEqual(state.normalizedSnapshot().thread.activities.first?.v2Item?["linkStatus"], .string("linked"))

        let badFeedback = V2Fixture.patch(feedback, ["feedbackStatus": .string("invalid")])
        XCTAssertThrowsError(try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(items: [badFeedback])))
    }

    func testAppendHistoryMergesOlderSubagentsAndRestoresRetainedRequestCards() throws {
        let approval = V2Fixture.item("approval-old", type: "approval_request", ordinal: 1, fields: [
            "requestId": .string("req-old"), "requestKind": .string("command"), "prompt": .string("Run check?"),
        ])
        let newerSubagent: JSONValue = .object([
            "id": .string("agent-new"), "threadId": .string("thread"), "runId": .string("run"),
            "parentNodeId": .string("root"), "origin": .string("app_owned"), "createdBy": .string("agent"),
            "driver": .string("codex"), "providerInstanceId": .string("codex"), "providerThreadId": .null,
            "childThreadId": .null, "nativeTaskRef": .null, "prompt": .string("Current"),
            "title": .string("Newer"), "model": .null, "status": .string("completed"), "result": .string("Done"),
            "startedAt": .string(V2Fixture.now), "completedAt": .string(V2Fixture.now), "updatedAt": .string(V2Fixture.now),
        ])
        let olderSubagent = V2Fixture.patch(newerSubagent, [
            "id": .string("agent-old"), "title": .string("Older"), "prompt": .string("Older task"),
        ])
        let staleNewerSubagent = V2Fixture.patch(newerSubagent, ["status": .string("running"), "result": .null])
        let snapshot = V2Fixture.patch(
            V2Fixture.snapshot(fields: [
                "runs": .array([V2Fixture.run()]),
                "turnItems": .array([approval]),
                "subagents": .array([newerSubagent]),
            ]),
            ["historyCursor": .string("older"), "hasMoreHistory": .bool(true)]
        )
        var state = try OrchestrationV2ThreadState(snapshot: snapshot)
        let page: JSONValue = .object([
            "snapshotSequence": .number(10),
            "items": .array([V2Fixture.row(V2Fixture.patch(approval, ["prompt": .string("Stale prompt")]))]),
            "subagents": .array([olderSubagent, staleNewerSubagent]),
            "nextCursor": .null,
            "hasMoreHistory": .bool(false),
        ])
        XCTAssertTrue(try state.appendHistory(page, beforeCursor: "older"))
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["approval-old"])
        XCTAssertEqual(state.projection.visibleTurnItems.first?.item.raw["prompt"], .string("Run check?"))
        XCTAssertEqual(state.projection.subagents.map(\.id), ["agent-old", "agent-new"])
        XCTAssertEqual(state.projection.subagents.last?.status, "completed")
    }

    func testCompactTurnItemsSnapshotRestoresLocalVisibleItemsAndPreservesRetainedAndInherited() throws {
        let inherited = V2Fixture.patch(V2Fixture.assistant("parent-answer", ordinal: 1), ["threadId": .string("parent")])
        let localFirst = V2Fixture.user("local-user", ordinal: 2)
        let localSecond = V2Fixture.assistant("local-answer", ordinal: 3, text: "Done")
        let retainedPending = V2Fixture.item("retained-approval", type: "approval_request", ordinal: 1, fields: [
            "requestId": .string("req-1"), "requestKind": .string("command"), "prompt": .string("Allow?"),
        ])
        let compact = V2Fixture.patch(
            V2Fixture.snapshot(fields: [
                "turnItems": .array([retainedPending]),
                "visibleTurnItems": .array([
                    V2Fixture.row(inherited, visibility: "inherited", position: 0),
                    V2Fixture.row(localFirst, visibility: "local", position: 1),
                    V2Fixture.row(localSecond, visibility: "local", position: 2),
                ]),
            ]),
            ["turnItemsOmitLocalVisible": .bool(true)]
        )
        let state = try OrchestrationV2ThreadState(snapshot: compact)
        XCTAssertEqual(state.projection.turnItems.map(\.id), ["local-user", "local-answer", "retained-approval"])
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["parent-answer", "local-user", "local-answer"])
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.map(\.text), ["Answer", "Question", "Done"])

        // Duplicate between visibleTurnItems and turnItems when turnItemsOmitLocalVisible is true still fails validation.
        let duplicate = V2Fixture.patch(
            V2Fixture.snapshot(fields: [
                "turnItems": .array([localFirst]),
                "visibleTurnItems": .array([V2Fixture.row(localFirst, visibility: "local", position: 0)]),
            ]),
            ["turnItemsOmitLocalVisible": .bool(true)]
        )
        XCTAssertThrowsError(try OrchestrationV2ThreadState(snapshot: duplicate))
    }

    func testPromptSuggestionAndEnvironmentStopProbeCapabilitiesDecodeCleanly() throws {
        let suggestion = try JSONValue.object([
            "runId": .string("run-42"), "text": .string("Run the unit tests next"),
        ]).decode(OrchestrationV2PromptSuggestion.self)
        XCTAssertEqual(suggestion, OrchestrationV2PromptSuggestion(runId: "run-42", text: "Run the unit tests next"))

        let capabilities = try JSONValue.object([
            "repositoryIdentity": .bool(true),
            "connectionProbe": .bool(true),
            "threadStop": .bool(true),
            "threadForceStop": .bool(true),
        ]).decode(EnvironmentDescriptor.Capabilities.self)
        XCTAssertTrue(capabilities.supportsConnectionProbe)
        XCTAssertTrue(capabilities.supportsThreadStop)
        XCTAssertTrue(capabilities.supportsThreadForceStop)

        let minimal = try JSONValue.object([:]).decode(EnvironmentDescriptor.Capabilities.self)
        XCTAssertFalse(minimal.supportsConnectionProbe)
        XCTAssertFalse(minimal.supportsThreadStop)
        XCTAssertFalse(minimal.supportsThreadForceStop)
        XCTAssertFalse(minimal.supportsSideChats)

        let sideChatCap = try JSONValue.object([
            "repositoryIdentity": .bool(true), "sideChats": .bool(true),
        ]).decode(EnvironmentDescriptor.Capabilities.self)
        XCTAssertTrue(sideChatCap.supportsSideChats)
    }

    func testCompactionTrioExpandsIdTableAndRestoresDedupedBodiesAcrossSnapshotEventsAndHistory() throws {
        let userMessage: JSONValue = .object([
            "id": .number(4), "threadId": .number(0), "runId": .number(1), "nodeId": .null,
            "role": .string("user"), "text": .string("Inspect the build"), "attachments": .array([]),
            "streaming": .bool(false), "createdAt": .string(V2Fixture.now), "updatedAt": .string(V2Fixture.now),
            "createdBy": .string("user"), "creationSource": .string("mobile"),
        ])
        let assistantMessage: JSONValue = .object([
            "id": .number(5), "threadId": .number(0), "runId": .number(1), "nodeId": .number(3),
            "role": .string("assistant"), "text": .string("All green."), "attachments": .array([]),
            "streaming": .bool(false), "createdAt": .string(V2Fixture.now), "updatedAt": .string(V2Fixture.now),
            "createdBy": .string("agent"), "creationSource": .string("provider"),
        ])
        let checkpointFiles: JSONValue = .array([
            .object(["path": .string("Core/File.swift"), "kind": .string("modified"), "additions": .number(4), "deletions": .number(1)]),
        ])
        let checkpoint: JSONValue = .object([
            "id": .number(6), "threadId": .number(0), "scopeId": .number(7), "runId": .number(1),
            "nodeId": .number(3), "parentCheckpointId": .null, "ordinalWithinScope": .number(1),
            "appRunOrdinal": .number(1), "ref": .string("refs/t3/cp-1"), "status": .string("ready"),
            "files": checkpointFiles, "capturedAt": .string(V2Fixture.now),
        ])
        let subagentRecord: JSONValue = .object([
            "id": .number(8), "threadId": .number(0), "runId": .number(1), "parentNodeId": .number(3),
            "origin": .string("app_owned"), "createdBy": .string("agent"), "driver": .string("codex"),
            "providerInstanceId": .number(2), "providerThreadId": .null, "childThreadId": .null,
            "nativeTaskRef": .null, "prompt": .string("Audit compaction"), "title": .string("Audit"),
            "model": .null, "status": .string("completed"), "result": .string("Verified"),
            "startedAt": .string(V2Fixture.now), "completedAt": .string(V2Fixture.now), "updatedAt": .string(V2Fixture.now),
        ])
        let providerThread: JSONValue = .object([
            "id": .number(9), "driver": .string("codex"), "providerInstanceId": .number(2),
            "providerSessionId": .null, "appThreadId": .number(0), "ownerNodeId": .null,
            "nativeThreadRef": .null, "nativeConversationHeadRef": .null, "status": .string("active"),
            "firstRunOrdinal": .number(1), "lastRunOrdinal": .number(1), "handoffIds": .array([.number(10)]),
            "forkedFrom": .null, "createdAt": .string(V2Fixture.now), "updatedAt": .string(V2Fixture.now),
        ])
        let compactUser = V2Fixture.patch(V2Fixture.user("item-u", ordinal: 2), [
            "id": .number(11), "threadId": .number(0), "runId": .number(1), "nodeId": .number(3),
            "messageId": .number(4), "text": .string(""), "textOmitted": .bool(true),
        ])
        let compactAssistant = V2Fixture.patch(V2Fixture.assistant("item-a", ordinal: 3, text: ""), [
            "id": .number(12), "threadId": .number(0), "runId": .number(1), "nodeId": .number(3),
            "messageId": .number(5), "textOmitted": .bool(true),
        ])
        let compactCheckpointItem = V2Fixture.item("item-cp", type: "checkpoint", ordinal: 4, fields: [
            "id": .number(13), "threadId": .number(0), "runId": .number(1), "nodeId": .number(3),
            "checkpointId": .number(6), "scopeId": .number(7), "files": .array([]), "filesOmitted": .bool(true),
        ])
        let compactSubagentItem = V2Fixture.item("item-sub", type: "subagent", ordinal: 5, fields: [
            "id": .number(14), "threadId": .number(0), "runId": .number(1), "nodeId": .number(3),
            "subagentId": .number(8), "origin": .string("app_owned"), "driver": .string("codex"),
            "providerInstanceId": .number(2), "childThreadId": .null,
            "prompt": .string(""), "promptOmitted": .bool(true),
            "result": .null, "resultOmitted": .bool(true),
        ])
        let inherited = V2Fixture.patch(V2Fixture.assistant("parent-msg", ordinal: 1, text: "From parent"), [
            "threadId": .string("parent-thread"),
        ])
        let ids: JSONValue = .array([
            .string("thread"), .string("run"), .string("codex"), .string("root"),
            .string("message-user"), .string("message-assistant"), .string("cp-1"), .string("scope-1"),
            .string("agent-1"), .string("pt-1"), .string("handoff-1"),
            .string("item-u"), .string("item-a"), .string("item-cp"), .string("item-sub"),
        ])
        let compactThread = V2Fixture.patch(V2Fixture.thread, [
            "id": .number(0), "providerInstanceId": .number(2),
        ])
        let compactRun = V2Fixture.patch(V2Fixture.run(), [
            "id": .number(1), "threadId": .number(0), "providerInstanceId": .number(2),
            "providerThreadId": .number(9), "userMessageId": .number(4), "rootNodeId": .number(3),
        ])
        let snapshot = V2Fixture.patch(
            V2Fixture.snapshot(fields: [
                "thread": compactThread,
                "runs": .array([compactRun]),
                "providerThreads": .array([providerThread]),
                "messages": .array([userMessage, assistantMessage]),
                "checkpoints": .array([checkpoint]),
                "subagents": .array([subagentRecord]),
                "turnItems": .array([]),
                "visibleTurnItems": .array([
                    V2Fixture.row(inherited, visibility: "inherited", position: 0),
                    .object(["position": .number(1), "visibility": .string("local"), "sourceThreadId": .number(0), "sourceItemId": .number(11), "item": compactUser]),
                    .object(["position": .number(2), "visibility": .string("local"), "sourceThreadId": .number(0), "sourceItemId": .number(12), "item": compactAssistant]),
                    .object(["position": .number(3), "visibility": .string("local"), "sourceThreadId": .number(0), "sourceItemId": .number(13), "item": compactCheckpointItem]),
                    .object(["position": .number(4), "visibility": .string("local"), "sourceThreadId": .number(0), "sourceItemId": .number(14), "item": compactSubagentItem]),
                ]),
            ]),
            [
                "historyCursor": .string("cursor-older"),
                "hasMoreHistory": .bool(true),
                "turnItemsOmitLocalVisible": .bool(true),
                "ids": ids,
            ]
        )

        var state = try OrchestrationV2ThreadState(snapshot: snapshot)
        XCTAssertEqual(state.projection.thread.id, "thread")
        XCTAssertEqual(state.projection.providerThreads.first?.handoffIds, ["handoff-1"])
        XCTAssertEqual(state.projection.turnItems.map(\.id), ["item-u", "item-a", "item-cp", "item-sub"])
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.map(\.text), ["From parent", "Inspect the build", "All green."])
        if case let .checkpoint(_, _, files) = state.projection.turnItems[2].content {
            XCTAssertEqual(files.map(\.path), ["Core/File.swift"])
        } else { XCTFail("Expected restored checkpoint item") }
        if case let .subagent(_, _, prompt, _, result) = state.projection.turnItems[3].content {
            XCTAssertEqual(prompt, "Audit compaction")
            XCTAssertEqual(result, "Verified")
        } else { XCTFail("Expected restored subagent item") }
        XCTAssertNil(state.projection.turnItems[0].raw["textOmitted"])
        XCTAssertNil(state.projection.turnItems[2].raw["filesOmitted"])
        XCTAssertNil(state.projection.turnItems[3].raw["promptOmitted"])

        // Live deduped subagent.updated and turn-item.updated restore omitted bodies from projection records.
        let updatedMessage: JSONValue = .object([
            "id": .string("message-assistant"), "threadId": .string("thread"), "runId": .string("run"), "nodeId": .string("root"),
            "role": .string("assistant"), "text": .string("All green after retry."), "attachments": .array([]),
            "streaming": .bool(false), "createdAt": .string(V2Fixture.now), "updatedAt": .string(V2Fixture.now),
            "createdBy": .string("agent"), "creationSource": .string("provider"),
        ])
        let dedupedLiveItem = V2Fixture.patch(V2Fixture.assistant("item-a", ordinal: 3, text: ""), [
            "messageId": .string("message-assistant"), "textOmitted": .bool(true), "streaming": .bool(false),
        ])
        let dedupedLiveSubagent = V2Fixture.patch(state.projection.subagents[0].raw, [
            "prompt": .string(""), "promptOmitted": .bool(true),
            "result": .null, "resultOmitted": .bool(true),
            "progress": .string("Finalized"),
        ])
        let liveResult = state.apply([
            V2Fixture.event("message.updated", payload: updatedMessage, sequence: 11),
            V2Fixture.event("turn-item.updated", payload: dedupedLiveItem, sequence: 12),
            V2Fixture.event("subagent.updated", payload: dedupedLiveSubagent, sequence: 13),
        ])
        XCTAssertFalse(liveResult.refreshRequired)
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.last?.text, "All green after retry.")
        XCTAssertEqual(state.projection.subagents.first?.prompt, "Audit compaction")
        XCTAssertEqual(state.projection.subagents.first?.result, "Verified")
        XCTAssertEqual(state.projection.subagents.first?.progress, "Finalized")

        // Compact ID table on history page expands cleanly before decoding.
        let olderItem = V2Fixture.patch(V2Fixture.assistant("item-older", ordinal: 0, text: "Earlier"), [
            "id": .number(2), "threadId": .number(0), "runId": .number(1), "messageId": .number(3),
        ])
        let historyPage: JSONValue = .object([
            "snapshotSequence": .number(10),
            "items": .array([
                .object(["position": .number(0), "visibility": .string("local"), "sourceThreadId": .number(0), "sourceItemId": .number(2), "item": olderItem]),
            ]),
            "nextCursor": .null,
            "hasMoreHistory": .bool(false),
            "ids": .array([.string("thread"), .string("run"), .string("item-older"), .string("message-older")]),
        ])
        XCTAssertTrue(try state.appendHistory(historyPage, beforeCursor: "cursor-older"))
        XCTAssertEqual(state.projection.visibleTurnItems.first?.sourceItemId, "item-older")
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.first?.text, "Earlier")
    }

    func testSideChatLineageProjectsThroughAppThreadShellAndPresentation() throws {
        let lineage: JSONValue = .object([
            "parentThreadId": .string("parent-thread"),
            "relationshipToParent": .string("fork"),
            "rootThreadId": .string("parent-thread"),
            "sideChat": .bool(true),
        ])
        let sideThread = V2Fixture.patch(V2Fixture.thread, ["id": .string("side-1"), "lineage": lineage])
        let decodedThread = try OrchestrationV2AppThread(json: sideThread)
        XCTAssertTrue(decodedThread.isSideChat)
        XCTAssertEqual(decodedThread.lineage.parentThreadId, "parent-thread")

        let shellFixture = try V2Fixture.load("v2-shell-snapshot")
        let baseShell = try XCTUnwrap(shellFixture["threads"]?.v2Array?.first)
        let decodedShell = try OrchestrationV2ThreadShell(json: V2Fixture.patch(baseShell, ["id": .string("side-1"), "lineage": lineage]))
        XCTAssertTrue(decodedShell.isSideChat)
        let presentedShell = OrchestrationV2Presentation.shellThread(decodedShell)
        XCTAssertEqual(presentedShell.isSideChat, true)
        XCTAssertEqual(presentedShell.parentThreadId, "parent-thread")

        let detail = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(fields: ["thread": sideThread])).normalizedSnapshot()
        XCTAssertEqual(detail.thread.isSideChat, true)
        XCTAssertEqual(detail.thread.parentThreadId, "parent-thread")

        let regularShell = OrchestrationV2Presentation.shellThread(try OrchestrationV2ThreadShell(json: baseShell))
        XCTAssertNil(regularShell.isSideChat)
    }

    func testFailedAttemptsKeepTheirOutputAndInheritedRowsSurviveLocalRollback() throws {
        let local = V2Fixture.assistant("local", ordinal: 1)
        let inherited = V2Fixture.patch(V2Fixture.assistant("inherited", ordinal: 1), ["threadId": .string("parent")])
        var snapshot = V2Fixture.snapshot(items: [local], fields: ["runs": .array([V2Fixture.run(status: "failed")]), "attempts": .array([V2Fixture.attempt(status: "failed")])])
        snapshot = V2Fixture.projectionPatch(snapshot, ["visibleTurnItems": .array([V2Fixture.row(inherited, visibility: "inherited"), V2Fixture.row(local, position: 1)])])
        var state = try OrchestrationV2ThreadState(snapshot: snapshot)
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.count, 2)
        _ = state.apply([V2Fixture.event("run.updated", payload: V2Fixture.run(status: "rolled_back"), sequence: 11)])
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["inherited"])
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.first?.streaming, false)
    }

    func testBoundedInheritedOnlySnapshotRejectsOldLocalUpdatesAndAdvancesWatermark() throws {
        let inherited = V2Fixture.patch(V2Fixture.assistant("parent-item", ordinal: 1), ["threadId": .string("parent")])
        var snapshot = V2Fixture.snapshot(fields: ["visibleTurnItems": .array([V2Fixture.row(inherited, visibility: "inherited")])])
        snapshot = V2Fixture.patch(snapshot, ["historyCursor": .string("older"), "hasMoreHistory": .bool(true), "latestLocalTurnOrdinal": .number(50)])
        var state = try OrchestrationV2ThreadState(snapshot: snapshot)
        let old = state.apply([V2Fixture.event("turn-item.updated", payload: V2Fixture.assistant("old", ordinal: 40), sequence: 11)])
        XCTAssertFalse(old.changed)
        XCTAssertEqual(state.snapshotSequence, 11)
        XCTAssertTrue(state.projection.turnItems.isEmpty)
        _ = state.apply([V2Fixture.event("turn-item.updated", payload: V2Fixture.assistant("new", ordinal: 51), sequence: 12)])
        XCTAssertEqual(state.latestLocalTurnOrdinal, 51)
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["parent-item", "new"])
    }

    func testHistoryMergePreservesLiveRowsDoesNotAdvanceStreamCursorAndRejectsOldCursor() throws {
        let live = V2Fixture.assistant("live", ordinal: 3, text: "Live")
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.patch(V2Fixture.snapshot(items: [live]), ["historyCursor": .string("older"), "hasMoreHistory": .bool(true), "latestLocalTurnOrdinal": .number(3)]))
        let older = V2Fixture.assistant("older", ordinal: 1, text: "Older")
        let staleLive = V2Fixture.patch(live, ["text": .string("Stale")])
        let page: JSONValue = .object(["snapshotSequence": .number(999), "items": .array([V2Fixture.row(older), V2Fixture.row(staleLive)]), "nextCursor": .null, "hasMoreHistory": .bool(false)])
        XCTAssertFalse(try state.appendHistory(page, beforeCursor: "wrong"))
        XCTAssertTrue(try state.appendHistory(page, beforeCursor: "older"))
        XCTAssertEqual(state.snapshotSequence, 10)
        XCTAssertEqual(state.normalizedSnapshot().thread.messages.map(\.text), ["Older", "Live"])
        XCTAssertNil(state.historyCursor)
        XCTAssertFalse(state.hasMoreHistory)
        // Fully expanded history restores append-on-miss, even below the watermark.
        _ = state.apply([V2Fixture.event("turn-item.updated", payload: V2Fixture.assistant("middle", ordinal: 2), sequence: 11)])
        XCTAssertEqual(state.projection.visibleTurnItems.map(\.sourceItemId), ["older", "middle", "live"])
    }

    func testHistoryCannotResurrectRolledBackRowsAndRetainedInterruptDependencyUsesCurrentCopy() throws {
        let old = V2Fixture.assistant("old", ordinal: 1)
        let interrupt = V2Fixture.item("stop", type: "run_interrupt_request", ordinal: 2, fields: ["message": .string("Current stop")])
        let snapshot = V2Fixture.patch(V2Fixture.snapshot(fields: ["runs": .array([V2Fixture.run()]), "turnItems": .array([interrupt])]), ["historyCursor": .string("older"), "hasMoreHistory": .bool(true)])
        var state = try OrchestrationV2ThreadState(snapshot: snapshot)
        let page: JSONValue = .object(["snapshotSequence": .number(10), "items": .array([V2Fixture.row(old), V2Fixture.row(interrupt)]), "nextCursor": .null, "hasMoreHistory": .bool(false)])
        _ = state.apply([V2Fixture.event("run.updated", payload: V2Fixture.run(status: "rolled_back"), sequence: 11)])
        XCTAssertTrue(try state.appendHistory(page, beforeCursor: "older"))
        XCTAssertTrue(state.projection.visibleTurnItems.isEmpty)
        var active = try OrchestrationV2ThreadState(snapshot: snapshot)
        XCTAssertTrue(try active.appendHistory(page, beforeCursor: "older"))
        XCTAssertEqual(active.projection.visibleTurnItems.map(\.sourceItemId), ["old", "stop"])
    }

    func testProviderTurnTerminalUpdateRetainsUsageAndSessionDetachRemovesOnlyTarget() throws {
        let turn = V2Fixture.providerTurn(usage: .object(["usedTokens": .number(123), "updatedAt": .string(V2Fixture.now)]))
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot(fields: ["providerTurns": .array([turn]), "providerSessions": .array([V2Fixture.session("one"), V2Fixture.session("two")])]))
        let result = state.apply([
            V2Fixture.event("provider-turn.updated", payload: V2Fixture.providerTurn(status: "completed"), sequence: 11),
            V2Fixture.event("provider-session.detached", payload: .object(["providerSessionId": .string("one"), "detachedAt": .string(V2Fixture.now)]), sequence: 12),
        ])
        XCTAssertFalse(result.refreshRequired)
        XCTAssertEqual(state.projection.providerTurns.first?.tokenUsage?.usedTokens, 123)
        XCTAssertEqual(state.projection.providerSessions.map(\.id), ["two"])
        XCTAssertEqual(state.projection.raw["providerTurns"]?.v2Array?.first?["tokenUsage"]?["usedTokens"], .number(123))
    }

    func testMismatchedThreadAndStaleSnapshotDoNotReplaceState() throws {
        var state = try OrchestrationV2ThreadState(snapshot: V2Fixture.snapshot())
        let event = V2Fixture.patch(V2Fixture.event("run.updated", payload: V2Fixture.run(), sequence: 11), ["event": .object(["id": .string("e"), "type": .string("run.updated"), "threadId": .string("other"), "occurredAt": .string(V2Fixture.now), "payload": V2Fixture.run()])])
        XCTAssertTrue(state.apply([event]).refreshRequired)
        XCTAssertEqual(state.snapshotSequence, 10)
        let stale = V2Fixture.patch(V2Fixture.snapshot(items: [V2Fixture.assistant("stale", ordinal: 1)]), ["kind": .string("snapshot"), "snapshotSequence": .number(9)])
        XCTAssertFalse(state.apply([stale]).changed)
        XCTAssertTrue(state.projection.visibleTurnItems.isEmpty)
    }
}

/// Wire-shaped fixtures follow orchestrationV2.ts, without adapter-only fields.
/// Helpers live in this owned test file so presentation tests use the same contract.
enum V2Fixture {
    static func load(_ name: String) throws -> JSONValue {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Wire/\(name).json")
        return try JSONDecoder.t3.decode(JSONValue.self, from: Data(contentsOf: url))
    }

    static let now = "2026-09-01T12:00:00.000Z"
    static func patch(_ value: JSONValue, _ fields: [String: JSONValue]) -> JSONValue {
        .object(value.v2Object.merging(fields, uniquingKeysWith: { _, next in next }))
    }
    static func projectionPatch(_ snapshot: JSONValue, _ fields: [String: JSONValue]) -> JSONValue {
        patch(snapshot, ["projection": patch(snapshot["projection"] ?? .null, fields)])
    }
    static var thread: JSONValue {
        .object([
            "id": .string("thread"), "projectId": .string("project"), "title": .string("Thread"),
            "providerInstanceId": .string("codex"), "modelSelection": .object(["instanceId": .string("codex"), "model": .string("gpt-5.4")]),
            "runtimeMode": .string("full-access"), "interactionMode": .string("default"),
            "branch": .null, "worktreePath": .null, "activeProviderThreadId": .null,
            "lineage": .object(["parentThreadId": .null, "relationshipToParent": .null, "rootThreadId": .string("thread")]),
            "forkedFrom": .null, "createdBy": .string("user"), "creationSource": .string("mobile"),
            "createdAt": .string(now), "updatedAt": .string(now), "archivedAt": .null,
            "settledOverride": .null, "settledAt": .null, "lastVisitedAt": .null, "deletedAt": .null,
        ])
    }
    static func watchedPullRequest(_ number: Int = 1, source: String = "manual") -> JSONValue {
        .object([
            "host": .string("github.com"), "repository": .string("example/repo"), "number": .number(Double(number)),
            "url": .string("https://github.com/example/repo/pull/\(number)"), "source": .string(source),
            "linkedAt": .string(now), "snapshot": .null, "stack": .null,
            "watch": .object([
                "startedAt": .string(now), "headSha": .null, "failedChecks": .array([]), "passed": .bool(false),
                "remarksThrough": .string(now), "remarkIds": .array([]), "conflicting": .bool(false), "wakes": .number(0),
            ]),
        ])
    }
    static func snapshot(items: [JSONValue] = [], fields: [String: JSONValue] = [:]) -> JSONValue {
        var projection: [String: JSONValue] = ["thread": thread, "updatedAt": .string(now)]
        for key in ["runs", "attempts", "nodes", "subagents", "providerSessions", "providerThreads", "providerTurns", "runtimeRequests", "messages", "plans", "checkpointScopes", "checkpoints", "contextHandoffs", "contextTransfers"] { projection[key] = .array([]) }
        projection["turnItems"] = .array(items)
        projection["visibleTurnItems"] = .array(items.enumerated().map { row($0.element, position: $0.offset) })
        return .object(["snapshotSequence": .number(10), "projection": .object(projection.merging(fields, uniquingKeysWith: { _, next in next }))])
    }
    static func row(_ item: JSONValue, visibility: String = "local", position: Int = 0) -> JSONValue {
        .object(["position": .number(Double(position)), "visibility": .string(visibility), "sourceThreadId": item["threadId"] ?? .null, "sourceItemId": item["id"] ?? .null, "item": item])
    }
    static func item(_ id: String, type: String, ordinal: Int, fields: [String: JSONValue] = [:]) -> JSONValue {
        patch(.object([
            "id": .string(id), "type": .string(type), "threadId": .string("thread"), "runId": .string("run"), "nodeId": .string("root"),
            "providerThreadId": .null, "providerTurnId": .null, "nativeItemRef": .null, "parentItemId": .null,
            "ordinal": .number(Double(ordinal)), "status": .string("running"), "title": .null,
            "startedAt": .string(now), "completedAt": .null, "updatedAt": .string(now),
        ]), fields)
    }
    static func assistant(_ id: String, ordinal: Int, text: String = "Answer") -> JSONValue {
        item(id, type: "assistant_message", ordinal: ordinal, fields: ["messageId": .string("message-\(id)"), "text": .string(text), "streaming": .bool(true)])
    }
    static func user(_ id: String, ordinal: Int, intent: String = "turn_start", runID: String = "run") -> JSONValue {
        item(id, type: "user_message", ordinal: ordinal, fields: ["messageId": .string("message-\(id)"), "inputIntent": .string(intent), "text": .string("Question"), "attachments": .array([]), "createdBy": .string("user"), "creationSource": .string("mobile"), "runId": .string(runID)])
    }
    static func run(_ id: String = "run", status: String = "running", ordinal: Int = 1) -> JSONValue {
        .object(["id": .string(id), "threadId": .string("thread"), "ordinal": .number(Double(ordinal)), "providerInstanceId": .string("codex"),
                 "modelSelection": thread["modelSelection"] ?? .null, "providerThreadId": .string("provider-thread"), "userMessageId": .string("message-\(id)"),
                 "rootNodeId": .string("root"), "activeAttemptId": .string("attempt"), "status": .string(status), "requestedAt": .string(now),
                 "startedAt": status == "queued" ? .null : .string(now), "completedAt": .null, "checkpointId": .null, "contextHandoffId": .null])
    }
    static func attempt(status: String) -> JSONValue {
        .object(["id": .string("attempt"), "runId": .string("run"), "attemptOrdinal": .number(1), "rootNodeId": .string("root"),
                 "providerInstanceId": .string("codex"), "providerThreadId": .string("provider-thread"), "providerTurnId": .null,
                 "reason": .string("initial"), "status": .string(status), "startedAt": .string(now), "completedAt": .null])
    }
    static func event(_ type: String, payload: JSONValue, sequence: Int) -> JSONValue {
        .object(["kind": .string("event"), "sequence": .number(Double(sequence)), "event": .object([
            "id": .string("event-\(sequence)"), "threadId": .string("thread"), "type": .string(type), "occurredAt": .string(now), "payload": payload,
        ])])
    }
    static func request(_ id: String, kind: String = "command", status: String = "pending", response: String = "live") -> JSONValue {
        var capability: [String: JSONValue] = ["type": .string(response)]
        if response == "live" { capability["providerSessionId"] = .string("session") }
        if response == "not_resumable" { capability["reason"] = .string("Session stopped") }
        return .object(["id": .string(id), "nodeId": .string("root"), "providerTurnId": .null, "nativeRequestRef": .null,
                        "kind": .string(kind), "status": .string(status), "responseCapability": .object(capability),
                        "createdAt": .string(now), "resolvedAt": status == "pending" ? .null : .string(now)])
    }
    static func providerTurn(status: String = "running", usage: JSONValue? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["id": .string("provider-turn"), "providerThreadId": .string("provider-thread"), "nodeId": .string("root"), "runAttemptId": .string("attempt"), "nativeTurnRef": .null, "ordinal": .number(1), "status": .string(status), "startedAt": .string(now), "completedAt": .null]
        fields["tokenUsage"] = usage
        return .object(fields)
    }
    static func session(_ id: String) -> JSONValue {
        .object(["id": .string(id), "driver": .string("codex"), "providerInstanceId": .string("codex"), "status": .string("ready"),
                 "cwd": .string("/tmp"), "model": .null, "capabilities": .object([:]), "createdAt": .string(now), "updatedAt": .string(now), "lastError": .null])
    }
}
