import Foundation

/// Cross-platform deterministic redactor implementing the 8 golden rules in
/// `shared/contracts/diagnostics-redaction-golden.json` (ADR-0009).
public struct DiagnosticsRedactor: Sendable {
    private struct Rule: Sendable {
        let pattern: String
        let replacement: String
        let options: NSRegularExpression.Options
    }

    private static let rules: [Rule] = [
        // 1. PEM private keys (multiline)
        Rule(
            pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
            replacement: "[REDACTED_PRIVATE_KEY]",
            options: []
        ),
        // 2. PostgreSQL DSN userinfo credentials
        Rule(
            pattern: #"(postgres(?:ql)?://)([^:@/\s]+):([^/\s]+)@"#,
            replacement: "$1[REDACTED]@",
            options: [.caseInsensitive]
        ),
        // 3. HTTP / HTTPS URL userinfo credentials
        Rule(
            pattern: #"(https?://)([^:@/\s]+):([^/\s]+)@"#,
            replacement: "$1[REDACTED]@",
            options: [.caseInsensitive]
        ),
        // 4a. Authorization Bearer token
        Rule(
            pattern: #"(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}"#,
            replacement: "$1[REDACTED]",
            options: [.caseInsensitive]
        ),
        // 4b. Standalone JWT
        Rule(
            pattern: #"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b"#,
            replacement: "[REDACTED_JWT]",
            options: []
        ),
        // 5. API keys (sk-, fdb_, ghp_, github_pat_, gho_, AKIA)
        Rule(
            pattern: #"\b(?:sk-[A-Za-z0-9_-]{12,}|fdb_[A-Za-z0-9_-]{12,}|ghp_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|gho_[A-Za-z0-9]{16,}|AKIA[0-9A-Z]{16})\b"#,
            replacement: "[REDACTED_KEY]",
            options: []
        ),
        // 6. Vault enc:v1: ciphertext
        Rule(
            pattern: #"enc:v1:[A-Za-z0-9+/=._:-]+"#,
            replacement: "enc:v1:[REDACTED]",
            options: []
        ),
        // 7. JSON secret fields
        Rule(
            pattern: #"("(?:password|passwd|secret|token|access_token|refresh_token|api_key|apikey|authorization|cookie|private_key|client_secret)"\s*:\s*")([^"\\]*(?:\\.[^"\\]*)*)(")"#,
            replacement: "$1[REDACTED]$3",
            options: [.caseInsensitive]
        ),
        // 8a. macOS / Unix home paths
        Rule(
            pattern: #"/Users/[^/\s"'`]+/"#,
            replacement: "/Users/[REDACTED]/",
            options: []
        ),
        // 8b. Windows home paths
        Rule(
            pattern: #"([A-Za-z]:\\Users\\)[^\\\s"'`]+(\\)"#,
            replacement: "$1[REDACTED]$2",
            options: []
        ),
    ]

    public init() {}

    /// Redacts all sensitive patterns deterministically.
    public func redact(_ input: String) -> String {
        Self.redact(input)
    }

    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = input
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: rule.options) else {
                continue
            }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: rule.replacement
            )
        }
        return output
    }
}
