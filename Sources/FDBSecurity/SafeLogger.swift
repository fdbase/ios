import FDBCore
import Foundation
import OSLog

/// Redacting OSLog wrapper enforcing `.private` privacy level and automatic scrubbing of
/// Bearer tokens, `fdb_` tokens, JWTs, `fdbase_session` cookies, PEM private keys, and
/// secret key-value pairs before any message reaches unified logging.
public struct SafeLogger: SafeLoggerProtocol, Sendable {
    public typealias Sink = @Sendable (SafeLogLevel, String, String) -> Void

    public static let defaultSubsystem = "com.fdbase.mobile"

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
        let osLogger = Logger(subsystem: subsystem, category: category)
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
        guard !input.isEmpty else { return input }
        var out = input

        let rules: [(String, String)] = [
            (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#, "[REDACTED_PRIVATE_KEY]"),
            (#"(?i)\b((?:set-)?cookie\s*[:=]\s*)[^\r\n]+"#, "$1[REDACTED]"),
            (#"(?i)\b(fdbase_session\s*=\s*)[^;\s,'"\r\n]+"#, "$1[REDACTED]"),
            (#"(?i)(authorization\s*[:=]\s*bearer\s+|bearer\s+)[^\s,;'"}\]]+"#, "$1[REDACTED]"),
            (#"\bfdb_[A-Za-z0-9._~-]{4,}"#, "fdb_[REDACTED]"),
            (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#, "[REDACTED_JWT]"),
            (#"(?i)(\b(?:password|passwd|secret|token|access_token|refresh_token|desktop_token|session_cookie|api_key|apikey|code_verifier|pair_code|client_secret|code)\b\s*[:=]\s*["']?)([^\s,&;"'}\]]+)"#, "$1[REDACTED]"),
        ]

        for (pattern, replacement) in rules {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: replacement)
            }
        }
        return out
    }
}
