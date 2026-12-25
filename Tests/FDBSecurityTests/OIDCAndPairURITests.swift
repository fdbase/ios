import FDBCore
import FDBSecurity
import Foundation
import Testing

@Suite("OIDC PKCE & PairCodeURIValidator")
struct OIDCAndPairURITests {
    @Test("RFC 7636 Appendix B S256 PKCE test vector matches exactly")
    func rfc7636AppendixBTestVector() throws {
        let coordinator = OIDCPKCECoordinator()
        // RFC 7636 Appendix B official test vector:
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let challenge = try coordinator.computeS256CodeChallenge(codeVerifier: verifier)
        #expect(challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test("OIDC PKCE session generates high-entropy URL-safe values and validates callbacks strictly")
    func oidcSessionAndCallbackVerification() throws {
        let coordinator = OIDCPKCECoordinator()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let session = try coordinator.createSession(providerSlug: "okta-corp", now: t0)

        #expect((43...128).contains(session.codeVerifier.count))
        #expect(!session.codeVerifier.contains("="))
        #expect(!session.codeVerifier.contains("+"))
        #expect(!session.codeVerifier.contains("/"))
        #expect(session.codeChallengeMethod == "S256")
        #expect(try coordinator.computeS256CodeChallenge(codeVerifier: session.codeVerifier) == session.codeChallenge)
        #expect(!session.description.contains(session.codeVerifier))
        #expect(!session.description.contains(session.state))

        let authURL = try coordinator.buildAuthorizationURL(
            baseURL: "https://fdbase.corp.example:8443",
            redirectURI: "fdb://auth/callback",
            session: session
        )
        #expect(authURL.absoluteString.hasPrefix("https://fdbase.corp.example:8443/api/v1/auth/oidc/okta-corp/login?"))
        #expect(authURL.absoluteString.contains("code_challenge_method=S256"))

        // Valid callback
        let validCallback = "fdb://auth/callback?code=auth_code_999&state=\(session.state)"
        let verified = coordinator.verifyCallback(
            expectedSession: session,
            callbackURL: validCallback,
            now: t0.addingTimeInterval(30)
        )
        #expect(
            verified == .verified(
                OIDCAuthResult(code: "auth_code_999", state: session.state, codeVerifier: session.codeVerifier)
            )
        )

        // Wrong state rejected
        let wrongState = coordinator.verifyCallback(
            expectedSession: session,
            callbackURL: "fdb://auth/callback?code=auth_code_999&state=forged_state",
            now: t0.addingTimeInterval(30)
        )
        #expect(wrongState == .stateMismatch)

        // Malformed percent-encoding (%ZZ) rejected
        let malformed = coordinator.verifyCallback(
            expectedSession: session,
            callbackURL: "fdb://auth/callback?code=abc%ZZ&state=\(session.state)",
            now: t0.addingTimeInterval(30)
        )
        #expect(malformed == .malformedCallback)

        // Expired session rejected
        let expired = coordinator.verifyCallback(
            expectedSession: session,
            callbackURL: validCallback,
            now: t0.addingTimeInterval(601)
        )
        #expect(expired == .sessionExpired)

        // Provider error surfaced cleanly
        let providerErr = coordinator.verifyCallback(
            expectedSession: session,
            callbackURL: "fdb://auth/callback?error=access_denied&error_description=User%20cancelled&state=\(session.state)",
            now: t0.addingTimeInterval(10)
        )
        #expect(providerErr == .providerError(error: "access_denied", description: "User cancelled"))
    }

    @Test("OIDCAuthenticator completes PKCE flow via injected launcher and rejects CSRF state mismatch")
    func oidcAuthenticatorEndToEnd() async throws {
        let authenticator = OIDCAuthenticator { authURL, scheme in
            #expect(scheme == "fdb")
            let components = URLComponents(url: authURL, resolvingAgainstBaseURL: false)
            let state = components?.queryItems?.first(where: { $0.name == "state" })?.value ?? ""
            return URL(string: "fdb://auth/callback?code=exch_code_123&state=\(state)")!
        }

        let result = try await authenticator.authenticate(
            baseURL: "https://fdbase.corp.example",
            providerSlug: "azure-ad",
            callbackScheme: "fdb"
        )
        #expect(result.code == "exch_code_123")
        #expect(!result.codeVerifier.isEmpty)

        // Tampered state in callback must fail verification
        let tamperedAuth = OIDCAuthenticator { _, _ in
            URL(string: "fdb://auth/callback?code=exch_code_123&state=attacker_csrf")!
        }
        await #expect(throws: OIDCAuthenticatorError.verificationFailed(.stateMismatch)) {
            _ = try await tamperedAuth.authenticate(
                baseURL: "https://fdbase.corp.example",
                providerSlug: "azure-ad",
                callbackScheme: "fdb"
            )
        }
    }

    @Test("PairCodeURIValidator accepts valid HTTPS pair URIs and blocks injection vectors")
    func pairCodeURIValidatorSecurity() {
        let validSPKI = "sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        let encodedOrigin = "https%3A%2F%2Ffdbase.corp.example%3A443"
        let encodedSPKI = validSPKI.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let valid = PairCodeURIValidator.validate("fdb://pair?origin=\(encodedOrigin)&code=PAIR_CODE_98765&spki=\(encodedSPKI)")
        #expect(
            valid == .valid(
                ParsedPairURI(
                    origin: "https://fdbase.corp.example",
                    code: "PAIR_CODE_98765",
                    spkiPin: validSPKI
                )
            )
        )

        // Rejects javascript:, data:, cleartext public http://, userinfo spoofing, path/query in origin, %ZZ
        #expect(PairCodeURIValidator.validate("javascript:alert(1)") == .invalid(.unsupportedScheme))
        #expect(PairCodeURIValidator.validate("data:text/html,<h1>hi</h1>") == .invalid(.unsupportedScheme))
        #expect(
            PairCodeURIValidator.validate("fdb://pair?origin=http%3A%2F%2Fpublic.example.com&code=PAIR_CODE_98765")
                == .invalid(.insecureOriginScheme)
        )
        #expect(
            PairCodeURIValidator.validate("fdb://pair?origin=https%3A%2F%2Fevil%40good.example.com&code=PAIR_CODE_98765")
                == .invalid(.userinfoNotAllowed)
        )
        #expect(
            PairCodeURIValidator.validate("fdb://pair?origin=https%3A%2F%2Fgood.example.com%2Fadmin&code=PAIR_CODE_98765")
                == .invalid(.originHasPathOrQuery)
        )
        #expect(
            PairCodeURIValidator.validate("fdb://pair?origin=https%3A%2F%2Fgood.example.com&code=bad%ZZcode")
                == .invalid(.malformedURI)
        )
        #expect(
            PairCodeURIValidator.validate("fdb://pair?origin=https%3A%2F%2Fgood.example.com&code=123")
                == .invalid(.invalidCodeFormat)
        )

        // Loopback HTTP allowed ONLY when allowDebugLoopbackHTTP == true
        let loopbackURI = "fdb://pair?origin=http%3A%2F%2F127.0.0.1%3A8080&code=DEV_PAIR_12345"
        #expect(PairCodeURIValidator.validate(loopbackURI, allowDebugLoopbackHTTP: false) == .invalid(.insecureOriginScheme))
        #expect(
            PairCodeURIValidator.validate(loopbackURI, allowDebugLoopbackHTTP: true)
                == .valid(ParsedPairURI(origin: "http://127.0.0.1:8080", code: "DEV_PAIR_12345"))
        )
    }
}
