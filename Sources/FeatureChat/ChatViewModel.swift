import FDBCore
import Foundation
import ToneIR
import ToneUI

public struct ChatMessageUIItem: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { uiID }
    public let uiID: String
    public let message: ChatMessage
    public let inlineToneIR: ToneIRDocument?
    public let validatedToneIR: ToneIRValidatedDocument?
    public let markdownBlocks: [ToneIdentifiedMarkdownBlock]
    public let isPendingOfflineOutbox: Bool
    public let outboxIdempotencyKey: String?

    public init(
        message: ChatMessage,
        inlineToneIR: ToneIRDocument? = nil,
        uiID: String? = nil,
        markdownBlocks: [ToneIdentifiedMarkdownBlock]? = nil,
        validatedToneIR: ToneIRValidatedDocument? = nil,
        isPendingOfflineOutbox: Bool = false,
        outboxIdempotencyKey: String? = nil
    ) {
        self.uiID = uiID ?? message.id
        self.message = message
        self.inlineToneIR = inlineToneIR
        if let validatedToneIR {
            self.validatedToneIR = validatedToneIR
        } else if let inlineToneIR,
                  case let .success(validated) = ToneIRValidatedDocument.validate(inlineToneIR) {
            self.validatedToneIR = validated
        } else {
            self.validatedToneIR = nil
        }
        if let markdownBlocks {
            self.markdownBlocks = markdownBlocks
        } else if message.role != .user && !message.content.isEmpty {
            self.markdownBlocks = ToneMarkdownParser.parseIdentified(message.content)
        } else {
            self.markdownBlocks = []
        }
        self.isPendingOfflineOutbox = isPendingOfflineOutbox
        self.outboxIdempotencyKey = outboxIdempotencyKey
    }
}

private struct OfflineChatDraftPayload: Codable, Sendable, Equatable {
    let conversationID: String
    let content: String
    let optimisticMessageID: String?

    init(conversationID: String, content: String, optimisticMessageID: String? = nil) {
        self.conversationID = conversationID
        self.content = content
        self.optimisticMessageID = optimisticMessageID
    }

    func resolvedOptimisticID(for idempotencyKey: String) -> String {
        if let optimisticMessageID,
           !optimisticMessageID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return optimisticMessageID
        }
        return "local_\(idempotencyKey)"
    }

    enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case legacyConversationID = "conversationID"
        case content
        case optimisticMessageID = "optimistic_message_id"
        case legacyOptimisticMessageID = "optimisticMessageID"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let resolvedConversationID = try container.decodeIfPresent(String.self, forKey: .conversationID)
            ?? container.decodeIfPresent(String.self, forKey: .legacyConversationID)
            ?? ""
        guard !resolvedConversationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .conversationID,
                in: container,
                debugDescription: "Missing conversation_id in OfflineChatDraftPayload"
            )
        }
        conversationID = resolvedConversationID
        content = try container.decode(String.self, forKey: .content)
        let decodedOptimistic = try container.decodeIfPresent(String.self, forKey: .optimisticMessageID)
            ?? container.decodeIfPresent(String.self, forKey: .legacyOptimisticMessageID)
        if let decodedOptimistic, !decodedOptimistic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            optimisticMessageID = decodedOptimistic
        } else {
            optimisticMessageID = nil
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(conversationID, forKey: .conversationID)
        try container.encode(content, forKey: .content)
        try container.encodeIfPresent(optimisticMessageID, forKey: .optimisticMessageID)
    }
}

@Observable
@MainActor
public final class ChatViewModel {
    private static let terminalRevocationEvents: Set<String> = [
        "auth_revoked",
        "session_revoked",
        "kill_switch",
    ]
    private static let terminalEvents: Set<String> = [
        "auth_revoked",
        "session_revoked",
        "kill_switch",
        "shutdown",
    ]

    public let conversationID: String
    public var title: String
    public var messages: [ChatMessageUIItem] = []
    public private(set) var streamingTurn: StreamingTurnBuffer?
    public var composerInput: String = ""
    public var isLoading: Bool = false
    public var isSending: Bool = false
    public var isStreaming: Bool = false
    public var isOffline: Bool = false
    public var isChatPluginUnavailable: Bool = false
    public var sessionRevoked: Bool = false
    public var activeRunID: String?
    public var error: HumanError?

    public private(set) var lastSeq: Int64?
    public private(set) var lastMessageSeq: Int64?
    public private(set) var lastMarkedReadSeq: Int64?
    public let ontologyRuntime: ToneIROntologyRuntime
    public let toneIRActionSession: ToneIRActionSession

    public var pendingOfflineDraftCount: Int {
        messages.filter(\.isPendingOfflineOutbox).count
    }

    private let endpoint: ServerEndpoint
    private let apiClient: any FDBAPIClientProtocol
    private let sseClient: any FDBSSEClientProtocol
    private let offlineCacheStore: any OfflineCacheStoreProtocol
    private let readReceiptDebounceNanoseconds: UInt64
    private let streamCoalesceNanoseconds: UInt64
    private let onSessionRevoked: (@MainActor () -> Void)?
    private let onOpenDeepLink: (@MainActor (String) -> Void)?
    private let onOpenExternalURL: (@MainActor (String) -> Void)?

