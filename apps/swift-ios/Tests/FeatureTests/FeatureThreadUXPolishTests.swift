import CoreGraphics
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
}
