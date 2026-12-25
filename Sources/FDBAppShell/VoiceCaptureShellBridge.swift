import FDBCore
import FDBVoiceCapture
import Foundation
import ToneUI

/// Thin Layer 4 composition bridge mapping `FDBVoiceCapture` / `FDBCore` domain snapshots
/// into pure Layer 0 `ToneUI` visual models without breaking the strict module DAG.
public enum VoiceCaptureToneBridge: Sendable {
    public static func statusBarModel(from snapshot: VoiceCaptureSnapshot) -> ToneVoiceCaptureStatusBarModel {
        let phase: ToneVoiceCapturePhase
        switch snapshot.state {
        case .idle:
            phase = .idle
        case .recording:
            phase = .recording
        case .interrupted:
            phase = .interrupted
        case .reconnecting:
            phase = .reconnecting
        case .finalizing:
            phase = .finalizing
        case .error:
            phase = .error
        }

        return ToneVoiceCaptureStatusBarModel(
            phase: phase,
            elapsedSeconds: Int(max(0, snapshot.elapsedMs / 1000)),
            routeLabel: snapshot.currentRoute.kind.humanLabel,
            pendingUploadCount: snapshot.pendingUploadCount,
            isVoiceDetected: snapshot.isVoiceDetected,
            statusDetail: snapshot.lastError?.message,
            canResume: snapshot.state == .interrupted
        )
    }

    public static func promotionRequest(
        from draft: ToneMeetingPromotionDraft,
        spaces: [TonePromotionSpaceOption]
    ) -> PromoteMeetingRequest? {
        guard let selectedID = draft.selectedSpaceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selectedID.isEmpty else {
            return nil
        }
        let matched = spaces.first { $0.id == selectedID }
        let trimmedNote = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        return PromoteMeetingRequest(
            targetSpaceID: matched?.id ?? selectedID,
            targetSpaceSlug: matched?.slug,
            stripRawAudio: draft.stripRawAudio,
            redactSpeakers: draft.redactSpeakers,
            includeVoiceprintMatches: draft.includeVoiceprintMatches,
            note: trimmedNote.isEmpty ? nil : trimmedNote
        )
    }
}
