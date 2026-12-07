import Foundation
import SwiftUI
import Testing
@testable import T3Code

@MainActor
@Suite("Multi-scene iPad lifecycle and thread tracking")
struct PlatformMultiSceneTests {
    @Test
    func visibleThreadTrackerTracksAndSuppressesAcrossMultipleScenes() {
        let tracker = PlatformVisibleThreadTracker()
        let sceneA = UUID()
        let sceneB = UUID()

        tracker.setVisibleThread(environmentID: "env-1", wireID: "thread-a", sceneID: sceneA)
        tracker.setVisibleThread(environmentID: "env-1", wireID: "thread-b", sceneID: sceneB)

        #expect(tracker.suppresses(.thread(environmentID: "env-1", threadID: "thread-a")))
        #expect(tracker.suppresses(.thread(environmentID: "env-1", threadID: "thread-b")))
        #expect(!tracker.suppresses(.thread(environmentID: "env-1", threadID: "thread-c")))
        #expect(tracker.visibleThread(for: sceneA)?.wireID == "thread-a")
        #expect(tracker.visibleThread(for: sceneB)?.wireID == "thread-b")

        tracker.clear(environmentID: "env-1", wireID: "thread-a", sceneID: sceneA)
        #expect(!tracker.suppresses(.thread(environmentID: "env-1", threadID: "thread-a")))
        #expect(tracker.suppresses(.thread(environmentID: "env-1", threadID: "thread-b")))
        #expect(tracker.visibleThread?.wireID == "thread-b")

        tracker.clear(sceneID: sceneB)
        #expect(!tracker.suppresses(.thread(environmentID: "env-1", threadID: "thread-b")))
        #expect(tracker.visibleThread == nil)
    }

    @Test
    func sceneCoordinatorEntersBackgroundOnlyWhenAllScenesBackground() {
        let coordinator = PlatformSceneCoordinator()
        let sceneA = UUID()
        let sceneB = UUID()

        coordinator.register(sceneID: sceneA, phase: .active)
        coordinator.register(sceneID: sceneB, phase: .active)
        #expect(coordinator.hasActiveScene)
        #expect(coordinator.primarySceneID == sceneB)

        let bInactive = coordinator.scenePhaseChanged(sceneID: sceneB, phase: .inactive)
        #expect(!bInactive.enteredAppBackground)
        #expect(coordinator.hasActiveScene)
        #expect(coordinator.primarySceneID == sceneA)

        let bBackground = coordinator.scenePhaseChanged(sceneID: sceneB, phase: .background)
        #expect(!bBackground.enteredAppBackground)
        #expect(coordinator.hasActiveScene)

        let aInactive = coordinator.scenePhaseChanged(sceneID: sceneA, phase: .inactive)
        #expect(!aInactive.enteredAppBackground)
        #expect(!coordinator.hasActiveScene)

        let aBackground = coordinator.scenePhaseChanged(sceneID: sceneA, phase: .background)
        #expect(aBackground.enteredAppBackground)

        // Repeated background notification must not re-fire app backgrounding.
        let duplicateBackground = coordinator.scenePhaseChanged(sceneID: sceneA, phase: .background)
        #expect(!duplicateBackground.enteredAppBackground)

        // Returning to foreground fires becameAppActive once for the first scene.
        let aResume = coordinator.scenePhaseChanged(sceneID: sceneA, phase: .active)
        #expect(aResume.becameAppActive)
        #expect(!aResume.enteredAppBackground)
        #expect(coordinator.primarySceneID == sceneA)

        let bResume = coordinator.scenePhaseChanged(sceneID: sceneB, phase: .active)
        #expect(!bResume.becameAppActive)
        #expect(coordinator.primarySceneID == sceneB)
    }

    @Test
    func closingPrimarySceneTransfersOwnershipToSiblingScene() {
        let coordinator = PlatformSceneCoordinator()
        let sceneA = UUID()
        let sceneB = UUID()

        coordinator.register(sceneID: sceneA, phase: .active)
        coordinator.register(sceneID: sceneB, phase: .active)
        #expect(coordinator.isPrimaryScene(sceneB))
        #expect(!coordinator.isPrimaryScene(sceneA))

        let transition = coordinator.unregister(sceneID: sceneB)
        #expect(!transition.enteredAppBackground)
        #expect(coordinator.isPrimaryScene(sceneA))
        #expect(coordinator.hasActiveScene)
    }
}
