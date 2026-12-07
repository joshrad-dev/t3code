import Combine
import Foundation
import SwiftUI

private struct PlatformSceneIDEnvironmentKey: EnvironmentKey {
    static let defaultValue: UUID = PlatformVisibleThreadTracker.defaultSceneID
}

extension EnvironmentValues {
    var platformSceneID: UUID {
        get { self[PlatformSceneIDEnvironmentKey.self] }
        set { self[PlatformSceneIDEnvironmentKey.self] = newValue }
    }
}

/// Scene navigation owns this state. Wire IDs are never compared across hosts.
/// Tracks visible threads per scene so multi-window iPad sessions suppress
/// foreground notifications for every open window without clobbering each other.
@MainActor
final class PlatformVisibleThreadTracker: ObservableObject {
    static let shared = PlatformVisibleThreadTracker()
    static let defaultSceneID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    struct Thread: Equatable, Hashable, Sendable {
        let environmentID: String
        let wireID: String
    }

    @Published private(set) var visibleThreadsByScene: [UUID: Thread] = [:]
    @Published private(set) var visibleThread: Thread?

    private var sceneOrder: [UUID] = []

    func setVisibleThread(
        environmentID: String,
        wireID: String,
        sceneID: UUID = PlatformVisibleThreadTracker.defaultSceneID
    ) {
        let thread = Thread(environmentID: environmentID, wireID: wireID)
        visibleThreadsByScene[sceneID] = thread
        sceneOrder.removeAll { $0 == sceneID }
        sceneOrder.append(sceneID)
        visibleThread = thread
    }

    func clear(
        environmentID: String,
        wireID: String,
        sceneID: UUID = PlatformVisibleThreadTracker.defaultSceneID
    ) {
        let target = Thread(environmentID: environmentID, wireID: wireID)
        guard visibleThreadsByScene[sceneID] == target else { return }
        visibleThreadsByScene.removeValue(forKey: sceneID)
        sceneOrder.removeAll { $0 == sceneID }
        visibleThread = sceneOrder.last.flatMap { visibleThreadsByScene[$0] }
    }

    func clear(sceneID: UUID) {
        guard visibleThreadsByScene.removeValue(forKey: sceneID) != nil else { return }
        sceneOrder.removeAll { $0 == sceneID }
        visibleThread = sceneOrder.last.flatMap { visibleThreadsByScene[$0] }
    }

    func clear() {
        visibleThreadsByScene.removeAll()
        sceneOrder.removeAll()
        visibleThread = nil
    }

    func visibleThread(for sceneID: UUID) -> Thread? {
        visibleThreadsByScene[sceneID]
    }

    func suppresses(_ route: PlatformRoute?) -> Bool {
        guard !visibleThreadsByScene.isEmpty, let route else { return false }
        let target: Thread
        switch route {
        case let .thread(environmentID, threadID),
             let .threadDestination(environmentID, threadID, _):
            guard let environmentID else { return false }
            target = Thread(environmentID: environmentID, wireID: threadID)
        default:
            return false
        }
        return visibleThreadsByScene.values.contains(target)
    }
}
