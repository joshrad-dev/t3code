import Foundation

/// Optional display folds. The authoritative message array stays unchanged;
/// opening a fold restores each row in its original position.
enum FeatureV2TurnFolding {
    private struct RunKey: Hashable {
        let threadID: String
        let runID: String
        let visibility: String
    }

    static func messages(_ messages: [FeatureMessage], expandedIDs: Set<String>) -> [FeatureMessage] {
        var firstAssistant: [RunKey: String] = [:]
        var lastAssistant: [RunKey: String] = [:]
        var blockedRuns: Set<RunKey> = []
        var activeRuns: Set<RunKey> = []
        for message in messages {
            guard let key = runKey(message) else { continue }
            let runStatus = message.v2Timeline?.runStatus
            let isLiveRun = message.state == .streaming
                || ["preparing", "starting", "running", "waiting"].contains(runStatus ?? "")
                || message.v2WorkItems?.contains(where: {
                    ["pending", "running", "waiting"].contains($0.source.status)
                }) == true
            if isLiveRun {
                activeRuns.insert(key)
            }
            if message.state == .streaming || runStatus != "completed"
                || message.v2Timeline?.itemType == "run_interrupt_result"
                || message.v2WorkItems?.contains(where: { $0.indicatesFailure || $0.source.itemType == "run_interrupt_result" }) == true {
                blockedRuns.insert(key)
            }
            if message.role == .assistant {
                firstAssistant[key] = firstAssistant[key] ?? message.id
                lastAssistant[key] = message.id
            }
        }
        var result: [FeatureMessage] = []
        var pending: [FeatureMessage] = []
        var pendingKey: RunKey?
        func flush() {
            guard let first = pending.first, let key = pendingKey else {
                pending.removeAll(keepingCapacity: true)
                pendingKey = nil
                return
            }
            let isCompletedRunFold = !blockedRuns.contains(key)
            let workItems = pending.flatMap { $0.v2WorkItems ?? [] }
            let nonCompactionWorkCount = workItems.filter { $0.source.itemType != "compaction" }.count
            // Completed runs fold any work group; active/failed runs fold consecutive
            // non-failed tool rows once there are at least 2 work steps so live turns
            // stay compact without hiding a single active command or any failure row.
            let shouldFold = isCompletedRunFold
                ? nonCompactionWorkCount > 0
                : nonCompactionWorkCount >= 2
            if shouldFold {
                let id = "v2-fold:\(first.id)"
                let isLive = activeRuns.contains(key) && (
                    pending.contains { $0.state == .streaming }
                        || workItems.contains { ["pending", "running", "waiting"].contains($0.source.status) }
                )
                let text = isCompletedRunFold
                    ? completedLabel(first.v2Timeline, stepCount: nonCompactionWorkCount)
                    : liveOrPartialLabel(isLive: isLive, stepCount: nonCompactionWorkCount)
                var fold = FeatureMessage(
                    id: id,
                    role: .system,
                    text: text,
                    createdAt: first.createdAt,
                    state: isLive ? .streaming : .complete
                )
                fold.v2Timeline = first.v2Timeline
                fold.v2FoldID = id
                if isLive {
                    fold.activeWorkLabel = latestActiveStepTitle(in: workItems)
                }
                result.append(fold)
                if expandedIDs.contains(id) { result.append(contentsOf: pending) }
            } else {
                result.append(contentsOf: pending)
            }
            pending.removeAll(keepingCapacity: true)
            pendingKey = nil
        }
        for message in messages {
            let key = runKey(message)
            let plainWork = message.role == .tool && message.v2WorkItems?.allSatisfy {
                !$0.isStandaloneContent
                    && !$0.indicatesFailure
                    && ["reasoning", "command_execution", "dynamic_tool", "file_change", "file_search", "web_search", "compaction"].contains($0.source.itemType)
            } == true
            let intermediateAssistant = message.role == .assistant && key.map {
                !blockedRuns.contains($0) && firstAssistant[$0] != message.id && lastAssistant[$0] != message.id
            } == true
            if let key, plainWork || intermediateAssistant {
                if pendingKey != nil, pendingKey != key { flush() }
                pendingKey = key
                pending.append(message)
            } else {
                flush()
                result.append(message)
            }
        }
        flush()
        return result
    }

    private static func runKey(_ message: FeatureMessage) -> RunKey? {
        guard let source = message.v2Timeline, let runID = source.runID else { return nil }
        return RunKey(threadID: source.sourceThreadID, runID: runID, visibility: source.visibility)
    }

    private static func completedLabel(_ source: OrchestrationV2TimelineMetadata?, stepCount: Int) -> String {
        guard let start = (source?.runStartedAt).flatMap(parseDate),
              let end = (source?.runCompletedAt).flatMap(parseDate), end >= start else {
            return stepCount > 1 ? "Worked · \(stepCount) steps" : "Worked"
        }
        let seconds = Int(end.timeIntervalSince(start))
        let duration = seconds < 60 ? "Worked for \(seconds)s" : "Worked for \(seconds / 60)m \(seconds % 60)s"
        return stepCount > 1 ? "\(duration) · \(stepCount) steps" : duration
    }

    private static func liveOrPartialLabel(isLive: Bool, stepCount: Int) -> String {
        let steps = stepCount == 1 ? "1 step" : "\(stepCount) steps"
        return isLive ? "Working · \(steps)" : "Work log · \(steps)"
    }

    private static func latestActiveStepTitle(in items: [FeatureV2WorkItem]) -> String? {
        if let active = items.last(where: { ["pending", "running", "waiting"].contains($0.source.status) }) {
            let title = active.source.itemType == "reasoning" ? "Thinking" : active.title
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let fallback = items.last?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return fallback.isEmpty ? nil : fallback
    }

    private static func parseDate(_ value: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }
}