    private var sseTask: Task<Void, Never>?
    private var readReceiptTask: Task<Void, Never>?
    private var inlineToneIRByMessageKey: [String: ToneIRDocument] = [:]
    private var inlineMediaCache: [String: ToneLoadedMedia] = [:]

    public init(
        endpoint: ServerEndpoint,
        conversationID: String,
        apiClient: any FDBAPIClientProtocol,
        sseClient: any FDBSSEClientProtocol,
        offlineCacheStore: any OfflineCacheStoreProtocol,
        initialTitle: String = "对话",
        readReceiptDebounceNanoseconds: UInt64 = 350_000_000,
        streamCoalesceNanoseconds: UInt64 = StreamingTurnBuffer.defaultCoalesceNanoseconds,
        onSessionRevoked: (@MainActor () -> Void)? = nil,
        onOpenDeepLink: (@MainActor (String) -> Void)? = nil,
        onOpenExternalURL: (@MainActor (String) -> Void)? = nil,
        ontologyRuntime: ToneIROntologyRuntime? = nil
    ) {
        self.endpoint = endpoint
        self.conversationID = conversationID
        self.apiClient = apiClient
        self.sseClient = sseClient
        self.offlineCacheStore = offlineCacheStore
        self.title = initialTitle
        self.readReceiptDebounceNanoseconds = readReceiptDebounceNanoseconds
        self.streamCoalesceNanoseconds = streamCoalesceNanoseconds
        self.onSessionRevoked = onSessionRevoked
        self.onOpenDeepLink = onOpenDeepLink
        self.onOpenExternalURL = onOpenExternalURL
        let resolvedRuntime = ontologyRuntime ?? ToneIROntologyRuntime(
            endpoint: endpoint,
            apiClient: apiClient
        )
        self.ontologyRuntime = resolvedRuntime
        self.toneIRActionSession = ToneIRActionSession(
            endpoint: endpoint,
            apiClient: apiClient,
            ontologyRuntime: resolvedRuntime
        )
    }

    public func loadMessages() async {
        if title == "对话",
           let cachedConv = (try? await offlineCacheStore.readConversations(for: endpoint.serverID))?.first(where: { $0.id == conversationID }),
           !cachedConv.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            title = cachedConv.title
        }

        isLoading = true
        isChatPluginUnavailable = false
        error = nil

