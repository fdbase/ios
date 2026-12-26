import FDBCore
import Foundation
import ToneIR
import ToneUI

/// Isolated `@Observable` state container for a single active assistant streaming turn.
///
/// Decouples 120Hz (`8.33ms`) token delta ingestion from `ChatViewModel.messages` so historical
/// chat bubbles experience zero array copies or SwiftUI diff passes while tokens stream in, and
/// closed upstream Markdown blocks freeze permanently in `O(1)/token` via `StreamingMarkdownAccumulator`.
@Observable
@MainActor
public final class StreamingTurnBuffer {
    public static let defaultCoalesceNanoseconds: UInt64 = 8_333_333 // 120Hz ProMotion frame budget (8.33ms)

    /// Client-stable bubble identifier preserved across `text_delta` -> `message.created` -> `run.completed`
    /// so SwiftUI never destroys and recreates the bubble view when the server assigns an integer/UUID message ID.
    public let turnUUID: String
    public let conversationID: String
    public let createdAt: String?

    public var serverMessageID: String?
    public var runID: String?
    public var seq: Int64?

    public private(set) var content: String = ""
    public private(set) var thinking: String = ""
    public var toolCalls: [ChatToolCall] = []
    public private(set) var inlineToneIR: ToneIRDocument?
    public private(set) var validatedToneIR: ToneIRValidatedDocument?
    public private(set) var markdownAccumulator = StreamingMarkdownAccumulator()
    public private(set) var coalescedFlushCount: Int = 0

    @ObservationIgnored
    public let coalesceIntervalNanoseconds: UInt64

    @ObservationIgnored
    private var pendingTextDelta: String = ""

    @ObservationIgnored
    private var pendingThinkingDelta: String = ""

    @ObservationIgnored
    private var flushTask: Task<Void, Never>?

    @ObservationIgnored
    private var _rawDeltaIngressCount: Int = 0

    /// Total raw delta frames received prior to 120Hz coalescing (non-observed for zero ingress overhead).
    public var rawDeltaIngressCount: Int {
        _rawDeltaIngressCount
    }

    public var hasPendingDeltas: Bool {
        !pendingTextDelta.isEmpty || !pendingThinkingDelta.isEmpty
    }

    public init(
        turnUUID: String = "turn_\(UUID().uuidString)",
        conversationID: String,
        serverMessageID: String? = nil,
        runID: String? = nil,
        seq: Int64? = nil,
        createdAt: String? = nil,
        coalesceIntervalNanoseconds: UInt64 = StreamingTurnBuffer.defaultCoalesceNanoseconds
    ) {
        self.turnUUID = turnUUID
        self.conversationID = conversationID
        self.serverMessageID = serverMessageID
        self.runID = runID
        self.seq = seq
        self.createdAt = createdAt
        self.coalesceIntervalNanoseconds = coalesceIntervalNanoseconds
    }

    /// Stages a text token delta without mutating `@Observable` properties until the next 120Hz frame boundary.
    public func enqueueTextDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        _rawDeltaIngressCount += 1
        pendingTextDelta.append(delta)
        scheduleCoalescedFlushIfNeeded()
    }

    /// Stages a reasoning/thinking delta without mutating `@Observable` properties until the next 120Hz frame boundary.
    public func enqueueThinkingDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        _rawDeltaIngressCount += 1
        pendingThinkingDelta.append(delta)
        scheduleCoalescedFlushIfNeeded()
    }

    /// Immediately commits all staged text and thinking deltas into observable state and `StreamingMarkdownAccumulator`.
    public func flushPendingDeltas() {
        flushTask?.cancel()
        flushTask = nil
        guard !pendingTextDelta.isEmpty || !pendingThinkingDelta.isEmpty else { return }

        if !pendingTextDelta.isEmpty {
            let chunk = pendingTextDelta
            pendingTextDelta.removeAll(keepingCapacity: true)
            content.append(chunk)
            markdownAccumulator.append(chunk)
        }

        if !pendingThinkingDelta.isEmpty {
            let thoughtChunk = pendingThinkingDelta
            pendingThinkingDelta.removeAll(keepingCapacity: true)
            thinking.append(thoughtChunk)
        }

        coalescedFlushCount += 1
    }

    /// Fills content from an authoritative `message.created` or `run.completed` frame when no token deltas arrived.
    public func applyAuthoritativeContentIfEmpty(_ authoritative: String) {
        flushPendingDeltas()
        let trimmedExisting = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedExisting.isEmpty, !authoritative.isEmpty else { return }
        content = authoritative
        markdownAccumulator.reset(to: authoritative)
        coalescedFlushCount += 1
    }

    public func setInlineToneIR(_ document: ToneIRDocument) {
        inlineToneIR = document
        if case let .success(validated) = ToneIRValidatedDocument.validate(document) {
            validatedToneIR = validated
        } else {
            validatedToneIR = nil
        }
    }

    public func upsertToolCall(_ step: ChatToolCall) {
        if let idx = toolCalls.firstIndex(where: { $0.id == step.id }) {
            toolCalls[idx] = step
        } else {
            toolCalls.append(step)
        }
    }

    public func completeToolCall(
        stepID: String?,
        toolName: String,
        status: ChatToolCallStatus,
        durationMs: Int64?,
        outputPreview: String?,
        humanSummary: String?,
        fallbackSummary: String
    ) {
        let targetIdx = toolCalls.lastIndex { step in
            if let stepID {
                return step.id == stepID
            }
            return step.toolName == toolName && step.status == .running
        }
        if let targetIdx {
            let existing = toolCalls[targetIdx]
            toolCalls[targetIdx] = ChatToolCall(
                id: existing.id,
                toolName: existing.toolName,
                humanSummary: humanSummary ?? existing.humanSummary,
                status: status,
                durationMs: durationMs ?? existing.durationMs,
                inputPreview: existing.inputPreview,
                outputPreview: outputPreview ?? existing.outputPreview
            )
        } else {
            toolCalls.append(
                ChatToolCall(
                    id: stepID ?? "tool_\(UUID().uuidString)",
                    toolName: toolName,
                    humanSummary: humanSummary ?? fallbackSummary,
                    status: status,
                    durationMs: durationMs,
                    outputPreview: outputPreview
                )
            )
        }
    }

    public func cancelPendingFlush() {
        flushTask?.cancel()
        flushTask = nil
    }

    public func buildChatMessage(isStreaming: Bool) -> ChatMessage {
        let resolvedID = serverMessageID ?? "stream_\(runID ?? turnUUID)"
        return ChatMessage(
            id: resolvedID,
            conversationID: conversationID,
            role: .assistant,
            content: content,
            thinking: thinking.isEmpty ? nil : thinking,
            toolCalls: toolCalls,
            createdAt: createdAt,
            runID: runID,
            isStreaming: isStreaming,
            seq: seq
        )
    }

    private func scheduleCoalescedFlushIfNeeded() {
        if coalesceIntervalNanoseconds == 0 {
            flushPendingDeltas()
            return
        }
        guard flushTask == nil else { return }
        let delay = coalesceIntervalNanoseconds
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            self.flushPendingDeltas()
        }
    }
}
