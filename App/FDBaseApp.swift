import FDBAppShell
import SwiftUI

@main
struct FDBaseApp: App {
    var body: some Scene {
        WindowGroup {
            FDBWindowSceneView()
        }
    }
}

/// Per-scene root view giving each iPadOS `WindowGroup` scene its own independent
/// ``FDBAppShellRouter`` (Zero-FOUC Frame-1 bootstrapped) while sharing the lazy
/// process-level ``AppContainer/sharedLive`` singleton.
private struct FDBWindowSceneView: View {
    @State private var router = FDBAppShellRouter.bootstrapped()

    var body: some View {
        FDBAppRootView(router: router, container: AppContainer.sharedLive)
            .onOpenURL { url in
                router.handleIncomingURL(url)
            }
    }
}
