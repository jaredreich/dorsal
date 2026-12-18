import UIKit
import CarPlay

final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var coordinator: CarPlayCoordinator?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        Task { @MainActor in
            // AppDelegate builds the environment at launch, before any scene
            // connects, including a CarPlay cold launch with no phone UI.
            let environment = AppEnvironment.bootstrap()
            let coordinator = environment.makeCarPlayCoordinator()
            self.coordinator = coordinator
            coordinator.connect(interfaceController)
        }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        Task { @MainActor in
            self.coordinator?.disconnect()
            self.coordinator = nil
        }
    }
}
