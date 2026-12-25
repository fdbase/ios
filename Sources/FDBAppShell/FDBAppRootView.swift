import FDBCore
import FDBNetworking
import FDBPersistence
import FDBSecurity
import FeatureApprovals
import FeatureChat
import FeatureHub
import FeatureOnboarding
import FeatureSettings
import FeatureSpaces
import SwiftUI
import ToneIR
import ToneUI

/// Lightweight composition root state for `FDBAppShell`.
@Observable
@MainActor
public final class FDBAppShellRouter {
    public var activeDeepLink: FDBDeepLink?

    public init(activeDeepLink: FDBDeepLink? = nil) {
        self.activeDeepLink = activeDeepLink
    }

    @discardableResult
    public func handleIncomingURL(_ url: URL) -> Bool {
        guard let parsed = FDBDeepLinkParser.parse(url) else {
            return false
        }
        activeDeepLink = parsed
        return true
    }
}

/// Top-level SwiftUI root hosted by `ios/App/FDBaseApp.swift`.
/// System `.onOpenURL` is handled once by `FDBaseApp` to avoid duplicate deep-link dispatch.
public struct FDBAppRootView: View {
    private let router: FDBAppShellRouter
    @Environment(\.colorScheme) private var colorScheme

    public init(router: FDBAppShellRouter) {
        self.router = router
    }

    public var body: some View {
        Group {
            switch router.activeDeepLink {
            case .hub:
                HubRootView()
            case .chat:
                ChatRootView()
            case .approvals, .approvalDetail:
                ApprovalsRootView()
            case .spaces, .spaceDetail:
                SpacesRootView()
            case .settings:
                SettingsRootView()
            case .pair, .authCallback, .none:
                OnboardingRootView()
            }
        }
        .background(ToneTokens.Colors.bg.color(for: colorScheme))
    }
}
