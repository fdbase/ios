import FDBAppShell
import SwiftUI

@main
struct FDBaseApp: App {
    @State private var router = FDBAppShellRouter()

    var body: some Scene {
        WindowGroup {
            FDBAppRootView(router: router)
                .onOpenURL { url in
                    router.handleIncomingURL(url)
                }
        }
    }
}
