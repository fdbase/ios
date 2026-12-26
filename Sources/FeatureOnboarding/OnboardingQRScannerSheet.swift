import FDBCore
import SwiftUI
import ToneUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(VisionKit) && canImport(UIKit) && os(iOS)
import VisionKit
#endif

/// Native camera QR scanner sheet for `fdb://pair` workspace pairing codes with calm clipboard fallback
/// when camera hardware or VisionKit scanning is unavailable (e.g. iOS Simulator).
struct OnboardingQRScannerSheet: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let onPairLinkDetected: (String) -> Void
    let onClose: () -> Void

    @State private var scannerHintError: String?

    var body: some View {
        ToneSheet(title: "扫码连接工作区", onClose: onClose) {
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space4) {
                Text("将镜头对准电脑端生成的工作区配对二维码，核对信息后即可安全连接。")
                    .toneFont(.caption, weight: .regular)
                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))

                if let scannerHintError {
                    ToneInlineBanner(
                        title: "未识别到工作区配对码",
                        message: scannerHintError,
                        tone: .warning
                    )
                }

                scannerViewport

                VStack(spacing: ToneTokens.Spacing.space2) {
                    ToneButton(
                        "从剪贴板粘贴配对链接",
                        systemImage: "doc.on.clipboard",
                        variant: .secondary,
                        fullWidth: true,
                        accessibilityIdentifier: "onboarding_qr_paste_btn"
                    ) {
                        pasteFromClipboard()
                    }

                    ToneButton(
                        "关闭",
                        variant: .ghost,
                        fullWidth: true,
                        action: onClose
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var scannerViewport: some View {
        #if canImport(VisionKit) && canImport(UIKit) && os(iOS)
        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            VisionKitQRScannerRepresentable(
                onValidPairURI: { uri in
                    scannerHintError = nil
                    onPairLinkDetected(uri)
                },
                onUnrecognizedQR: {
                    scannerHintError = "当前二维码不是有效的工作区配对二维码，请扫描电脑端显示的配对码。"
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 260)
            .background(theme.colors.bgSubtle.color(for: colorScheme))
            .toneClipped(.lg)
            .toneBorder(
                theme.colors.borderColor(subtle: false, for: colorScheme, contrast: colorSchemeContrast),
                radius: ToneTokens.Radii.lg,
                lineWidth: 1.0
            )
            .accessibilityLabel("二维码取景框")
        } else {
            cameraUnavailableFallback
        }
        #else
        cameraUnavailableFallback
        #endif
    }

    private var cameraUnavailableFallback: some View {
        VStack(spacing: ToneTokens.Spacing.space2) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: ToneTokens.TouchTargets.iconXl, weight: .regular))
                .foregroundStyle(theme.colors.inkMuted.color(for: colorScheme))
                .accessibilityHidden(true)

            Text("当前设备暂不支持相机扫码")
                .toneFont(.sm, weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))

            Text("您可以直接从剪贴板粘贴电脑端复制的配对链接，或在上一页输入一次性配对码。")
                .toneFont(.xs, weight: .regular)
                .foregroundStyle(theme.colors.mutedInkColor(for: colorScheme, contrast: colorSchemeContrast))
                .multilineTextAlignment(.center)
        }
        .padding(ToneTokens.Spacing.space5)
        .frame(maxWidth: .infinity)
        .background(theme.colors.bgSubtle.color(for: colorScheme))
        .toneClipped(.lg)
        .toneBorder(
            theme.colors.borderColor(subtle: false, for: colorScheme, contrast: colorSchemeContrast),
            radius: ToneTokens.Radii.lg,
            lineWidth: 1.0
        )
    }

    private func pasteFromClipboard() {
        let rawClipboard: String?
        #if canImport(UIKit)
        rawClipboard = UIPasteboard.general.string
        #elseif canImport(AppKit)
        rawClipboard = NSPasteboard.general.string(forType: .string)
        #else
        rawClipboard = nil
        #endif

        guard let trimmed = rawClipboard?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            scannerHintError = "剪贴板中暂无内容，请先在电脑端复制配对链接或配对码。"
            return
        }

        if case .pair = FDBDeepLinkParser.parse(trimmed) {
            scannerHintError = nil
            onPairLinkDetected(trimmed)
        } else {
            scannerHintError = "剪贴板内容不是完整的工作区配对链接，请核对后重试。"
        }
    }
}

#if canImport(VisionKit) && canImport(UIKit) && os(iOS)
@MainActor
private struct VisionKitQRScannerRepresentable: UIViewControllerRepresentable {
    let onValidPairURI: (String) -> Void
    let onUnrecognizedQR: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onValidPairURI: onValidPairURI, onUnrecognizedQR: onUnrecognizedQR)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isGuidanceEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {
        if !context.coordinator.didEmitPairLink && !uiViewController.isScanning {
            try? uiViewController.startScanning()
        }
    }

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        if uiViewController.isScanning {
            uiViewController.stopScanning()
        }
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onValidPairURI: (String) -> Void
        let onUnrecognizedQR: () -> Void
        var didEmitPairLink: Bool = false
        private var lastRejectedPayload: String?

        init(
            onValidPairURI: @escaping (String) -> Void,
            onUnrecognizedQR: @escaping () -> Void
        ) {
            self.onValidPairURI = onValidPairURI
            self.onUnrecognizedQR = onUnrecognizedQR
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            inspect(items: addedItems, scanner: dataScanner)
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didTapOn item: RecognizedItem
        ) {
            inspect(items: [item], scanner: dataScanner)
        }

        private func inspect(items: [RecognizedItem], scanner: DataScannerViewController) {
            guard !didEmitPairLink else { return }
            for item in items {
                guard case let .barcode(barcode) = item,
                      let payload = barcode.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !payload.isEmpty else {
                    continue
                }
                if case .pair = FDBDeepLinkParser.parse(payload) {
                    didEmitPairLink = true
                    if scanner.isScanning {
                        scanner.stopScanning()
                    }
                    onValidPairURI(payload)
                    return
                } else if lastRejectedPayload != payload {
                    lastRejectedPayload = payload
                    onUnrecognizedQR()
                }
            }
        }
    }
}
#endif
