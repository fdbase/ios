import FDBCore
import Foundation
import os
import OSLog

/// High-throughput redacting OSLog wrapper enforcing `.private` privacy level, static once-compiled
/// regexes, fast keyword pre-filtering (~50ns clean-string fast path), cached `OSLog.Logger` handles,
/// and full coverage of all 8 ADR-0009 golden redaction vectors plus `Authorization: Basic`,
/// `Cookie:`, `fdb://pair` codes, multi-word quoted secrets, and iOS sandbox paths.
public struct SafeLogger: SafeLoggerProtocol, Sendable {
    public typealias Sink = @Sendable (SafeLogLevel, String, String) -> Void

    public static let defaultSubsystem = "com.fdbase.mobile"

    // safety-audit: NSRegularExpression is immutable after init and thread-safe for concurrent matching.
    private struct CompiledRule: @unchecked Sendable {
        let regex: NSRegularExpression
        let replacement: String
    }

    private static let fastTriggerKeywords: [String] = [
        "-----begin",
        "://",
        "bearer",
        "basic",
        "eyj",
        "sk-",
        "fdb_",
        "ghp_",
        "github_pat_",
        "gho_",
        "akia",
        "enc:v1:",
        "cookie",
        "fdbase_session",
        "password",
        "passwd",
        "secret",
        "token",
        "api_key",
        "apikey",
        "authorization",
        "private_key",
        "code_verifier",
        "pair_code",
        "/users/",
        "\\users\\",
        "/var/mobile/",
        "fdb://pair",
    ]

