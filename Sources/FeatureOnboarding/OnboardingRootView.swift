import FDBCore
import SwiftUI
import ToneIR
import ToneUI

public struct OnboardingRootView: View {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public var body: some View {
        VStack(spacing: ToneTokens.Spacing.space3) {
            Text("连接工作区")
                .font(.system(size: ToneTokens.Typography.xl.size, weight: .semibold))
                .foregroundStyle(ToneTokens.Colors.ink.color(for: colorScheme))
            Text("扫描配对二维码或输入服务器地址以开始使用。")
                .font(.system(size: ToneTokens.Typography.base.size, weight: .regular))
                .foregroundStyle(ToneTokens.Colors.inkMuted.color(for: colorScheme))
                .multilineTextAlignment(.center)
        }
        .padding(ToneTokens.Spacing.cardPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ToneTokens.Colors.bg.color(for: colorScheme))
    }
}
