import SwiftUI

@main
@MainActor
struct T3CodeApp: App {
    @UIApplicationDelegateAdaptor(T3PlatformAppDelegate.self) private var appDelegate
    @StateObject private var model: FeatureRootModel
    @StateObject private var sceneCoordinator = PlatformSceneCoordinator.shared

    init() {
        NativeDiagnostics.shared.start()
        let client = NativeFeatureClient()
        let model = FeatureRootModel(client: client)
        _model = StateObject(wrappedValue: model)
        PlatformCloudDeliveryCoordinator.shared.install(
            controller: client.t3ConnectController
        )
        PlatformBackgroundRefreshCoordinator.shared.install { [weak model] in
            guard let model else { return false }
            return await model.refreshInBackground()
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView {
                PlatformRootView(model: model, sceneCoordinator: sceneCoordinator)
            }
        }
    }
}
