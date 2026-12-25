import FDBCore
import SwiftUI
import ToneIR
import ToneUI

public struct ChatRootView: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        VStack(spacing: ToneTokens.Spacing.space3) {
            Text("对话")
                .font(.system(size: ToneTokens.Typography.xl.size, weight: .semibold))
                .foregroundStyle(ToneTokens.Colors.ink.color(for: colorScheme))
        }
        .padding(ToneTokens.Spacing.cardPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ToneTokens.Colors.bg.color(for: colorScheme))
    }
}
