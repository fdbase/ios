import CryptoKit
import Foundation
import os

/// Cross-platform deterministic redactor implementing the 8 golden rules in
/// `contracts/diagnostics-redaction-golden.json` (ADR-0009) plus linear unclosed-PEM,
/// cookie/session, Basic auth, pair-URI, short `fdb_` token, and iOS container path protection.
public struct DiagnosticsRedactor: Sendable {
    // safety-audit: NSRegularExpression is immutable after initialization; thread-safe for concurrent stringByReplacingMatches calls.
    private struct CompiledRule: @unchecked Sendable {
        let regex: NSRegularExpression
        let replacement: String
    }

    private struct RedactedDigestCache: Sendable {
        var set: Set<String> = []
        var fifo: [String] = []
    }

    private static let maxCachedDigests = 64
    private static let digestCache = OSAllocatedUnfairLock<RedactedDigestCache>(
        initialState: RedactedDigestCache()
    )

    private static let compiledRules: [CompiledRule] = {
        let definitions: [(pattern: String, replacement: String, options: NSRegularExpression.Options)] = [
            // 1a. PEM private keys (closed multiline)
            (
                #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
                "[REDACTED_PRIVATE_KEY]",
                []
            ),
            // 1b. Unclosed / truncated PEM private keys (linear O(n) match to end of payload)
            (
                #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*$"#,
                "[REDACTED_PRIVATE_KEY]",
                []
            ),
            // 2. PostgreSQL DSN userinfo credentials
            (
                #"(postgres(?:ql)?://)([^:@/\s]+):([^/\s]+)@"#,
                "$1[REDACTED]@",
                [.caseInsensitive]
            ),
            // 3. HTTP / HTTPS URL userinfo credentials
            (
                #"(https?://)([^:@/\s]+):([^/\s]+)@"#,
                "$1[REDACTED]@",
                [.caseInsensitive]
            ),
            // 3b. Pairing URI one-time code parameter (fdb://pair?...&code=...)
            (
                #"(fdb://[^\s"'`]*?[?&]code=)[^&\s"'`#]+"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 4a. Authorization Bearer token
            (
                #"(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 4b. Authorization Basic credentials
            (
                #"(Basic\s+)[A-Za-z0-9+/=]{6,}"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 4c. Standalone JWT
            (
                #"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b"#,
                "[REDACTED_JWT]",
                []
            ),
            // 5. API keys (sk-, fdb_*, ghp_, github_pat_, gho_, AKIA)
            (
                #"\b(?:sk-[A-Za-z0-9_-]{12,}|fdb_(?:pat|tok|key|sec|live|test|sess|pair|bearer)[A-Za-z0-9_-]*|fdb_[A-Za-z0-9_-]{10,}|ghp_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|gho_[A-Za-z0-9]{16,}|AKIA[0-9A-Z]{16})\b"#,
                "[REDACTED_KEY]",
                []
            ),
            // 6. Vault enc:v1: ciphertext
            (
                #"enc:v1:[A-Za-z0-9+/=._:-]+"#,
                "enc:v1:[REDACTED]",
                []
            ),
            // 7a. JSON secret fields
            (
                #"("(?:password|passwd|secret|token|access_token|refresh_token|api_key|apikey|authorization|cookie|set-cookie|private_key|client_secret)"\s*:\s*")([^"\\]*(?:\\.[^"\\]*)*)(")"#,
                "$1[REDACTED]$3",
                [.caseInsensitive]
            ),
            // 7b. HTTP Cookie / Set-Cookie headers & fdbase_session cookies
            (
                #"((?:Set-Cookie|Cookie)\s*:\s*)[^\r\n"]+"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            (
                #"(fdbase_session=)[^;\s"'&,]+"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 8a. macOS / Unix home paths
            (
                #"/Users/[^/\s"'`]+/"#,
                "/Users/[REDACTED]/",
                []
            ),
            // 8b. Windows home paths
            (
                #"([A-Za-z]:\\Users\\)[^\\\s"'`]+(\\)"#,
                "$1[REDACTED]$2",
                []
            ),
            // 8c. iOS application sandbox container UUID paths
            (
                #"/(?:private/)?var/mobile/Containers/Data/Application/[0-9A-Fa-f-]{8,}/"#,
                "/var/mobile/Containers/Data/Application/[REDACTED]/",
                []
            ),
        ]

        return definitions.compactMap { item in
            guard let regex = try? NSRegularExpression(pattern: item.pattern, options: item.options) else {
                return nil
            }
            return CompiledRule(regex: regex, replacement: item.replacement)
        }
    }()

    public init() {}

    /// Redacts all sensitive patterns deterministically.
    public func redact(_ input: String) -> String {
        Self.redact(input)
    }

    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        guard mayContainSensitiveMaterial(input) else { return input }

        let useDigestMemo = input.utf8.count >= 128
        var inputDigest: String?
        if useDigestMemo {
            let digest = sha256Hex(of: input)
            let alreadyClean = digestCache.withLock { $0.set.contains(digest) }
            if alreadyClean {
                return input
            }
            inputDigest = digest
        }

        var output = input
        for rule in compiledRules {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = rule.regex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: rule.replacement
            )
        }

        if output.utf8.count >= 128 {
            let outDigest = (output == input && inputDigest != nil) ? (inputDigest ?? sha256Hex(of: output)) : sha256Hex(of: output)
            digestCache.withLock { cache in
                guard !cache.set.contains(outDigest) else { return }
                while cache.fifo.count >= maxCachedDigests, let evicted = cache.fifo.first {
                    cache.fifo.removeFirst()
                    cache.set.remove(evicted)
                }
                cache.set.insert(outDigest)
                cache.fifo.append(outDigest)
            }
        }

        return output
    }

    private static func mayContainSensitiveMaterial(_ text: String) -> Bool {
        let probes = [
            "-----BEGIN",
            "://",
            "Bearer",
            "bearer",
            "BEARER",
            "Basic",
            "basic",
            "BASIC",
            "eyJ",
            "sk-",
            "fdb_",
            "ghp_",
            "github_pat_",
            "gho_",
            "AKIA",
            "enc:v1:",
            "\"",
            "Cookie",
            "cookie",
            "COOKIE",
            "fdbase_session",
            "/Users/",
            ":\\Users\\",
            "/var/mobile/",
        ]
        for probe in probes where text.contains(probe) {
            return true
        }
        return false
    }

    private static func sha256Hex(of text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