        do {
            let fetched = try await apiClient.listMessages(
                endpoint: endpoint,
                conversationID: conversationID,
                afterSeq: nil,
                limit: nil
            )
            try? await offlineCacheStore.cacheMessages(fetched, conversationID: conversationID, for: endpoint.serverID)
            let pendingDraftItems = await readPendingOfflineDraftUIItems()
            messages = fetched.map { makeRestoredUIItem(from: $0) } + pendingDraftItems
            if let maxSeq = fetched.compactMap(\.seq).max() {
                updateLastSeq(maxSeq)
                updateLastMessageSeq(maxSeq)
                scheduleMarkConversationRead(lastReadSeq: maxSeq)
            }
            isLoading = false
            isOffline = false
            isChatPluginUnavailable = false
            error = nil

            if !pendingDraftItems.isEmpty {
                await flushPendingOutboxDrafts()
            }
        } catch {
            if await isHubChatPluginAbsent(for: error) {
                isLoading = false
                isOffline = false
                isChatPluginUnavailable = true
                self.error = nil
                return
            }
            let presented = HumanError.present(anyError: error)
            if presented.recoveryAction == .signInAgain {
                isLoading = false
                handleRevokedSession(presented: presented)
                return
            }
            let cached = (try? await offlineCacheStore.readMessages(conversationID: conversationID, for: endpoint.serverID)) ?? []
            let pendingDraftItems = await readPendingOfflineDraftUIItems()
            messages = cached.map { makeRestoredUIItem(from: $0) } + pendingDraftItems
            isLoading = false
            isOffline = true
            self.error = (cached.isEmpty && pendingDraftItems.isEmpty) ? presented : nil
        }
    }

    public func sendMessage() async {
        let trimmed = composerInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSending, !sessionRevoked, !isChatPluginUnavailable else { return }

        let optimisticID = "local_user_\(UUID().uuidString)"
        let optimistic = ChatMessage(
            id: optimisticID,
            conversationID: conversationID,
            role: .user,
            content: trimmed
        )

        if isOffline {
            composerInput = ""
            error = nil
            await enqueueOfflineDraft(message: optimistic, uiID: optimisticID)
            return
        }

        composerInput = ""
        isSending = true
        error = nil
        messages.append(ChatMessageUIItem(message: optimistic, uiID: optimisticID))

        await performOnlineSend(content: trimmed, optimisticMessage: optimistic, uiID: optimisticID)
    }

    /// Replays queued offline `.chatMessageDraft` items for this conversation in FIFO order.
    public func flushPendingOutboxDrafts() async {
        guard !isSending, !sessionRevoked, !isChatPluginUnavailable else { return }
        let allPending = (try? await offlineCacheStore.listPendingOutboxMutations(for: endpoint.serverID)) ?? []
        let matching = allPending
            .filter { $0.mutationType == .chatMessageDraft }
            .sorted { $0.createdAtEpochMs < $1.createdAtEpochMs }
            .compactMap { mutation -> (OutboxMutation, OfflineChatDraftPayload)? in
                guard let data = mutation.payloadJSON.data(using: .utf8),
                      let payload = try? JSONDecoder().decode(OfflineChatDraftPayload.self, from: data),
                      payload.conversationID == conversationID else {
                    return nil
                }
                return (mutation, payload)
            }

        guard !matching.isEmpty else { return }

        for (index, pair) in matching.enumerated() {
            let (mutation, payload) = pair
            let isLastDraft = index == matching.count - 1
            isSending = true
            do {
                let result = try await apiClient.sendMessage(
                    endpoint: endpoint,
                    conversationID: conversationID,
                    request: SendMessageRequest(content: payload.content, message: payload.content)
                )
                try? await offlineCacheStore.removeOutboxMutation(idempotencyKey: mutation.idempotencyKey)
                isOffline = false
                error = nil

                let resolvedUIID = payload.resolvedOptimisticID(for: mutation.idempotencyKey)
                let resolvedMsg = result.userMessage ?? ChatMessage(
                    id: resolvedUIID,
                    conversationID: conversationID,
                    role: .user,
                    content: payload.content
                )
                if messages.contains(where: { $0.outboxIdempotencyKey == mutation.idempotencyKey || $0.uiID == resolvedUIID }) {
                    messages = messages.map { item in
                        if item.outboxIdempotencyKey == mutation.idempotencyKey || item.uiID == resolvedUIID {
                            return ChatMessageUIItem(
                                message: resolvedMsg,
                                uiID: item.uiID,
                                isPendingOfflineOutbox: false,
                                outboxIdempotencyKey: nil
                            )
                        }
                        return item
                    }
                } else {
                    messages.append(ChatMessageUIItem(message: resolvedMsg, uiID: resolvedUIID))
                }

                if let updatedTitle = result.conversation?.title.trimmingCharacters(in: .whitespacesAndNewlines),
                   !updatedTitle.isEmpty {
                    title = updatedTitle
                }
                if let responseSeq = result.lastSeq ?? result.userMessage?.seq {
                    updateLastSeq(responseSeq)
                }

                if isLastDraft {
                    await triggerOrFollowRunAfterSend(result: result, prompt: payload.content)
                } else {
                    isSending = false
                }
            } catch {
                isSending = false
                try? await offlineCacheStore.recordOutboxFailure(
                    idempotencyKey: mutation.idempotencyKey,
                    lastError: "draft_replay_failed"
                )
                let presented = HumanError.present(anyError: error)
                if presented.recoveryAction == .signInAgain {
                    handleRevokedSession(presented: presented)
                } else if presented.recoveryAction == .checkNetwork {
                    isOffline = true
                } else {
                    self.error = presented
                }
                break
            }
        }
    }

    /// Withdraws a queued offline draft from the local outbox and restores it into `composerInput` if empty.
    public func cancelOfflineDraft(idempotencyKey: String) async {
        let existingText = messages.first(where: { $0.outboxIdempotencyKey == idempotencyKey })?.message.content
        try? await offlineCacheStore.removeOutboxMutation(idempotencyKey: idempotencyKey)
        messages.removeAll { $0.outboxIdempotencyKey == idempotencyKey }
        if composerInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let existingText,
           !existingText.isEmpty {
            composerInput = existingText
        }
    }

    public func startSSEStream(runID: String? = nil) {
        sseTask?.cancel()
        let effectiveRunID = runID ?? activeRunID
        isStreaming = true
        activeRunID = effectiveRunID

        let stream = sseClient.streamConversationEvents(
            endpoint: endpoint,
            conversationID: conversationID,
            afterSeq: lastSeq,
            runID: effectiveRunID
        )

        sseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for try await frame in stream {
                    if Task.isCancelled { break }
                    await self.handleSSEFrame(frame)
                }
                if !Task.isCancelled && self.isStreaming {
                    self.finalizeStreamingAssistantMessage()
                }
            } catch is CancellationError {
                // Normal cancellation on stop or navigation away
            } catch {
                self.finalizeStreamingAssistantMessage()
                if case .pluginUnavailable = error as? FDBAppError {
                    self.isChatPluginUnavailable = true
                    self.error = nil
                    return
                }
                let presented = HumanError.present(anyError: error)
                if presented.recoveryAction == .signInAgain {
                    self.handleRevokedSession(presented: presented)
                } else {
                    self.error = presented
                }
            }
        }
    }

    public func waitForStreamCompletion() async {
        await sseTask?.value
    }

    public func flushPendingReadReceipt() async {
        await readReceiptTask?.value
    }

    public func stopRun() async {
        let wasStreaming = isStreaming
        let runToCancel = activeRunID
        sseTask?.cancel()
        sseTask = nil
        if wasStreaming {
            if let runToCancel, !runToCancel.isEmpty {
                _ = try? await apiClient.cancelAgentRun(
                    endpoint: endpoint,
                    runID: runToCancel,
                    reason: "user_canceled"
                )
            }
            _ = try? await apiClient.stopConversation(endpoint: endpoint, conversationID: conversationID)
        }
        finalizeStreamingAssistantMessage()
    }

    public func disconnectStream() {
        sseTask?.cancel()
        sseTask = nil
        streamingTurn?.cancelPendingFlush()
        readReceiptTask?.cancel()
        readReceiptTask = nil
    }

    public func clearError() {
        error = nil
    }

    public func openDeepLink(_ uri: String) {
        onOpenDeepLink?(uri)
    }

    public func openExternalURL(_ url: String) {
        onOpenExternalURL?(url)
    }

    public func openApprovalDetail(_ approvalID: String?) {
        if let approvalID, !approvalID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onOpenDeepLink?("fdb://approvals/\(approvalID)")
        } else {
            onOpenDeepLink?("fdb://approvals")
        }
    }

    public func makeToneIRCallbacks() -> ToneIRCallbacks {
        toneIRActionSession.makeCallbacks(
            onOpenDeepLink: { [weak self] uri in
                self?.openDeepLink(uri)
            },
            onOpenExternalURL: { [weak self] url in
                self?.openExternalURL(url)
            },
            onSessionExpired: { [weak self] in
                self?.onSessionRevoked?()
            }
        )
    }

    /// Processes a single SSE frame with full `fdbased` wire parity (`data` / `data.payload`
    /// unwrapping, `activeRunID` filtering, dotted events, 120Hz delta coalescing, and `auth_revoked`).
    public func handleSSEFrame(_ frame: SSEFrame) async {
        if let seq = frame.seq ?? frame.id.flatMap(Int64.init) {
            updateLastSeq(seq)
        }

        let event = frame.event.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let payloadObj = Self.parseJSONObject(frame.data)
        let dataObj = payloadObj?["data"]?.objectValue ?? payloadObj
        let nestedPayload = dataObj?["payload"]?.objectValue

        // Ignore replayed frames from older runs when tracking a specific active run.
        let frameRunID = Self.extractString(dataObj, keys: ["run_id"])
            ?? Self.extractString(payloadObj, keys: ["run_id"])
        if let currentRun = activeRunID,
           let frameRunID,
           frameRunID != currentRun,
           !Self.terminalEvents.contains(event) {
            return
        }

        switch event {
        case let ev where Self.terminalRevocationEvents.contains(ev):
            sseTask?.cancel()
            sseTask = nil
            finalizeStreamingAssistantMessage()
            handleRevokedSession(
                presented: HumanError(
                    title: "登录状态已失效",
                    message: "为保障数据安全，实时连接已停止，请重新登录。",
                    recoveryAction: .signInAgain,
                    diagnostic: ev
                )
            )

        case "text_delta", "content_delta", "delta", "message_delta", "message":
            let delta = Self.extractString(nestedPayload, keys: ["delta", "text", "content"])
                ?? Self.extractString(dataObj, keys: ["delta", "text", "content"])
                ?? Self.extractString(payloadObj, keys: ["delta", "text", "content"])
                ?? (!frame.data.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") && !frame.data.isEmpty ? frame.data : nil)
            guard let delta else { return }
            let turn = ensureStreamingTurn(runID: frameRunID)
            turn.enqueueTextDelta(delta)

        case "message.created":
            guard let msgObj = dataObj else { return }
            let senderType = (Self.extractString(msgObj, keys: ["role", "sender_type"]) ?? "").lowercased()
            guard senderType == "assistant" || senderType == "agent" else { return }
            guard let content = Self.extractString(msgObj, keys: ["content", "content_md"]) else { return }
            let serverMsgID = Self.extractIdentifier(msgObj, keys: ["id", "message_id"])
            let msgSeq = Self.extractInt64(msgObj, keys: ["seq"])
            if let msgSeq {
                updateLastMessageSeq(msgSeq)
            }
            let turn = ensureStreamingTurn(runID: frameRunID)
            if let serverMsgID {
                turn.serverMessageID = serverMsgID
            }
            if let msgSeq {
                turn.seq = msgSeq
            }
            turn.applyAuthoritativeContentIfEmpty(content)

        case "thinking_delta", "reasoning_delta":
            guard let delta = Self.extractString(nestedPayload, keys: ["delta", "thinking", "text"])
                ?? Self.extractString(dataObj, keys: ["delta", "thinking", "text"])
                ?? Self.extractString(payloadObj, keys: ["delta", "thinking", "text"]) else {
                return
            }
            let turn = ensureStreamingTurn(runID: frameRunID)
            turn.enqueueThinkingDelta(delta)

        case "tool_start", "tool_call":
            let stepID = Self.extractString(nestedPayload, keys: ["step_id", "tool_call_id", "id"])
                ?? Self.extractString(dataObj, keys: ["step_id", "tool_call_id", "id"])
                ?? Self.extractString(payloadObj, keys: ["step_id", "tool_call_id", "id"])
                ?? "tool_\(UUID().uuidString)"
            let toolName = Self.extractString(nestedPayload, keys: ["tool_name", "name"])
                ?? Self.extractString(dataObj, keys: ["tool_name", "name"])
                ?? Self.extractString(payloadObj, keys: ["tool_name", "name"])
                ?? "tool"
            let humanSummary = Self.extractString(nestedPayload, keys: ["human_summary", "summary"])
                ?? Self.extractString(dataObj, keys: ["human_summary", "summary"])
                ?? Self.humanizeToolName(toolName)
            let inputPreview = Self.extractString(nestedPayload, keys: ["input_preview", "arguments"])
                ?? Self.extractString(dataObj, keys: ["input_preview", "arguments"])

            let newStep = ChatToolCall(
                id: stepID,
                toolName: toolName,
                humanSummary: humanSummary,
                status: .running,
                inputPreview: inputPreview
            )
            let turn = ensureStreamingTurn(runID: frameRunID)
            turn.flushPendingDeltas()
            turn.upsertToolCall(newStep)

        case "tool_end", "tool_result":
            let stepID = Self.extractString(nestedPayload, keys: ["step_id", "tool_call_id", "id"])
                ?? Self.extractString(dataObj, keys: ["step_id", "tool_call_id", "id"])
                ?? Self.extractString(payloadObj, keys: ["step_id", "tool_call_id", "id"])
            let toolName = Self.extractString(nestedPayload, keys: ["tool_name", "name"])
                ?? Self.extractString(dataObj, keys: ["tool_name", "name"])
                ?? Self.extractString(payloadObj, keys: ["tool_name", "name"])
                ?? "tool"
            let isError = nestedPayload?["is_error"]?.boolValue == true
                || dataObj?["is_error"]?.boolValue == true
            let rawStatus = (Self.extractString(nestedPayload, keys: ["status"])
                ?? Self.extractString(dataObj, keys: ["status"]))?.lowercased()
            let status: ChatToolCallStatus = (isError || rawStatus == "failed" || rawStatus == "error")
                ? .failed
                : .completed
            let durationMs = Self.extractInt64(nestedPayload, keys: ["duration_ms"])
                ?? Self.extractInt64(dataObj, keys: ["duration_ms"])
            let outputPreview = Self.extractString(nestedPayload, keys: ["output_preview", "result"])
                ?? Self.extractString(dataObj, keys: ["output_preview", "result"])
            let humanSummary = Self.extractString(nestedPayload, keys: ["human_summary", "summary"])
                ?? Self.extractString(dataObj, keys: ["human_summary", "summary"])

            let turn = ensureStreamingTurn(runID: frameRunID)
            turn.flushPendingDeltas()
            turn.completeToolCall(
                stepID: stepID,
                toolName: toolName,
                status: status,
                durationMs: durationMs,
                outputPreview: outputPreview,
                humanSummary: humanSummary,
                fallbackSummary: Self.humanizeToolName(toolName)
            )

        case "tone_ir", "ui_block":
            let docValue = nestedPayload?["document"]
                ?? nestedPayload?["tone_ir"]
                ?? dataObj?["document"]
                ?? dataObj?["tone_ir"]
                ?? payloadObj?["document"]
                ?? payloadObj?["tone_ir"]
                ?? dataObj.map(AnyJSONValue.object)
            guard let docValue, let doc = Self.decodeToneIRDocument(from: docValue) else { return }
            let turn = ensureStreamingTurn(runID: frameRunID)
            turn.flushPendingDeltas()
            turn.setInlineToneIR(doc)

        case "agent.run.started", "run.started":
            let startedRunID = frameRunID ?? activeRunID
            if let startedRunID {
                activeRunID = startedRunID
            }
            _ = ensureStreamingTurn(runID: startedRunID)

        case "done", "run_completed", "run.completed", "agent.run.completed", "room.turn.completed", "message_end", "completed":
            let completedMsgSeq = Self.extractInt64(dataObj, keys: ["seq"])
                ?? Self.extractInt64(nestedPayload, keys: ["seq"])
            let completedMsgID = Self.extractIdentifier(dataObj, keys: ["id", "message_id"])
            let completedContent = Self.extractString(dataObj, keys: ["content_md", "content", "output"])
                ?? Self.extractString(nestedPayload, keys: ["content_md", "content", "output"])
            if completedContent != nil || streamingTurn != nil {
                let turn = ensureStreamingTurn(runID: frameRunID)
                if let completedMsgID {
                    turn.serverMessageID = completedMsgID
                }
                if let completedMsgSeq {
                    turn.seq = completedMsgSeq
                }
                if let completedContent {
                    turn.applyAuthoritativeContentIfEmpty(completedContent)
                }
            }
            if let completedMsgSeq {
                updateLastMessageSeq(completedMsgSeq)
            }
            finalizeStreamingAssistantMessage()
            sseTask?.cancel()
            sseTask = nil
            try? await offlineCacheStore.cacheMessages(
                messages.filter { !$0.isPendingOfflineOutbox }.map(\.message),
                conversationID: conversationID,
                for: endpoint.serverID
            )
            // Prefer authoritative message seq over SSE event cursor so high SSE event
            // sequence numbers never mask unread messages on live `fdbased`.
            let readSeq = completedMsgSeq ?? lastMessageSeq ?? lastSeq
            if let readSeq {
                scheduleMarkConversationRead(lastReadSeq: readSeq)
            }

        case "room.stopped":
            finalizeStreamingAssistantMessage()
            sseTask?.cancel()
            sseTask = nil

        case "error", "run_failed", "run.failed", "run.aborted", "agent.run.failed":
            finalizeStreamingAssistantMessage()
            sseTask?.cancel()
            sseTask = nil
            let code = Self.extractString(nestedPayload, keys: ["code"])
                ?? Self.extractString(dataObj, keys: ["code"])
                ?? Self.extractString(payloadObj, keys: ["code"])
            error = HumanError(
                title: "本次回复未能完成",
                message: "智能助手处理过程中遇到问题，请稍后重试。",
                recoveryAction: .retry,
                diagnostic: code ?? "sse_run_error",
                isRetryable: true
            )

        default:
            break
        }
    }

    public static func toolCallsSummaryText(for calls: [ChatToolCall]) -> String {
        guard !calls.isEmpty else { return "" }
        let runningCount = calls.filter { $0.status == .running }.count
        if runningCount > 0 {
            return "正在查阅资料（已处理 \(calls.count) 项）…"
        }
        return "已查阅 \(calls.count) 项资料"
    }

    // MARK: - Private Helpers

    private func performOnlineSend(
        content: String,
        optimisticMessage: ChatMessage,
        uiID: String
    ) async {
        do {
            let result = try await apiClient.sendMessage(
                endpoint: endpoint,
                conversationID: conversationID,
                request: SendMessageRequest(content: content, message: content)
            )
            if let serverUserMsg = result.userMessage {
                messages = messages.map { item in
                    item.uiID == uiID ? ChatMessageUIItem(message: serverUserMsg, uiID: uiID) : item
                }
            }
            if let updatedTitle = result.conversation?.title.trimmingCharacters(in: .whitespacesAndNewlines),
               !updatedTitle.isEmpty {
                title = updatedTitle
            }
            if let responseSeq = result.lastSeq ?? result.userMessage?.seq {
                updateLastSeq(responseSeq)
            }

            await triggerOrFollowRunAfterSend(result: result, prompt: content)
        } catch {
            if await isHubChatPluginAbsent(for: error) {
                isSending = false
                isStreaming = false
                composerInput = content
                messages.removeAll { $0.uiID == uiID }
                isChatPluginUnavailable = true
                self.error = nil
                return
            }
            let presented = HumanError.present(anyError: error)
            if presented.recoveryAction == .signInAgain {
                isSending = false
                messages.removeAll { $0.uiID == uiID }
                handleRevokedSession(presented: presented)
            } else if presented.recoveryAction == .checkNetwork {
                isSending = false
                isOffline = true
                self.error = nil
                messages.removeAll { $0.uiID == uiID }
                await enqueueOfflineDraft(message: optimisticMessage, uiID: uiID)
            } else {
                isSending = false
                composerInput = content
                messages.removeAll { $0.uiID == uiID }
                self.error = presented
            }
        }
    }

    private func triggerOrFollowRunAfterSend(result: SendMessageResult, prompt: String) async {
        if let existingRun = result.run {
            isSending = false
            isStreaming = true
            activeRunID = existingRun.id
            startSSEStream(runID: existingRun.id)
            return
        }

        // workspace-hub-chat POST /conversations/{id}/messages appends the user message only;
        // trigger headless AI inference via POST /conversations/{id}/trigger-run.
        do {
            let triggerResult = try await apiClient.triggerConversationAgentRun(
                endpoint: endpoint,
                conversationID: conversationID,
                request: TriggerAgentRunRequest(prompt: prompt)
            )
            let runStatus = triggerResult.run.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let triggeredRunID = triggerResult.run.id.isEmpty ? nil : triggerResult.run.id
            if let replyMsg = triggerResult.message,
               let replySeq = replyMsg.seq {
                updateLastSeq(replySeq)
                updateLastMessageSeq(replySeq)
            }

            if (runStatus == "completed" || runStatus == "complete"),
               let replyMsg = triggerResult.message,
               !replyMsg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isSending = false
                isStreaming = false
                activeRunID = nil
                messages.append(ChatMessageUIItem(message: replyMsg))
                try? await offlineCacheStore.cacheMessages(
                    messages.filter { !$0.isPendingOfflineOutbox }.map(\.message),
                    conversationID: conversationID,
                    for: endpoint.serverID
                )
                if let readSeq = replyMsg.seq ?? lastMessageSeq {
                    scheduleMarkConversationRead(lastReadSeq: readSeq)
                }
                return
            }

            if let replyMsg = triggerResult.message {
                let turn = ensureStreamingTurn(runID: triggeredRunID)
                if !replyMsg.id.isEmpty {
                    turn.serverMessageID = replyMsg.id
                }
                if let replySeq = replyMsg.seq {
                    turn.seq = replySeq
                }
            }

            isSending = false
            isStreaming = true
            activeRunID = triggeredRunID
            startSSEStream(runID: triggeredRunID)
        } catch let appError as FDBAppError {
            isSending = false
            if case .pluginUnavailable = appError {
                isStreaming = false
                activeRunID = nil
                return
            }
            let presented = HumanError.present(appError)
            if presented.recoveryAction == .signInAgain {
                handleRevokedSession(presented: presented)
            } else {
                self.error = presented
            }
        } catch {
            isSending = false
            let presented = HumanError.present(anyError: error)
            if presented.recoveryAction == .signInAgain {
                handleRevokedSession(presented: presented)
            } else {
                self.error = presented
            }
        }
    }

    private func enqueueOfflineDraft(message: ChatMessage, uiID: String) async {
        let idempotencyKey = UUID().uuidString.lowercased()
        let payload = OfflineChatDraftPayload(
            conversationID: conversationID,
            content: message.content,
            optimisticMessageID: uiID
        )
        let encodedPayload: String
        if let data = try? JSONEncoder().encode(payload),
           let json = String(data: data, encoding: .utf8) {
            encodedPayload = json
        } else {
            encodedPayload = ""
        }

        let mutation = OutboxMutation(
            idempotencyKey: idempotencyKey,
            serverID: endpoint.serverID,
            mutationType: .chatMessageDraft,
            payloadJSON: encodedPayload,
            createdAtEpochMs: Int64(Date().timeIntervalSince1970 * 1000.0)
        )
        do {
            try await offlineCacheStore.enqueueOutboxMutation(mutation)
            messages.append(
                ChatMessageUIItem(
                    message: message,
                    uiID: uiID,
                    isPendingOfflineOutbox: true,
                    outboxIdempotencyKey: idempotencyKey
                )
            )
        } catch {
            composerInput = message.content
            self.error = HumanError.present(anyError: error)
        }
    }

    private func readPendingOfflineDraftUIItems() async -> [ChatMessageUIItem] {
        let allPending = (try? await offlineCacheStore.listPendingOutboxMutations(for: endpoint.serverID)) ?? []
        return allPending
            .filter { $0.mutationType == .chatMessageDraft }
            .sorted { $0.createdAtEpochMs < $1.createdAtEpochMs }
            .compactMap { mutation in
                guard let data = mutation.payloadJSON.data(using: .utf8),
                      let payload = try? JSONDecoder().decode(OfflineChatDraftPayload.self, from: data),
                      payload.conversationID == conversationID else {
                    return nil
                }
                let resolvedUIID = payload.resolvedOptimisticID(for: mutation.idempotencyKey)
                let draftMsg = ChatMessage(
                    id: resolvedUIID,
                    conversationID: conversationID,
                    role: .user,
                    content: payload.content
                )
                return ChatMessageUIItem(
                    message: draftMsg,
                    uiID: resolvedUIID,
                    isPendingOfflineOutbox: true,
                    outboxIdempotencyKey: mutation.idempotencyKey
                )
            }
    }

    private func handleRevokedSession(presented: HumanError) {
        sessionRevoked = true
        inlineToneIRByMessageKey.removeAll()
        inlineMediaCache.removeAll()
        self.error = presented
        onSessionRevoked?()
    }

    private func rememberInlineToneIR(_ doc: ToneIRDocument, messageID: String, seq: Int64?) {
        if !messageID.isEmpty {
            inlineToneIRByMessageKey["id:\(messageID)"] = doc
        }
        if let seq {
            inlineToneIRByMessageKey["seq:\(seq)"] = doc
        }
    }

    private func makeRestoredUIItem(from message: ChatMessage) -> ChatMessageUIItem {
        let restoredDoc = inlineToneIRByMessageKey["id:\(message.id)"]
            ?? message.seq.flatMap { inlineToneIRByMessageKey["seq:\($0)"] }
        return ChatMessageUIItem(message: message, inlineToneIR: restoredDoc)
    }

    private func ensureStreamingTurn(runID: String?) -> StreamingTurnBuffer {
        if let existing = streamingTurn {
            if let runID, existing.runID == nil {
                existing.runID = runID
            }
            if let runID {
                activeRunID = runID
            }
            isStreaming = true
            return existing
        }

        let created = StreamingTurnBuffer(
            conversationID: conversationID,
            runID: runID ?? activeRunID,
            coalesceIntervalNanoseconds: streamCoalesceNanoseconds
        )
        streamingTurn = created
        isStreaming = true
        if let runID {
            activeRunID = runID
        }
        return created
    }

    private func finalizeStreamingAssistantMessage() {
        if let turn = streamingTurn {
            turn.flushPendingDeltas()
            let finalMessage = turn.buildChatMessage(isStreaming: false)
            let hasMaterialContent = !finalMessage.content.isEmpty
                || finalMessage.thinking != nil
                || !finalMessage.toolCalls.isEmpty
                || turn.inlineToneIR != nil
                || turn.serverMessageID != nil

            if hasMaterialContent {
                if let doc = turn.inlineToneIR {
                    rememberInlineToneIR(doc, messageID: finalMessage.id, seq: finalMessage.seq)
                }
                let uiItem = ChatMessageUIItem(
                    message: finalMessage,
                    inlineToneIR: turn.inlineToneIR,
                    uiID: turn.turnUUID,
                    markdownBlocks: turn.markdownAccumulator.blocks,
                    validatedToneIR: turn.validatedToneIR
                )
                messages.append(uiItem)
            }
            streamingTurn = nil
        }

        // Also finalize any legacy pre-seeded streaming items in `messages` if present.
        if messages.contains(where: \.message.isStreaming) {
            messages = messages.map { item in
                guard item.message.isStreaming else { return item }
                return ChatMessageUIItem(
                    message: ChatMessage(
                        id: item.message.id,
                        conversationID: item.message.conversationID,
                        role: item.message.role,
                        content: item.message.content,
                        thinking: item.message.thinking,
                        toolCalls: item.message.toolCalls,
                        createdAt: item.message.createdAt,
                        runID: item.message.runID,
                        isStreaming: false,
                        seq: item.message.seq
                    ),
                    inlineToneIR: item.inlineToneIR,
                    uiID: item.uiID,
                    markdownBlocks: item.markdownBlocks,
                    validatedToneIR: item.validatedToneIR
                )
            }
        }

        isStreaming = false
        activeRunID = nil
    }

    private func isHubChatPluginAbsent(for error: any Error) async -> Bool {
        guard let appError = error as? FDBAppError else { return false }
        switch appError {
        case .pluginUnavailable:
            return true
        case let .httpStatus(status, _) where status == 404 || status == 501:
            if let manifest = try? await apiClient.fetchUIManifest(endpoint: endpoint) {
                return !manifest.isWorkspaceHubChatAvailable()
            }
            return status == 501
        case let .problem(problem) where problem.status == 404 || problem.status == 501:
            if let manifest = try? await apiClient.fetchUIManifest(endpoint: endpoint) {
                return !manifest.isWorkspaceHubChatAvailable()
            }
            return problem.status == 501
        default:
            return false
        }
    }

    private func updateLastSeq(_ seq: Int64) {
        if let existing = lastSeq {
            lastSeq = max(existing, seq)
        } else {
            lastSeq = seq
        }
    }

    private func updateLastMessageSeq(_ seq: Int64) {
        if let existing = lastMessageSeq {
            lastMessageSeq = max(existing, seq)
        } else {
            lastMessageSeq = seq
        }
    }

    private func scheduleMarkConversationRead(lastReadSeq: Int64) {
        guard lastReadSeq > 0 else { return }
        if let marked = lastMarkedReadSeq, marked >= lastReadSeq {
            return
        }
        readReceiptTask?.cancel()
        let delay = readReceiptDebounceNanoseconds
        let targetEndpoint = endpoint
        let convID = conversationID
        let client = apiClient

        readReceiptTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self else { return }
            let succeeded = (try? await client.markConversationRead(
                endpoint: targetEndpoint,
                conversationID: convID,
                lastReadSeq: lastReadSeq
            )) ?? false
            if succeeded {
                self.lastMarkedReadSeq = max(self.lastMarkedReadSeq ?? 0, lastReadSeq)
            }
        }
    }

    private static func humanizeToolName(_ toolName: String) -> String {
        switch toolName.lowercased() {
        case "kb_search", "search":
            return "检索空间知识库"
        case "table_list", "table_query":
            return "查阅空间数据表"
        case "file_read", "read_file":
            return "查阅工作区文档"
        default:
            return "查阅工作区资料"
        }
    }

    private static func parseJSONObject(_ raw: String) -> [String: AnyJSONValue]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else {
            return nil
        }
        guard let decoded = try? JSONDecoder().decode(AnyJSONValue.self, from: data) else {
            return nil
        }
        return decoded.objectValue
    }

    private static func extractString(_ obj: [String: AnyJSONValue]?, keys: [String]) -> String? {
        guard let obj else { return nil }
        for key in keys {
            if let value = obj[key]?.stringValue, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func extractIdentifier(_ obj: [String: AnyJSONValue]?, keys: [String]) -> String? {
        guard let obj else { return nil }
        for key in keys {
            if let str = obj[key]?.stringValue, !str.isEmpty {
                return str
            }
            if let num = obj[key]?.intValue {
                return String(num)
            }
        }
        return nil
    }

    private static func extractInt64(_ obj: [String: AnyJSONValue]?, keys: [String]) -> Int64? {
        guard let obj else { return nil }
        for key in keys {
            if let value = obj[key]?.intValue {
                return value
            }
        }
        return nil
    }

    /// Loads a validated same-origin space image/PDF referenced inside an assistant Markdown message.
    /// Rejects third-party origins, `file://`, `data:`, `javascript:`, path traversal, and SVG/HTML.
    public func loadInlineMarkdownMedia(
        rawSource: String,
        altText: String
    ) async -> ToneMarkdownMediaLoadOutcome {
        guard case let .spaceFile(spaceSlug, path)? = SpaceMediaSafetyPolicy.resolveAuthorizedMediaTarget(
            rawSource: rawSource,
            allowedBaseURL: endpoint.baseURL
        ) else {
            return .blocked
        }

        let cacheKey = "\(spaceSlug)::\(path)"
        if let cached = inlineMediaCache[cacheKey] {
            return .loaded(cached)
        }

        do {
            let binary = try await apiClient.downloadSpaceFile(
                endpoint: endpoint,
                spaceSlug: spaceSlug,
                path: path,
                maxBytes: SpaceMediaSafetyPolicy.defaultMaxPreviewBytes
            )
            guard let verifiedKind = SpaceMediaSafetyPolicy.validateSafeBinaryPayload(
                data: binary.data,
                declaredMimeType: binary.mimeType,
                path: binary.path
            ) else {
                return .blocked
            }

            let previewKind: TonePreviewMediaKind = verifiedKind == .pdf ? .pdf : .image
            let loaded = ToneLoadedMedia(
                kind: previewKind,
                title: altText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? binary.name : altText,
                filename: SpaceMediaSafetyPolicy.sanitizedPreviewFilename(path: binary.path, fallbackKind: verifiedKind),
                mimeType: binary.mimeType,
                sizeBytes: binary.sizeBytes,
                data: binary.data
            )
            if inlineMediaCache.count >= 24 {
                inlineMediaCache.removeAll(keepingCapacity: true)
            }
            inlineMediaCache[cacheKey] = loaded
            return .loaded(loaded)
        } catch {
            let presented = HumanError.present(anyError: error)
            if presented.recoveryAction == .signInAgain {
                sessionRevoked = true
                onSessionRevoked?()
            }
            return .failed
        }
    }

    private static func decodeToneIRDocument(from value: AnyJSONValue) -> ToneIRDocument? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(ToneIRDocument.self, from: data)
    }
}
