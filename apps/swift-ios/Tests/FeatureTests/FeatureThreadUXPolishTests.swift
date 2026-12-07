import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import T3Code

@Suite("Thread UX polish policies")
struct FeatureThreadUXPolishTests {
    @Test
    func shortUserMessagesSkipFoldMeasurement() {
        #expect(!FeatureCollapsibleUserMessagePolicy.mayExceedThreshold("Fix the button color."))
        #expect(!FeatureCollapsibleUserMessagePolicy.mayExceedThreshold("line 1\nline 2\nline 3\nline 4\nline 5"))
    }

    @Test
    func longOrMultilineUserMessagesEnableFoldMeasurement() {
        #expect(FeatureCollapsibleUserMessagePolicy.mayExceedThreshold(String(repeating: "a", count: 241)))
        #expect(FeatureCollapsibleUserMessagePolicy.mayExceedThreshold("1\n2\n3\n4\n5\n6\n7"))
    }

    @Test
    func userMessageFoldsOnlyAboveDoubleCollapsedHeight() {
        #expect(FeatureCollapsibleUserMessagePolicy.foldedHeight == 176)
        #expect(FeatureCollapsibleUserMessagePolicy.foldThreshold == 352)
        #expect(!FeatureCollapsibleUserMessagePolicy.shouldFold(measuredHeight: 352))
        #expect(FeatureCollapsibleUserMessagePolicy.shouldFold(measuredHeight: 353))
    }

    @Test
    func promptSuggestionEqualityAndToolSurfaceDestinations() {
        let first = FeaturePromptSuggestion(runID: "run-1", text: "Run tests")
        let second = FeaturePromptSuggestion(runID: "run-1", text: "Run tests")
        let third = FeaturePromptSuggestion(runID: "run-2", text: "Run tests")
        #expect(first == second)
        #expect(first != third)
        #expect(FeatureThreadToolSurface.review.destination == .review)
        #expect(FeatureThreadToolSurface.files.destination == .files(path: nil, line: nil))
        #expect(FeatureThreadToolSurface.terminal(nil).isTerminal)
    }

    @Test
    func inspectorPresentationRoutesEligibleToolsOnRegularWidthOnly() {
        for surface in [
            FeatureThreadToolSurface.files,
            .file("README.md", line: 10),
            .review,
            .sourceControl(.git),
            .terminal(nil),
        ] {
            #expect(FeatureThreadInspectorPresentation.displaysInInspector(surface: surface, horizontalSizeClass: .regular))
            #expect(!FeatureThreadInspectorPresentation.displaysInInspector(surface: surface, horizontalSizeClass: .compact))
            #expect(FeatureThreadInspectorTab.tab(for: surface) != nil)
        }
        #expect(!FeatureThreadInspectorPresentation.displaysInInspector(surface: .devices, horizontalSizeClass: .regular))
        #expect(!FeatureThreadInspectorPresentation.displaysInInspector(surface: .browser(nil), horizontalSizeClass: .regular))
        #expect(!FeatureThreadInspectorPresentation.displaysInInspector(surface: nil, horizontalSizeClass: .regular))
    }

    @Test
    func sideChatCommandParserParsesSideAndBtwPrefixesOnly() {
        #expect(FeatureSideChatCommandParser.parsePrompt(from: "/side check logs") == "check logs")
        #expect(FeatureSideChatCommandParser.parsePrompt(from: "  /btw   what does this do?  ") == "what does this do?")
        #expect(FeatureSideChatCommandParser.parsePrompt(from: "/SIDE explain diff") == "explain diff")
        #expect(FeatureSideChatCommandParser.parsePrompt(from: "/side") == nil)
        #expect(FeatureSideChatCommandParser.parsePrompt(from: "/side   ") == nil)
        #expect(FeatureSideChatCommandParser.parsePrompt(from: "/sideways test") == nil)
        #expect(FeatureSideChatCommandParser.parsePrompt(from: "hello /side test") == nil)
    }

    @Test
    func composerMenuIncludesSideAndBtwWhenEnabledAtStartOfDraft() {
        let trigger = FeatureComposerTrigger(kind: .slashCommand, query: "", range: 0..<1)
        let enabled = FeatureComposerMenuBuilder.items(
            trigger: trigger,
            providers: [],
            currentSelection: nil,
            threadSelection: nil,
            powerFeatures: .disabled,
            pathEntries: [],
            allowSideChat: true
        )
        #expect(enabled.contains(.sideChatCommand("side")))
        #expect(enabled.contains(.sideChatCommand("btw")))

        let disabled = FeatureComposerMenuBuilder.items(
            trigger: trigger,
            providers: [],
            currentSelection: nil,
            threadSelection: nil,
            powerFeatures: .disabled,
            pathEntries: [],
            allowSideChat: false
        )
        #expect(!disabled.contains(.sideChatCommand("side")))
        #expect(!disabled.contains(.sideChatCommand("btw")))
    }

