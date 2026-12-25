import FDBCore
import FDBSecurity
import Foundation

/// Maps HTTP responses (RFC 9457 `application/problem+json` + Huma 422), `URLError`,
/// `DecodingError`, and `SPKIPinningDelegate` rejections into typed ``FDBAppError`` values.
public enum FDBNetworkErrorMapper: Sendable {
    public static func mapHTTPFailure(
        status: Int,
        contentType: String?,
        bodyData: Data,
        decoder: JSONDecoder = JSONDecoder()
    ) -> FDBAppError {
        let lowerContentType = contentType?.lowercased() ?? ""
        let trimmedText = String(data: bodyData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let looksLikeJSON = lowerContentType.contains("problem+json")
            || lowerContentType.contains("json")
            || trimmedText.hasPrefix("{")

        if looksLikeJSON, !bodyData.isEmpty,
           let parsed = try? decoder.decode(ProblemDetail.self, from: bodyData) {
            let hasProblemPayload = parsed.code != nil
                || parsed.title != nil
                || parsed.detail != nil
                || !parsed.errors.isEmpty
            if hasProblemPayload {
                let normalized = ProblemDetail(
                    type: parsed.type,
                    code: parsed.code,
                    status: parsed.status == 500 && status != 500 ? status : parsed.status,
                    title: parsed.title,
                    detail: parsed.detail,
                    instance: parsed.instance,
                    requestID: parsed.requestID,
                    errors: parsed.errors
                )
                return .problem(normalized)
            }
        }

        if status == 401 {
            return .unauthorized(detail: trimmedText.isEmpty ? "HTTP 401" : String(trimmedText.prefix(240)))
        }
        return .httpStatus(status, rawBody: trimmedText.isEmpty ? nil : String(trimmedText.prefix(400)))
    }

    public static func mapTransportError(
        _ error: any Error,
        host: String?,
        pinningDelegate: SPKIPinningDelegate?
    ) -> FDBAppError {
        if let appError = error as? FDBAppError {
            return appError
        }
        if error is CancellationError {
            return .cancelled
        }

        // Check whether SPKIPinningDelegate rejected this host's TLS handshake (TOFU or pin mismatch)
        if let host, !host.isEmpty,
           let tlsRejection = pinningDelegate?.consumeLastTLSError(forHost: host) {
            return mapSPKIError(tlsRejection)
        }

        if let spkiError = error as? SPKIPinningError {
            return mapSPKIError(spkiError)
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .timedOut:
                return .timeout(detail: "URLError(\(urlError.code.rawValue))")
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
                return .networkUnavailable(detail: "URLError(\(urlError.code.rawValue))")
            case .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
                 .secureConnectionFailed, .clientCertificateRejected, .clientCertificateRequired:
                return .tlsError(detail: "URLError(\(urlError.code.rawValue))")
            default:
                return .networkUnavailable(detail: "URLError(\(urlError.code.rawValue))")
            }
        }

        if let decodingError = error as? DecodingError {
            return .decodingFailed(detail: String(describing: decodingError))
        }

        return .unexpected(
            typeName: String(describing: type(of: error)),
            detail: HumanErrorPresenter.redactDiagnostic(String(describing: error))
        )
    }

    public static func mapSPKIError(_ error: SPKIPinningError) -> FDBAppError {
        switch error {
        case let .pinMismatch(info):
            let expected = info.expectedPins.sorted().joined(separator: ",")
            return .spkiPinMismatch(expected: expected, actual: info.actualSPKISHA256)
        case let .untrustedCertificate(info):
            return .tlsError(
                detail: "untrusted_certificate host=\(info.host) subject=\(info.subject) spki=\(info.spkiSHA256)"
            )
        case let .expiredOrNotYetValid(host, spki):
            return .tlsError(detail: "certificate_validity_window host=\(host) spki=\(spki)")
        case let .emptyCertificateChain(host):
            return .tlsError(detail: "empty_certificate_chain host=\(host)")
        case .invalidCertificateDER:
            return .tlsError(detail: "invalid_certificate_der")
        }
    }
}
