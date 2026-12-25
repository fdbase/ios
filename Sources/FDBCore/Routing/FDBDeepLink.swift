import Foundation

/// Canonical `fdb://` deep links shared across features and `FDBAppShell`.
/// Secrets (`code`) are strictly redacted in `description`.
public enum FDBDeepLink: Sendable, Codable, Equatable, Hashable, CustomStringConvertible {
    case pair(origin: String, code: String, spki: String? = nil)
    case authCallback(code: String?, state: String?, error: String?)
    case hub
    case chat(conversationID: String? = nil)
    case approvals
    case approvalDetail(approvalID: String)
    case spaces
    case spaceDetail(slug: String)
    case settings

    public var description: String {
        switch self {
        case let .pair(origin, _, spki):
            let spkiSummary = spki == nil ? "nil" : "[PRESENT]"
            return "FDBDeepLink.pair(origin=\(origin), code=[REDACTED], spki=\(spkiSummary))"
        case let .authCallback(code, state, error):
            let codeSummary = code == nil ? "nil" : "[REDACTED]"
            let stateSummary = state == nil ? "nil" : "[PRESENT]"
            return "FDBDeepLink.authCallback(code=\(codeSummary), state=\(stateSummary), error=\(error ?? "nil"))"
        case .hub:
            return "FDBDeepLink.hub"
        case let .chat(conversationID):
            return "FDBDeepLink.chat(conversationID=\(conversationID ?? "nil"))"
        case .approvals:
            return "FDBDeepLink.approvals"
        case let .approvalDetail(approvalID):
            return "FDBDeepLink.approvalDetail(approvalID=\(approvalID))"
        case .spaces:
            return "FDBDeepLink.spaces"
        case let .spaceDetail(slug):
            return "FDBDeepLink.spaceDetail(slug=\(slug))"
        case .settings:
            return "FDBDeepLink.settings"
        }
    }
}

public enum FDBDeepLinkParser: Sendable {
    public static func parse(_ url: URL) -> FDBDeepLink? {
        parse(url.absoluteString)
    }

    public static func parse(_ rawURI: String) -> FDBDeepLink? {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096 else { return nil }
        guard !containsASCIIControlCharacters(trimmed) else { return nil }

        // Split scheme://rest manually so malformed percent-encoding in query/path
        // is strictly validated instead of silently mangled or crashed.
        guard let schemeRange = trimmed.range(of: "://") else { return nil }
        let scheme = trimmed[..<schemeRange.lowerBound].lowercased()
        guard scheme == "fdb" else { return nil }

        let afterScheme = String(trimmed[schemeRange.upperBound...])
        let withoutFragment = afterScheme.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? afterScheme
        let querySplit = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let authorityAndPath = String(querySplit[0])
        let rawQuery: String? = querySplit.count > 1 ? String(querySplit[1]) : nil

        let pathSplit = authorityAndPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let rawHost = String(pathSplit[0])
        guard let decodedHost = safePercentDecode(rawHost)?.lowercased(),
              isSafePathComponent(decodedHost) else {
            return nil
        }

        let rawPath = pathSplit.count > 1 ? String(pathSplit[1]) : ""
        var segments: [String] = []
        for rawSegment in rawPath.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = safePercentDecode(String(rawSegment)),
                  isSafePathComponent(decoded) else {
                return nil
            }
            segments.append(decoded)
        }

        guard let query = parseQuery(rawQuery) else {
            return nil
        }