    @Test
    func sideChatsAreFilteredOutOfMainWorkspaceSections() {
        let parent = FeatureThread(id: "env/parent", wireID: "parent", projectID: "proj", title: "Parent")
        let sideChat = FeatureThread(
            id: "env/side",
            wireID: "side",
            parentThreadID: "env/parent",
            isSideChat: true,
            projectID: "proj",
            title: "Quick question"
        )
        let snapshot = FeatureSnapshot(threads: [parent, sideChat])
        let sections = DailyUXSidebarIndex(snapshot: snapshot)
        #expect(sections.active.map(\.id) == ["env/parent"])
        #expect(sections.pinned.isEmpty)
        #expect(sections.working.isEmpty)
        #expect(sections.snoozed.isEmpty)
        #expect(sections.settled.isEmpty)
    }

    @Test
    func liveWorkLogGroupsConsecutiveActiveToolRowsAndPreservesFailures() throws {
        func commandItem(
            id: String,
            ordinal: Int,
            itemStatus: String,
            command: String,
            exitCode: Int? = nil
        ) -> JSONValue {
            var fields: [String: JSONValue] = [
                "status": .string(itemStatus),
                "command": .string(command),
            ]
            if let exitCode {
                fields["exitCode"] = .number(Double(exitCode))
            }
            return V2Fixture.item(id, type: "command_execution", ordinal: ordinal, fields: fields)
        }

        func renderMessages(items: [JSONValue], runStatus: String) throws -> [FeatureMessage] {
            let thread = try OrchestrationV2ThreadState(
                snapshot: V2Fixture.snapshot(
                    items: items,
                    fields: ["runs": .array([V2Fixture.run(status: runStatus)])]
                )
            ).normalizedSnapshot().thread
            let renderer = FeatureV2TimelineRenderer()
            return renderer.update(
                thread: thread,
                changedMessages: nil,
                changedActivities: nil,
                mapMessage: { FeatureMessage(id: $0.id, role: .assistant, text: $0.text) },
                date: { _ in .distantPast }
            )
        }

        // Single active step stays directly visible without collapsing.
        let singleActive = try renderMessages(
            items: [commandItem(id: "cmd-1", ordinal: 1, itemStatus: "running", command: "swift test")],
            runStatus: "running"
        )
        let singleFolded = FeatureV2TurnFolding.messages(singleActive, expandedIDs: [])
        #expect(singleFolded.count == 1)
        #expect(singleFolded.first?.v2FoldID == nil)

        // Two or more active steps collapse into a live work-log fold.
        let activeMessages = try renderMessages(
            items: [
                commandItem(id: "cmd-1", ordinal: 1, itemStatus: "completed", command: "git status"),
                commandItem(id: "cmd-2", ordinal: 2, itemStatus: "running", command: "swift test"),
            ],
            runStatus: "running"
        )
        let liveFolded = FeatureV2TurnFolding.messages(activeMessages, expandedIDs: [])
        #expect(liveFolded.count == 1)
        let liveFold = try #require(liveFolded.first)
        let liveFoldID = try #require(liveFold.v2FoldID)
        #expect(liveFold.state == .streaming)
        #expect(liveFold.text == "Working · 2 steps")
        #expect(liveFold.activeWorkLabel?.contains("swift test") == true)

        let expandedLive = FeatureV2TurnFolding.messages(activeMessages, expandedIDs: [liveFoldID])
        #expect(expandedLive.filter { $0.v2FoldID == nil }.map(\.id) == activeMessages.map(\.id))

        // Failed runs fold prior non-failed work steps while keeping the failing row visible.
        let failedMessages = try renderMessages(
            items: [
                commandItem(id: "cmd-1", ordinal: 1, itemStatus: "completed", command: "git status"),
                commandItem(id: "cmd-2", ordinal: 2, itemStatus: "completed", command: "git diff"),
                commandItem(id: "cmd-3", ordinal: 3, itemStatus: "failed", command: "xcodebuild", exitCode: 1),
            ],
            runStatus: "failed"
        )
        let failedFolded = FeatureV2TurnFolding.messages(failedMessages, expandedIDs: [])
        #expect(failedFolded.count == 2)
        #expect(failedFolded[0].v2FoldID != nil)
        #expect(failedFolded[0].text == "Work log · 2 steps")
        #expect(failedFolded[0].state == .complete)
        #expect(failedFolded[1].v2WorkItems?.first?.indicatesFailure == true)
    }
}
