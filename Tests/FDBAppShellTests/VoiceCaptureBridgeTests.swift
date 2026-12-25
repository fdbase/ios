import FDBAppShell
import FDBCore
import FDBVoiceCapture
import Testing
import ToneUI

@Suite("FDBAppShell VoiceCapture Tone Bridge")
struct VoiceCaptureBridgeTests {
    @Test("Maps VoiceCaptureSnapshot and ToneMeetingPromotionDraft cleanly across layer boundaries")
    func mapsSnapshotAndPromotionDraft() {
        let snapshot = VoiceCaptureSnapshot(
            state: .interrupted,
            localSessionID: "cap-1",
            remoteSessionID: "cs_1",
            elapsedMs: 65_400,
            sealedSegmentCount: 2,
            pendingUploadCount: 1,
            currentRoute: AudioRouteDescriptor(uid: "bt-1", name: "BT", kind: .bluetoothHFP),
            interruptionCount: 1,
            isVoiceDetected: false
        )
        let model = VoiceCaptureToneBridge.statusBarModel(from: snapshot)
        #expect(model.phase == .interrupted)
        #expect(model.elapsedSeconds == 65)
        #expect(model.formattedElapsedTime == "01:05")
        #expect(model.routeLabel == "蓝牙耳机")
        #expect(model.pendingUploadCount == 1)
        #expect(model.canResume)

        let spaces = [
            TonePromotionSpaceOption(id: "sp_team", slug: "engineering", name: "研发团队"),
        ]
        let emptyDraft = ToneMeetingPromotionDraft()
        #expect(VoiceCaptureToneBridge.promotionRequest(from: emptyDraft, spaces: spaces) == nil)

        let readyDraft = ToneMeetingPromotionDraft(
            selectedSpaceID: "sp_team",
            stripRawAudio: true,
            redactSpeakers: true,
            includeVoiceprintMatches: false,
            note: "  已审阅  "
        )
        let req = VoiceCaptureToneBridge.promotionRequest(from: readyDraft, spaces: spaces)
        #expect(req?.targetSpaceID == "sp_team")
        #expect(req?.targetSpaceSlug == "engineering")
        #expect(req?.stripRawAudio == true)
        #expect(req?.redactSpeakers == true)
        #expect(req?.includeVoiceprintMatches == false)
        #expect(req?.note == "已审阅")
    }
}
