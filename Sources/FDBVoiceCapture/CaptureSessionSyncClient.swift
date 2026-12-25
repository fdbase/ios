import FDBCore
import Foundation

/// Layer 6 pure-native `URLSession` client syncing capture sessions, rolling audio segments,
/// finalization, and explicit personal-to-team meeting promotion against the Step 2 FDBase
/// control-plane API contract.
public final class CaptureSessionSyncClient: CaptureSessionSyncClientProtocol, Sendable {
    public static let defaultUserAgent = "FDBase-iOS/0.1.0 (iOS; Apple)"
    public static let sessionCookieName = "fdbase_session"

    private let session: URLSession
    private let credentialVault: (any CredentialVaultProtocol)?
    private let urlSessionDelegateRef: (any URLSessionDelegate & Sendable)?
    private let userAgent: String

    public init(
        session: URLSession? = nil,
        credentialVault: (any CredentialVaultProtocol)? = nil,
        urlSessionDelegate: (any URLSessionDelegate & Sendable)? = nil,
        userAgent: String = CaptureSessionSyncClient.defaultUserAgent
    ) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            self.session = URLSession(
                configuration: config,
                delegate: urlSessionDelegate,
                delegateQueue: nil
            )
        }
        self.credentialVault = credentialVault
        self.urlSessionDelegateRef = urlSessionDelegate
        self.userAgent = userAgent
    }

    /// Exposes the configured `URLSessionDelegate` (e.g., `SPKIPinningDelegate`) for audit and testing.
    public var pinnedURLSessionDelegate: (any URLSessionDelegate & Sendable)? {
        urlSessionDelegateRef
    }

    // MARK: - CaptureSessionSyncClientProtocol

    /// `POST /api/v1/meetings/capture-sessions`
    public func createCaptureSession(
        endpoint: ServerEndpoint,
        request: CreateCaptureSessionRequest
    ) async throws -> CaptureSessionDTO {
        let bodyData = try Self.makeEncoder().encode(request)
        return try await execute(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "meetings", "capture-sessions"],
            method: "POST",
            bodyData: bodyData,
            responseType: CaptureSessionDTO.self
        )
    }

    /// `POST /api/v1/meetings/capture-sessions/{id}/segments`
    public func uploadSegment(
        endpoint: ServerEndpoint,
        sessionID: String,
        request: UploadCaptureSegmentRequest
    ) async throws -> CaptureAudioSegmentDTO {
        let trimmedID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Missing capture session ID",
                    detail: "Capture session ID is required before uploading segments"
                )
            )
        }
        let bodyData = try Self.makeEncoder().encode(request)
        return try await execute(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "meetings", "capture-sessions", trimmedID, "segments"],
            method: "POST",
            bodyData: bodyData,
            responseType: CaptureAudioSegmentDTO.self
        )
    }

    /// `POST /api/v1/meetings/capture-sessions/{id}/finalize`
    public func finalizeCaptureSession(
        endpoint: ServerEndpoint,
        sessionID: String,
        request: FinalizeCaptureSessionRequest
    ) async throws -> CaptureSessionDTO {
        let trimmedID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Missing capture session ID",
                    detail: "Capture session ID is required to finalize"
                )
            )
        }
        let bodyData = try Self.makeEncoder().encode(request)
        return try await execute(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "meetings", "capture-sessions", trimmedID, "finalize"],
            method: "POST",
            bodyData: bodyData,
            responseType: CaptureSessionDTO.self
        )
    }

    /// `GET /api/v1/meetings/capture-sessions/{id}`
    public func fetchCaptureSession(
        endpoint: ServerEndpoint,
        sessionID: String
    ) async throws -> CaptureSessionDTO {
        let trimmedID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Missing capture session ID",
                    detail: "Capture session ID is required"
                )
            )
        }
        return try await execute(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "meetings", "capture-sessions", trimmedID],
            method: "GET",
            bodyData: nil,
            responseType: CaptureSessionDTO.self
        )
    }

    /// `POST /api/v1/meetings/{id}/promote`
    /// Strictly explicit user-triggered promotion gate: rejects missing target space or meeting ID.
    public func promoteMeeting(
        endpoint: ServerEndpoint,
        meetingID: String,
        request: PromoteMeetingRequest
    ) async throws -> PromotedMeetingDTO {
        let trimmedMeetingID = meetingID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMeetingID.isEmpty else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Missing meeting ID",
                    detail: "Meeting ID is required to promote a personal recording"
                )
            )
        }
        let hasTargetID = !(request.targetSpaceID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasTargetSlug = !(request.targetSpaceSlug?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        guard hasTargetID || hasTargetSlug else {
            throw FDBAppError.problem(
                ProblemDetail(
                    code: "validation_failed",
                    status: 422,
                    title: "Target space required",
                    detail: "Explicit target_space_id or target_space_slug is required for promotion",
                    errors: [FieldValidationError(location: "body.space_slug", message: "required")]
                )
            )
        }

        let bodyData = try Self.makeEncoder().encode(request)
        return try await execute(
            endpoint: endpoint,
            pathSegments: ["api", "v1", "meetings", trimmedMeetingID, "promote"],
            method: "POST",
            bodyData: bodyData,
            responseType: PromotedMeetingDTO.self
        )
    }

    // MARK: - Core Request Execution

    private func execute<Response: Decodable & Sendable>(
        endpoint: ServerEndpoint,
        pathSegments: [String],
        method: String,
        bodyData: Data?,
        responseType: Response.Type
    ) async throws -> Response {
        let url = try buildURL(baseURL: endpoint.baseURL, pathSegments: pathSegments)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, application/problem+json", forHTTPHeaderField: "Accept")

        if let origin = Self.extractOrigin(from: url) {
            request.setValue(origin, forHTTPHeaderField: "Origin")
        }

        if let credentialVault,
           let creds = try? await credentialVault.readCredentials(for: endpoint.serverID) {
            if let bearer = Self.nonBlank(creds.bearerToken) {
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            } else if let cookie = Self.nonBlank(creds.sessionCookie) {
                let header = cookie.contains("=") ? cookie : "\(Self.sessionCookieName)=\(cookie)"
                request.setValue(header, forHTTPHeaderField: "Cookie")
            }
        }

        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let httpResponse: HTTPURLResponse
        do {
            let (rawData, rawResponse) = try await session.data(for: request)
            guard let cast = rawResponse as? HTTPURLResponse else {
                throw FDBAppError.networkUnavailable(detail: "non_http_response")
            }
            data = rawData
            httpResponse = cast
        } catch let appErr as FDBAppError {
            throw appErr
        } catch let urlErr as URLError {
            throw Self.mapURLError(urlErr)
        } catch {
            throw FDBAppError.networkUnavailable(detail: String(describing: type(of: error)))
        }

        let status = httpResponse.statusCode
        guard (200...299).contains(status) else {
            throw Self.mapHTTPFailure(
                status: status,
                contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
                bodyData: data
            )
        }

        do {
            return try Self.makeDecoder().decode(responseType, from: data)
        } catch {
            throw FDBAppError.decodingFailed(detail: String(describing: error))
        }
    }

    private func buildURL(baseURL: String, pathSegments: [String]) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            throw FDBAppError.unexpected(typeName: "InvalidBaseURL", detail: "Malformed base URL")
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        let encoded = pathSegments.map { seg in
            seg.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? seg
        }
        components.percentEncodedPath = basePath + "/" + encoded.joined(separator: "/")
        guard let url = components.url else {
            throw FDBAppError.unexpected(typeName: "InvalidRequestURL", detail: "Unable to construct URL")
        }
        return url
    }

    private static func mapURLError(_ error: URLError) -> FDBAppError {
        switch error.code {
        case .cancelled:
            return .cancelled
        case .timedOut:
            return .timeout(detail: "URLError(\(error.code.rawValue))")
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .secureConnectionFailed, .clientCertificateRejected:
            return .tlsError(detail: "URLError(\(error.code.rawValue))")
        default:
            return .networkUnavailable(detail: "URLError(\(error.code.rawValue))")
        }
    }

    private static func mapHTTPFailure(status: Int, contentType: String?, bodyData: Data) -> FDBAppError {
        if status == 401 {
            return .unauthorized(detail: "status_401")
        }
        let lowerCT = contentType?.lowercased() ?? ""
        if !bodyData.isEmpty,
           (lowerCT.contains("problem+json") || lowerCT.contains("json")),
           let problem = try? makeDecoder().decode(ProblemDetail.self, from: bodyData) {
            return .problem(
                ProblemDetail(
                    type: problem.type,
                    code: problem.code,
                    status: problem.status == 500 && status != 500 ? status : problem.status,
                    title: problem.title,
                    detail: problem.detail,
                    instance: problem.instance,
                    requestID: problem.requestID,
                    errors: problem.errors
                )
            )
        }
        let raw = String(data: bodyData, encoding: .utf8)
        return .httpStatus(status, rawBody: raw)
    }

    private static func extractOrigin(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = url.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            return isDefault ? "\(scheme)://\(formattedHost)" : "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}
