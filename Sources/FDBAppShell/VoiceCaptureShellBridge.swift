import FDBCore
import FDBVoiceCapture
import Foundation
import Observation
import ToneUI

/// Pending explicit personal-to-team meeting promotion context surfaced after capture finalization.
public struct PendingMeetingPromotionContext: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { meetingID }
    public let meetingID: String
    public let meetingTitle: String
    public let targetSpaces: [TonePromotionSpaceOption]

    public init(
        meetingID: String,
        meetingTitle: String,
        targetSpaces: [TonePromotionSpaceOption]
    ) {
        self.meetingID = meetingID
        self.meetingTitle = meetingTitle
        self.targetSpaces = targetSpaces
    }
}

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

        let resolvedDetail = snapshot.lastError?.message ?? snapshot.liveTranscriptPreview

        return ToneVoiceCaptureStatusBarModel(
            phase: phase,
            elapsedSeconds: Int(max(0, snapshot.elapsedMs / 1000)),
            routeLabel: snapshot.currentRoute.kind.humanLabel,
            pendingUploadCount: snapshot.pendingUploadCount,
            isVoiceDetected: snapshot.isVoiceDetected,
            statusDetail: resolvedDetail,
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

    public static func promotionSpaceOptions(from spaces: [SpaceSummary]) -> [TonePromotionSpaceOption] {
        spaces
            .filter { !$0.slug.lowercased().hasPrefix("personal") }
            .map { TonePromotionSpaceOption(id: $0.id, slug: $0.slug, name: $0.name) }
    }
}

/// `@MainActor` UI controller coordinating live ``VoiceCaptureEngine`` state, 1Hz active timer
/// refreshes, offline segment sync, and the explicit personal-to-team promotion confirmation sheet.
@Observable
@MainActor
public final class VoiceCaptureShellController {
    public var snapshot: VoiceCaptureSnapshot = VoiceCaptureSnapshot()
    public var isPanelExpanded: Bool = false
    public var pendingPromotion: PendingMeetingPromotionContext?
    public var promotionDraft: ToneMeetingPromotionDraft = ToneMeetingPromotionDraft()
    public var isPromoting: Bool = false
    public var promotionError: HumanError?
    public var statusFeedbackMessage: String?

    private var pollTask: Task<Void, Never>?

    public init() {}

    public var isActiveOrHasPendingWork: Bool {
        snapshot.state != .idle || snapshot.pendingUploadCount > 0 || snapshot.lastError != nil
    }

    public func refresh(for serverID: String, using container: AppContainer) async {
        let engine = container.voiceCaptureEngine(for: serverID)
        snapshot = await engine.snapshot()
        updatePollingLoop(for: serverID, using: container)
    }

    public func startRecording(
        server: ServerProfile,
        preferredSpaceSlug: String?,
        using container: AppContainer
    ) async {
        statusFeedbackMessage = nil
        let engine = container.voiceCaptureEngine(for: server.id)
        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)
        do {
            snapshot = try await engine.startSession(
                endpoint: endpoint,
                spaceSlug: preferredSpaceSlug,
                deviceID: container.deviceName,
                title: nil
            )
            isPanelExpanded = true
            updatePollingLoop(for: server.id, using: container)
        } catch {
            snapshot = await engine.snapshot()
            isPanelExpanded = true
        }
    }

    public func resumeRecording(server: ServerProfile, using container: AppContainer) async {
        let engine = container.voiceCaptureEngine(for: server.id)
        try? await engine.resumeAfterInterruption()
        snapshot = await engine.snapshot()
        updatePollingLoop(for: server.id, using: container)
    }

    public func retryPendingUploads(server: ServerProfile, using container: AppContainer) async {
        let engine = container.voiceCaptureEngine(for: server.id)
        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)
        if let summary = try? await engine.flushPendingUploads(endpoint: endpoint) {
            if summary.remainingCount == 0 {
                statusFeedbackMessage = "待传录音分片已全部同步"
            }
        }
        snapshot = await engine.snapshot()
    }

    public func stopAndFinalize(
        server: ServerProfile,
        availableSpaces: [SpaceSummary],
        using container: AppContainer
    ) async {
        let engine = container.voiceCaptureEngine(for: server.id)
        do {
            let result = try await engine.finalizeSession(autoTranscribe: true)
            snapshot = await engine.snapshot()
            updatePollingLoop(for: server.id, using: container)

            let teamOptions = VoiceCaptureToneBridge.promotionSpaceOptions(from: availableSpaces)
            if let remoteMeetingID = result.remoteSession?.meetingID,
               !remoteMeetingID.isEmpty,
               !teamOptions.isEmpty {
                promotionDraft = ToneMeetingPromotionDraft(selectedSpaceID: teamOptions.first?.id)
                promotionError = nil
                pendingPromotion = PendingMeetingPromotionContext(
                    meetingID: remoteMeetingID,
                    meetingTitle: "个人录音纪要",
                    targetSpaces: teamOptions
                )
            } else if result.remainingPendingUploads > 0 {
                statusFeedbackMessage = "录音已安全保存在本地，联网后将自动同步"
            } else {
                statusFeedbackMessage = "录音已保存并提交整理"
            }
        } catch {
            snapshot = await engine.snapshot()
            updatePollingLoop(for: server.id, using: container)
        }
    }

    public func confirmPromotion(server: ServerProfile, using container: AppContainer) async {
        guard let context = pendingPromotion, !isPromoting else { return }
        guard let request = VoiceCaptureToneBridge.promotionRequest(
            from: promotionDraft,
            spaces: context.targetSpaces
        ) else {
            return
        }

        isPromoting = true
        promotionError = nil
        let engine = container.voiceCaptureEngine(for: server.id)
        let endpoint = ServerEndpoint(serverID: server.id, baseURL: server.baseURL)

        do {
            _ = try await engine.promoteMeeting(
                endpoint: endpoint,
                meetingID: context.meetingID,
                request: request
            )
            isPromoting = false
            pendingPromotion = nil
            statusFeedbackMessage = "已生成副本并分享到所选团队空间"
        } catch {
            isPromoting = false
            promotionError = HumanError.present(anyError: error)
        }
    }

    public func dismissPromotion() {
        guard !isPromoting else { return }
        pendingPromotion = nil
        promotionError = nil
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func updatePollingLoop(for serverID: String, using container: AppContainer) {
        let shouldPoll = snapshot.state == .recording
            || snapshot.state == .reconnecting
            || snapshot.state == .finalizing
        if !shouldPoll {
            stopPolling()
            return
        }
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { break }
                let engine = container.voiceCaptureEngine(for: serverID)
                let latest = await engine.snapshot()
                self.snapshot = latest
                if latest.state != .recording && latest.state != .reconnecting && latest.state != .finalizing {
                    self.stopPolling()
                    break
                }
            }
        }
    }
}
