import FDBAppShell
import FDBSystemIntegrations
import SwiftUI
#if canImport(CoreSpotlight)
import CoreSpotlight
#endif

@main
struct FDBaseApp: App {
    var body: some Scene {
        WindowGroup {
            FDBWindowSceneView()
        }
    }
}

/// Per-scene root view giving each iPadOS `WindowGroup` scene its own independent
/// ``FDBAppShellRouter`` (Zero-FOUC Frame-1 bootstrapped) while selecting either the
/// deterministic `--uitest-hermetic` fixture container or ``AppContainer/sharedLive``.
private struct FDBWindowSceneView: View {
    @State private var router = FDBAppShellRouter.bootstrapped()

    private var resolvedContainer: AppContainer {
        if FDBLaunchArguments.isHermeticUITestLaunch() {
            return AppContainer.sharedHermeticUITest
        }
        return AppContainer.sharedLive
    }

    var body: some View {
        let container = resolvedContainer

        FDBAppRootView(router: router, container: container)
            .onOpenURL { url in
                router.handleIncomingURL(url)
            }
            .onSpotlightContinuation(router: router, container: container)
    }
}

private extension View {
    @ViewBuilder
    func onSpotlightContinuation(router: FDBAppShellRouter, container: AppContainer) -> some View {
        #if canImport(CoreSpotlight)
        onContinueUserActivity(CSSearchableItemActionType) { activity in
            Task { @MainActor in
                _ = await router.handleIncomingUserActivity(activity, using: container)
            }
        }
        #else
        onContinueUserActivity(FDBSpotlightCodec.searchableActivityType) { activity in
            Task { @MainActor in
                _ = await router.handleIncomingUserActivity(activity, using: container)
            }
        }
        #endif
    }
}