        switch decodedHost {
        case "pair":
            guard let rawOrigin = ResilientDecode.nonBlank(query["origin"] ?? query["server"]),
                  let canonicalOrigin = normalizePairOrigin(rawOrigin),
                  let code = ResilientDecode.nonBlank(query["code"]),
                  !containsASCIIControlCharacters(code) else {
                return nil
            }
            let spki = ResilientDecode.nonBlank(query["spki"])
            if let spki, containsASCIIControlCharacters(spki) {
                return nil
            }
            return .pair(origin: canonicalOrigin, code: code, spki: spki)

        case "auth":
            guard segments.first?.lowercased() == "callback" else { return nil }
            let code = ResilientDecode.nonBlank(query["code"])
            let state = ResilientDecode.nonBlank(query["state"])
            let error = ResilientDecode.nonBlank(query["error"])
            guard code != nil || error != nil else { return nil }
            return .authCallback(code: code, state: state, error: error)

        case "hub":
            return .hub

        case "chat":
            return .chat(conversationID: segments.first)

        case "approvals":
            if let id = segments.first {
                return .approvalDetail(approvalID: id)
            }
            return .approvals

        case "spaces":
            if let slug = segments.first {
                return .spaceDetail(slug: slug)
            }
            return .spaces

        case "settings":
            return .settings

        default:
            // Support canonical workspace-scoped approval deep links:
            // fdb://<space>/approvals/approval/<id>
            if segments.count >= 3,
               segments[0].lowercased() == "approvals",
               segments[1].lowercased() == "approval",
               !segments[2].isEmpty {
                return .approvalDetail(approvalID: segments[2])
            }
            return nil
        }
    }

    /// Strict RFC 3986 percent-decoding that rejects malformed escape sequences such as `%ZZ` or trailing `%`.
    /// Preserves literal `+` (e.g. Base64 SPKI pins and RFC 3986 paths) without converting it to spaces.
    public static func safePercentDecode(_ input: String) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(input.utf8.count)
        let scalars = Array(input.utf8)
        var idx = 0
        while idx < scalars.count {
            let byte = scalars[idx]
            if byte == 0x25 { // '%'
                guard idx + 2 < scalars.count,
                      let high = hexNibble(scalars[idx + 1]),
                      let low = hexNibble(scalars[idx + 2]) else {
                    return nil
                }
                bytes.append((high << 4) | low)
                idx += 3
            } else {
                bytes.append(byte)
                idx += 1
            }
        }
        guard let decoded = String(bytes: bytes, encoding: .utf8),
              !containsASCIIControlCharacters(decoded) else {
            return nil
        }
        return decoded
    }

    /// Validates and canonicalizes a `fdb://pair` server origin strictly as `scheme://host[:port]`.
    /// Rejects userinfo (`@`), non-root paths, queries, fragments, control characters, and
    /// non-loopback plaintext `http://` origins.
    public static func normalizePairOrigin(_ rawOrigin: String) -> String? {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !containsASCIIControlCharacters(trimmed),
              !trimmed.contains("@"),
              !trimmed.contains("\\"),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        guard components.user == nil,
              components.password == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil else {
            return nil
        }
        let path = components.percentEncodedPath
        guard path.isEmpty || path == "/" else {
            return nil
        }

        if scheme == "https" {
            // Allowed for all valid HTTPS hosts.
        } else if scheme == "http" {
            guard isLoopbackHost(host) else {
                return nil
            }
        } else {
            return nil
        }

        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = components.port {
            guard (1...65_535).contains(port) else { return nil }
            let isDefaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            return isDefaultPort ? "\(scheme)://\(formattedHost)" : "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    private static func parseQuery(_ rawQuery: String?) -> [String: String]? {
        guard let rawQuery, !rawQuery.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = safePercentDecode(String(parts[0])) else {
                return nil
            }
            let rawValue = parts.count > 1 ? String(parts[1]) : ""
            guard let value = safePercentDecode(rawValue) else {
                return nil
            }
            result[key] = value
        }
        return result
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30       // '0'...'9'
        case 0x41...0x46: return byte - 0x41 + 10  // 'A'...'F'
        case 0x61...0x66: return byte - 0x61 + 10  // 'a'...'f'
        default: return nil
        }
    }

    private static func containsASCIIControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func isSafePathComponent(_ component: String) -> Bool {
        guard !component.isEmpty,
              !containsASCIIControlCharacters(component),
              component != ".",
              component != "..",
              !component.contains("/"),
              !component.contains("\\"),
              !component.contains("..") else {
            return false
        }
        return true
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }
}
