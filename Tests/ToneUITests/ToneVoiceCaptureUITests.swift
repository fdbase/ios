import SwiftUI
import Testing
import ToneUI

@Suite("ToneUI Voice Capture Status Bar & Explicit Promotion Confirmation Card")
struct ToneVoiceCaptureUITests {
    @Test("Formats elapsed time cleanly and exposes semantic phase tones and pending upload badge")
    func statusBarModelFormattingAndSemantics() {
        let idle = ToneVoiceCaptureStatusBarModel(phase: .idle)
        #expect(idle.formattedElapsedTime == "00:00")
        #expect(idle.pendingUploadBadgeText == nil)
        #expect(idle.phase.semanticTone == .neutral)

        let recording = ToneVoiceCaptureStatusBarModel(
            phase: .recording,
            elapsedSeconds: 125,
            routeLabel: "蓝牙耳机",
            pendingUploadCount: 2,
            isVoiceDetected: true
        )
        #expect(recording.formattedElapsedTime == "02:05")
        #expect(recording.pendingUploadBadgeText == "待上传 2 段")
        #expect(recording.phase.semanticTone == .danger)

        let longSession = ToneVoiceCaptureStatusBarModel(phase: .interrupted, elapsedSeconds: 3_725, canResume: true)
        #expect(longSession.formattedElapsedTime == "01:02:05")
        #expect(longSession.phase.semanticTone == .warning)
        #expect(ToneVoiceCapturePhase.reconnecting.semanticTone == .info)
        #expect(ToneVoiceCapturePhase.finalizing.semanticTone == .ai)
    }

    @Test("Promotion draft requires explicit target space selection before allowing confirmation")
    func promotionDraftExplicitConfirmationGate() {
        var draft = ToneMeetingPromotionDraft()
        #expect(!draft.canConfirm)
        #expect(!draft.stripRawAudio)
        #expect(!draft.redactSpeakers)
        #expect(!draft.includeVoiceprintMatches)

        draft.selectedSpaceID = "   "
        #expect(!draft.canConfirm)

        draft.selectedSpaceID = "sp_team_1"
        draft.stripRawAudio = true
        draft.redactSpeakers = true
        #expect(draft.canConfirm)
    }

    @Test("Instantiates ToneVoiceCaptureStatusBar and ToneMeetingPromotionCard cleanly under ToneTheme")
    @MainActor
    func instantiatesViewsWithoutHardcodedColors() {
        let statusView = ToneVoiceCaptureStatusBar(
            model: ToneVoiceCaptureStatusBarModel(
                phase: .interrupted,
                elapsedSeconds: 95,
                routeLabel: "内置麦克风",
                pendingUploadCount: 3,
                statusDetail: "来电结束后将自动续录",
                canResume: true
            ),
            onStart: {},
            onStop: {},
            onResume: {},
            onRetryUploads: {}
        )
        .toneTheme(ToneTheme())
        _ = statusView

        var draft = ToneMeetingPromotionDraft(selectedSpaceID: "sp_eng", stripRawAudio: true, redactSpeakers: true)
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let promotionView = ToneMeetingPromotionCard(
            model: ToneMeetingPromotionCardModel(
                meetingTitle: "产品评审会",
                sourceSpaceName: "个人空间",
                targetSpaces: [
                    TonePromotionSpaceOption(id: "sp_eng", slug: "engineering", name: "研发团队"),
                    TonePromotionSpaceOption(id: "sp_prod", slug: "product", name: "产品团队"),
                ]
            ),
            draft: binding,
            onConfirm: {},
            onCancel: {}
        )
        .toneTheme(ToneTheme())
        _ = promotionView
    }
}
