import FDBCore
import FDBSecurity
import Foundation
import LocalAuthentication
import os
import Testing

@Suite("SafeLogger & BiometricAuthHelper")
struct SafeLoggerAndBiometricTests {
    @Test("SafeLogger redacts bearer tokens, fdb_ tokens, cookies, JWTs, PEM keys, and secret fields")
    func redactsAllSecretPatterns() {
        let captured = OSAllocatedUnfairLock<[String]>(initialState: [])
        let logger = SafeLogger { _, _, msg in
            captured.withLock { $0.append(msg) }
        }

        let pemBegin = "-----BEGIN " + "PRIVATE KEY-----"
        let pemEnd = "-----END " + "PRIVATE KEY-----"
        let sensitive = """
        Authorization: Bearer super_secret_token_xyz
        token=fdb_live_9876543210abcdef
        Set-Cookie: fdbase_session=sess_secret_999; HttpOnly
        jwt=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c
        password="my_password_123" code_verifier=verif_secret_456
        \(pemBegin)
        MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC
        \(pemEnd)
        safe_request_id=req_001
        """

        logger.log(.info, category: "SecurityTest", message: sensitive)
        let logged = captured.withLock { $0.first ?? "" }

        #expect(!logged.contains("super_secret_token_xyz"))
        #expect(!logged.contains("fdb_live_9876543210abcdef"))
        #expect(!logged.contains("sess_secret_999"))
        #expect(!logged.contains("SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"))
        #expect(!logged.contains("my_password_123"))
        #expect(!logged.contains("verif_secret_456"))
        #expect(!logged.contains("MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC"))
        #expect(logged.contains("[REDACTED]"))
        #expect(logged.contains("[REDACTED_PRIVATE_KEY]"))
        #expect(logged.contains("safe_request_id=req_001"))
    }

    @Test("BiometricAuthHelper maps all LABiometryType cases cleanly")
    func mapsBiometryTypes() {
        #expect(BiometricAuthHelper.mapBiometryType(.faceID) == .faceID)
        #expect(BiometricAuthHelper.mapBiometryType(.touchID) == .touchID)
        #expect(BiometricAuthHelper.mapBiometryType(.opticID) == .opticID)
        #expect(BiometricAuthHelper.mapBiometryType(.none) == .none)
    }
}
