import Foundation

/// Restores wire-omitted turn-item and subagent bodies (`dedupeBodies=1` / `acceptDedupedBodies: true`)
/// from the matching records in the projection, matching `packages/shared/src/orchestrationV2DedupedBodies.ts`.
public enum OrchestrationV2DedupedBodies {
    public static func restoreSubagentBodies(
        _ subagent: OrchestrationV2Subagent,
        previous: OrchestrationV2Subagent?
    ) throws -> OrchestrationV2Subagent {
        guard let previous else { return subagent }
        let restorePrompt = subagent.raw["promptOmitted"]?.boolValue == true
            && previous.raw["promptOmitted"]?.boolValue != true
        let restoreResult = subagent.raw["resultOmitted"]?.boolValue == true
            && previous.raw["resultOmitted"]?.boolValue != true
        guard restorePrompt || restoreResult else { return subagent }
        var fields = subagent.raw.v2Object
        if restorePrompt {
            fields.removeValue(forKey: "promptOmitted")
            fields["prompt"] = .string(previous.prompt)
        }
        if restoreResult {
            fields.removeValue(forKey: "resultOmitted")
            fields["result"] = previous.result.map(JSONValue.string) ?? .null
        }
        return try OrchestrationV2Subagent(json: .object(fields))
    }

    public static func restoreTurnItemBodies(
        _ item: OrchestrationV2TurnItem,
        from projection: OrchestrationV2ThreadProjection
    ) throws -> OrchestrationV2TurnItem {
        try restoreTurnItemBodies(
            item,
            messageText: { id in projection.messages.last(where: { $0.id == id })?.text },
            checkpointRawFiles: { id in projection.checkpoints.last(where: { $0.id == id })?.raw["files"] },
            subagent: { id in projection.subagents.last(where: { $0.id == id }) }
        )
    }

    /// Call on every decoded snapshot (after `turnItemsOmitLocalVisible` restoration)
    /// before reducers or display caches consume it.
    public static func restoreSnapshotBodies(
        _ projection: OrchestrationV2ThreadProjection
    ) throws -> OrchestrationV2ThreadProjection {
        let hasMarked = projection.turnItems.contains(where: hasOmittedBody)
            || projection.visibleTurnItems.contains {
                ($0.isLocal || $0.sourceThreadId == projection.thread.id) && hasOmittedBody($0.item)
            }
        guard hasMarked else { return projection }

        let messages = Dictionary(projection.messages.map { ($0.id, $0.text) }, uniquingKeysWith: { _, last in last })
        let checkpoints = Dictionary(
            projection.checkpoints.compactMap { checkpoint in
                checkpoint.raw["files"].map { (checkpoint.id, $0) }
            },
            uniquingKeysWith: { _, last in last }
        )
        let subagents = Dictionary(projection.subagents.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })

        var restoredByID: [String: OrchestrationV2TurnItem] = [:]
        func restoreOnce(_ item: OrchestrationV2TurnItem) throws -> OrchestrationV2TurnItem {
            if let cached = restoredByID[item.id] { return cached }
            let restored = try restoreTurnItemBodies(
                item,
                messageText: { messages[$0] },
                checkpointRawFiles: { checkpoints[$0] },
                subagent: { subagents[$0] }
            )
            restoredByID[item.id] = restored
            return restored
        }

        var next = projection
        for index in next.visibleTurnItems.indices {
            let row = next.visibleTurnItems[index]
            // Inherited rows belong to another thread, whose records this projection lacks.
            guard row.isLocal || row.sourceThreadId == projection.thread.id else { continue }
            next.visibleTurnItems[index].item = try restoreOnce(row.item)
        }
        for index in next.turnItems.indices {
            next.turnItems[index] = try restoreOnce(next.turnItems[index])
        }
        return next
    }

    private static func hasOmittedBody(_ item: OrchestrationV2TurnItem) -> Bool {
        item.raw["textOmitted"]?.boolValue == true
            || item.raw["filesOmitted"]?.boolValue == true
            || item.raw["promptOmitted"]?.boolValue == true
            || item.raw["resultOmitted"]?.boolValue == true
    }

    private static func restoreTurnItemBodies(
        _ item: OrchestrationV2TurnItem,
        messageText: (String) -> String?,
        checkpointRawFiles: (String) -> JSONValue?,
        subagent: (String) -> OrchestrationV2Subagent?
    ) throws -> OrchestrationV2TurnItem {
        switch item.content {
        case let .userMessage(messageID, _, _, _, _),
             let .assistantMessage(messageID, _, _, _):
            guard item.raw["textOmitted"]?.boolValue == true,
                  let text = messageText(messageID) else { return item }
            var fields = item.raw.v2Object
            fields.removeValue(forKey: "textOmitted")
            fields["text"] = .string(text)
            return try OrchestrationV2TurnItem(json: .object(fields))
        case let .checkpoint(checkpointID, _, _):
            guard item.raw["filesOmitted"]?.boolValue == true,
                  let rawFiles = checkpointRawFiles(checkpointID) else { return item }
            var fields = item.raw.v2Object
            fields.removeValue(forKey: "filesOmitted")
            fields["files"] = rawFiles
            return try OrchestrationV2TurnItem(json: .object(fields))
        case let .subagent(subagentID, _, _, _, _):
            let promptOmitted = item.raw["promptOmitted"]?.boolValue == true
            let resultOmitted = item.raw["resultOmitted"]?.boolValue == true
            guard (promptOmitted || resultOmitted), let record = subagent(subagentID) else { return item }
            let restorePrompt = promptOmitted && record.raw["promptOmitted"]?.boolValue != true
            let restoreResult = resultOmitted && record.raw["resultOmitted"]?.boolValue != true
            guard restorePrompt || restoreResult else { return item }
            var fields = item.raw.v2Object
            if restorePrompt {
                fields.removeValue(forKey: "promptOmitted")
                fields["prompt"] = .string(record.prompt)
            }
            if restoreResult {
                fields.removeValue(forKey: "resultOmitted")
                fields["result"] = record.result.map(JSONValue.string) ?? .null
            }
            return try OrchestrationV2TurnItem(json: .object(fields))
        default:
            return item
        }
    }
}