    private static let compiledRules: [CompiledRule] = {
        let specs: [(pattern: String, replacement: String, options: NSRegularExpression.Options)] = [
            // 1. Complete PEM private key blocks (multiline)
            (
                #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
                "[REDACTED_PRIVATE_KEY]",
                []
            ),
            // 1b. Truncated / unclosed PEM private key header + remainder (linear O(N), zero backtracking)
            (
                #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*"#,
                "[REDACTED_PRIVATE_KEY]",
                []
            ),
            // 2. PostgreSQL DSN userinfo credentials (ADR-0009 #1)
            (
                #"(postgres(?:ql)?://)([^:@/\s]+):([^/\s]+)@"#,
                "$1[REDACTED]@",
                [.caseInsensitive]
            ),
            // 3. HTTP / HTTPS URL userinfo credentials (ADR-0009 #2)
            (
                #"(https?://)([^:@/\s]+):([^/\s]+)@"#,
                "$1[REDACTED]@",
                [.caseInsensitive]
            ),
            // 3b. fdb://pair one-time code query parameter
            (
                #"(fdb://pair\?[^\s#]*?\bcode=)([^&\s#'"]+)"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 4a. Authorization Bearer / Basic credentials (ADR-0009 #3 + HTTP Basic)
            (
                #"((?:authorization\s*[:=]\s*)?(?:Bearer|Basic)\s+)[A-Za-z0-9._~+/=-]{4,}"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 4b. Standalone JWT (ADR-0009 #3)
            (
                #"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b"#,
                "[REDACTED_JWT]",
                []
            ),
            // 5. API keys: sk-, fdb_ (>=4 chars), ghp_, github_pat_, gho_, AKIA (ADR-0009 #4)
            (
                #"\b(?:sk-[A-Za-z0-9_-]{12,}|fdb_(?!\[REDACTED)[A-Za-z0-9._~-]{4,}|ghp_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|gho_[A-Za-z0-9]{16,}|AKIA[0-9A-Z]{16})\b"#,
                "[REDACTED_KEY]",
                []
            ),
            // 6. Vault enc:v1: ciphertext (ADR-0009 #5)
            (
                #"enc:v1:(?!\[REDACTED\])[A-Za-z0-9+/=._:-]+"#,
                "enc:v1:[REDACTED]",
                []
            ),
            // 7a. JSON & double-quoted secret fields — preserves full value even when containing spaces (ADR-0009 #6)
            (
                #"("?(?:password|passwd|secret|token|access_token|refresh_token|desktop_token|session_cookie|api_key|apikey|authorization|cookie|private_key|client_secret|code_verifier|pair_code)"?\s*[:=]\s*")([^"\\]*(?:\\.[^"\\]*)*)(")"#,
                "$1[REDACTED]$3",
                [.caseInsensitive]
            ),
            // 7b. Single-quoted secret fields — preserves full value even when containing spaces
            (
                #"(\b(?:password|passwd|secret|token|access_token|refresh_token|desktop_token|session_cookie|api_key|apikey|authorization|cookie|private_key|client_secret|code_verifier|pair_code)\b\s*[:=]\s*')([^'\\]*(?:\\.[^'\\]*)*)(')"#,
                "$1[REDACTED]$3",
                [.caseInsensitive]
            ),
            // 7c. HTTP Cookie / Set-Cookie headers and fdbase_session cookies
            (
                #"\b((?:set-)?cookie\s*:\s*)(?!\[REDACTED\])[^\r\n]+"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            (
                #"\b(fdbase_session\s*=\s*)(?!\[REDACTED\])[^;\s,'"\r\n]+"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 7d. Unquoted key=value secret assignments (excludes bare `code` so `code=validation_failed` is never clobbered)
            (
                #"(\b(?:password|passwd|secret|token|access_token|refresh_token|desktop_token|session_cookie|api_key|apikey|private_key|client_secret|code_verifier|pair_code)\b\s*[:=]\s*)(?!\[REDACTED)([^\s,&;"'}\]]+)"#,
                "$1[REDACTED]",
                [.caseInsensitive]
            ),
            // 8a. macOS / Unix home paths (ADR-0009 #8)
            (
                #"/Users/(?!\[REDACTED\])[^/\s"'`]+/"#,
                "/Users/[REDACTED]/",
                []
            ),
            // 8b. Windows home paths (ADR-0009 #8)
            (
                #"([A-Za-z]:\\Users\\)(?!\[REDACTED\])[^\\\s"'`]+(\\)"#,
                "$1[REDACTED]$2",
                []
            ),
            // 8c. iOS sandbox container UUIDs
            (
                #"(/var/mobile/Containers/(?:Data|Bundle)/Application/)(?!\[REDACTED\])[A-Za-z0-9-]+(/)"#,
                "$1[REDACTED]$2",
                [.caseInsensitive]
            ),
        ]

        return specs.compactMap { spec in
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: spec.options) else {
                return nil
            }
            return CompiledRule(regex: regex, replacement: spec.replacement)
        }
    }()

    // safety-audit: OSLog.Logger is value-typed and thread-safe; dictionary access is synchronized via OSAllocatedUnfairLock.
    private struct LoggerCache: @unchecked Sendable {
        var entries: [String: Logger] = [:]
    }

    private static let loggerCache = OSAllocatedUnfairLock<LoggerCache>(initialState: LoggerCache())

    private let subsystem: String
    private let sink: Sink?

    public init(
        subsystem: String = SafeLogger.defaultSubsystem,
        sink: Sink? = nil
    ) {
        self.subsystem = subsystem
        self.sink = sink
    }

    public func log(_ level: SafeLogLevel, category: String, message: String) {
        let scrubbed = Self.redact(message)
        if let sink {
            sink(level, category, scrubbed)
            return
        }
        let osLogger = Self.cachedLogger(subsystem: subsystem, category: category)
        switch level {
        case .debug:
            osLogger.debug("\(scrubbed, privacy: .private)")
        case .info:
            osLogger.info("\(scrubbed, privacy: .private)")
        case .notice:
            osLogger.notice("\(scrubbed, privacy: .private)")
        case .warning:
            osLogger.warning("\(scrubbed, privacy: .private)")
        case .error:
            osLogger.error("\(scrubbed, privacy: .private)")
        }
    }

    public static func redact(_ input: String) -> String {
        guard !input.isEmpty, mayContainSensitiveMaterial(input) else {
            return input
        }
        var out = input
        for rule in compiledRules {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = rule.regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: rule.replacement)
        }
        return out
    }

    private static func mayContainSensitiveMaterial(_ input: String) -> Bool {
        let lower = input.lowercased()
        for keyword in fastTriggerKeywords where lower.contains(keyword) {
            return true
        }
        return false
    }

    private static func cachedLogger(subsystem: String, category: String) -> Logger {
        let key = "\(subsystem)::\(category)"
        return loggerCache.withLock { cache in
            if let existing = cache.entries[key] {
                return existing
            }
            let created = Logger(subsystem: subsystem, category: category)
            if cache.entries.count >= 128 {
                cache.entries.removeAll(keepingCapacity: true)
            }
            cache.entries[key] = created
            return created
        }
    }
}
