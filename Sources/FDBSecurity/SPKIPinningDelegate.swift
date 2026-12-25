import CryptoKit
import FDBCore
import Foundation
import os
import Security

/// Metadata extracted from a DER-encoded X.509 certificate for L2 TOFU confirmation UI.
public struct CertificateInspection: Sendable, Equatable, Hashable {
    public let subject: String
    public let spkiSHA256: String
    public let notBefore: Date?
    public let notAfter: Date?
    public let isCA: Bool

    public init(
        subject: String,
        spkiSHA256: String,
        notBefore: Date? = nil,
        notAfter: Date? = nil,
        isCA: Bool = false
    ) {
        self.subject = subject
        self.spkiSHA256 = spkiSHA256
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.isCA = isCA
    }
}

/// Recorded when a server with no approved pins presents a certificate untrusted by the
/// OS trust store, enabling the L2 TOFU confirmation sheet.
public struct UntrustedCertificateInfo: Sendable, Equatable, Hashable {
    public let host: String
    public let subject: String
    public let spkiSHA256: String
    public let validUntil: Date?

    public init(
        host: String,
        subject: String,
        spkiSHA256: String,
        validUntil: Date? = nil
    ) {
        self.host = host
        self.subject = subject
        self.spkiSHA256 = spkiSHA256
        self.validUntil = validUntil
    }
}

/// Recorded when a server with existing approved SPKI pins fails pin verification
/// (or attempts to smuggle an unverified forged leaf behind a pinned CA/leaf certificate).
public struct SPKIPinMismatchInfo: Sendable, Equatable, Hashable {
    public let host: String
    public let subject: String
    public let expectedPins: Set<String>
    public let actualSPKISHA256: String

    public init(
        host: String,
        subject: String,
        expectedPins: Set<String>,
        actualSPKISHA256: String
    ) {
        self.host = host
        self.subject = subject
        self.expectedPins = expectedPins
        self.actualSPKISHA256 = actualSPKISHA256
    }
}

public enum SPKIPinningError: Error, Sendable, Equatable, Hashable {
    case emptyCertificateChain(host: String)
    case invalidCertificateDER
    case expiredOrNotYetValid(host: String, spkiSHA256: String)
    case untrustedCertificate(UntrustedCertificateInfo)
    case pinMismatch(SPKIPinMismatchInfo)
}

public enum SPKIPinningOutcome: Sendable, Equatable, Hashable {
    case useCredential
    case performDefaultHandling
    case reject(SPKIPinningError)
}

/// Pure-Swift ASN.1 DER X.509 parser that extracts exact `SubjectPublicKeyInfo` TLV bytes,
/// validity timestamps, subject CN/O summary, and `basicConstraints` CA flag directly from
/// DER bytes (works identically for RSA, ECDSA, Ed25519, and any future key algorithm).
public enum X509SPKIExtractor: Sendable {
    public static let pinPrefix = "sha256/"
    // OID 2.5.29.19 (id-ce-basicConstraints) DER value bytes: 0x55, 0x1D, 0x13
    private static let basicConstraintsOID: [UInt8] = [0x55, 0x1D, 0x13]
    // OID 2.5.4.3 (commonName): 0x55, 0x04, 0x03
    private static let commonNameOID: [UInt8] = [0x55, 0x04, 0x03]
    // OID 2.5.4.10 (organizationName): 0x55, 0x04, 0x0A
    private static let organizationOID: [UInt8] = [0x55, 0x04, 0x0A]

    private struct DERElement {
        let tag: UInt8
        let fullRange: Range<Int>
        let contentRange: Range<Int>
    }

    public static func isValidSPKIPin(_ pin: String) -> Bool {
        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(pinPrefix) else { return false }
        let b64 = String(trimmed.dropFirst(pinPrefix.count))
        guard b64.count == 44, b64.hasSuffix("=") else { return false }
        guard let decoded = Data(base64Encoded: b64), decoded.count == 32 else { return false }
        return true
    }

    public static func computeSPKISHA256Pin(fromCertificateDER der: Data) throws -> String {
        let spki = try extractSPKIDERBytes(fromCertificateDER: der)
        return computeSPKISHA256Pin(fromSPKIDER: spki)
    }

    public static func computeSPKISHA256Pin(fromSPKIDER spkiDER: Data) -> String {
        let digest = SHA256.hash(data: spkiDER)
        return pinPrefix + Data(digest).base64EncodedString()
    }

    public static func computeSPKISHA256Pin(from certificate: SecCertificate) throws -> String {
        let der = SecCertificateCopyData(certificate) as Data
        return try computeSPKISHA256Pin(fromCertificateDER: der)
    }

    public static func extractSPKIDERBytes(fromCertificateDER der: Data) throws -> Data {
        let parsed = try parseCertificate(der)
        return parsed.spkiDER
    }

    public static func inspect(certificateDER der: Data, fallbackSubject: String? = nil) throws -> CertificateInspection {
        let parsed = try parseCertificate(der)
        let pin = computeSPKISHA256Pin(fromSPKIDER: parsed.spkiDER)
        let subject = parsed.subjectSummary ?? fallbackSubject ?? "Unknown"
        return CertificateInspection(
            subject: subject,
            spkiSHA256: pin,
            notBefore: parsed.notBefore,
            notAfter: parsed.notAfter,
            isCA: parsed.isCA
        )
    }

    public static func inspect(certificate: SecCertificate) throws -> CertificateInspection {
        let der = SecCertificateCopyData(certificate) as Data
        let summary = SecCertificateCopySubjectSummary(certificate) as String?
        return try inspect(certificateDER: der, fallbackSubject: summary)
    }

    // MARK: - Internal DER Parsing

    private struct ParsedCertificate {
        let spkiDER: Data
        let subjectSummary: String?
        let notBefore: Date?
        let notAfter: Date?
        let isCA: Bool
    }

    private static func parseCertificate(_ der: Data) throws -> ParsedCertificate {
        let bytes = Array(der)
        let certSeq = try readElement(in: bytes, at: 0, limit: bytes.count)
        guard certSeq.tag == 0x30 else {
            throw SPKIPinningError.invalidCertificateDER
        }

        // TBSCertificate is the first SEQUENCE inside Certificate
        let tbs = try readElement(in: bytes, at: certSeq.contentRange.lowerBound, limit: certSeq.contentRange.upperBound)
        guard tbs.tag == 0x30 else {
            throw SPKIPinningError.invalidCertificateDER
        }

        var cursor = tbs.contentRange.lowerBound
        let tbsEnd = tbs.contentRange.upperBound

        // 1. Optional version [0] EXPLICIT (tag 0xA0)
        var element = try readElement(in: bytes, at: cursor, limit: tbsEnd)
        if element.tag == 0xA0 {
            cursor = element.fullRange.upperBound
            element = try readElement(in: bytes, at: cursor, limit: tbsEnd)
        }

        // 2. serialNumber (INTEGER 0x02)
        guard element.tag == 0x02 else { throw SPKIPinningError.invalidCertificateDER }
        cursor = element.fullRange.upperBound

        // 3. signature AlgorithmIdentifier (SEQUENCE 0x30)
        let sigAlg = try readElement(in: bytes, at: cursor, limit: tbsEnd)
        guard sigAlg.tag == 0x30 else { throw SPKIPinningError.invalidCertificateDER }
        cursor = sigAlg.fullRange.upperBound

        // 4. issuer Name (SEQUENCE 0x30)
        let issuer = try readElement(in: bytes, at: cursor, limit: tbsEnd)
        guard issuer.tag == 0x30 else { throw SPKIPinningError.invalidCertificateDER }
        cursor = issuer.fullRange.upperBound

        // 5. validity Validity (SEQUENCE 0x30 { notBefore, notAfter })
        let validity = try readElement(in: bytes, at: cursor, limit: tbsEnd)
        guard validity.tag == 0x30 else { throw SPKIPinningError.invalidCertificateDER }
        let (notBefore, notAfter) = parseValidity(in: bytes, range: validity.contentRange)
        cursor = validity.fullRange.upperBound

        // 6. subject Name (SEQUENCE 0x30)
        let subject = try readElement(in: bytes, at: cursor, limit: tbsEnd)
        guard subject.tag == 0x30 else { throw SPKIPinningError.invalidCertificateDER }
        let subjectSummary = parseSubjectSummary(in: bytes, range: subject.contentRange)
        cursor = subject.fullRange.upperBound

        // 7. subjectPublicKeyInfo SubjectPublicKeyInfo (SEQUENCE 0x30)
        let spki = try readElement(in: bytes, at: cursor, limit: tbsEnd)
        guard spki.tag == 0x30 else { throw SPKIPinningError.invalidCertificateDER }
        let spkiDER = Data(bytes[spki.fullRange])
        cursor = spki.fullRange.upperBound

        // Optional trailing fields: issuerUniqueID [1], subjectUniqueID [2], extensions [3] (0xA3)
        var isCA = false
        while cursor < tbsEnd {
            guard let next = try? readElement(in: bytes, at: cursor, limit: tbsEnd) else {
                break
            }
            if next.tag == 0xA3 {
                isCA = parseBasicConstraintsCA(in: bytes, extensionsWrapperRange: next.contentRange)
            }
            cursor = next.fullRange.upperBound
        }

        return ParsedCertificate(
            spkiDER: spkiDER,
            subjectSummary: subjectSummary,
            notBefore: notBefore,
            notAfter: notAfter,
            isCA: isCA
        )
    }

    private static func readElement(in bytes: [UInt8], at offset: Int, limit: Int) throws -> DERElement {
        guard offset < limit, offset + 1 < limit else {
            throw SPKIPinningError.invalidCertificateDER
        }
        let tag = bytes[offset]
        let lengthByte = bytes[offset + 1]
        var contentStart = offset + 2
        let contentLength: Int

        if (lengthByte & 0x80) == 0 {
            contentLength = Int(lengthByte)
        } else {
            let numOctets = Int(lengthByte & 0x7F)
            // Reject indefinite length (0) and excessively large lengths (> 4 bytes)
            guard numOctets >= 1, numOctets <= 4, contentStart + numOctets <= limit else {
                throw SPKIPinningError.invalidCertificateDER
            }
            var len = 0
            for idx in 0..<numOctets {
                len = (len << 8) | Int(bytes[contentStart + idx])
            }
            contentStart += numOctets
            contentLength = len
        }

        let contentEnd = contentStart + contentLength
        guard contentEnd <= limit, contentStart <= contentEnd else {
            throw SPKIPinningError.invalidCertificateDER
        }
        return DERElement(
            tag: tag,
            fullRange: offset..<contentEnd,
            contentRange: contentStart..<contentEnd
        )
    }

    private static func parseValidity(in bytes: [UInt8], range: Range<Int>) -> (Date?, Date?) {
        guard let first = try? readElement(in: bytes, at: range.lowerBound, limit: range.upperBound),
              let second = try? readElement(in: bytes, at: first.fullRange.upperBound, limit: range.upperBound) else {
            return (nil, nil)
        }
        return (
            parseASN1Time(tag: first.tag, bytes: Array(bytes[first.contentRange])),
            parseASN1Time(tag: second.tag, bytes: Array(bytes[second.contentRange]))
        )
    }

    private static func parseASN1Time(tag: UInt8, bytes: [UInt8]) -> Date? {
        guard let raw = String(bytes: bytes, encoding: .ascii) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        if tag == 0x17 { // UTCTime: YYMMDDHHMMSSZ (RFC 5280: 50-99 => 1950-1999, 00-49 => 2000-2049)
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            if raw.count >= 13, let yy = Int(raw.prefix(2)) {
                let fullYearPrefix = yy >= 50 ? "19" : "20"
                formatter.dateFormat = "yyyyMMddHHmmss'Z'"
                return formatter.date(from: fullYearPrefix + raw)
            }
            return formatter.date(from: raw)
        }
        if tag == 0x18 { // GeneralizedTime: YYYYMMDDHHMMSSZ
            formatter.dateFormat = "yyyyMMddHHmmss'Z'"
            return formatter.date(from: raw)
        }
        return nil
    }

    private static func parseSubjectSummary(in bytes: [UInt8], range: Range<Int>) -> String? {
        var cursor = range.lowerBound
        var commonName: String?
        var orgName: String?

        while cursor < range.upperBound {
            guard let rdnSet = try? readElement(in: bytes, at: cursor, limit: range.upperBound) else {
                break
            }
            cursor = rdnSet.fullRange.upperBound
            guard rdnSet.tag == 0x31 else { continue } // SET

            var atvCursor = rdnSet.contentRange.lowerBound
            while atvCursor < rdnSet.contentRange.upperBound {
                guard let atvSeq = try? readElement(in: bytes, at: atvCursor, limit: rdnSet.contentRange.upperBound) else {
                    break
                }
                atvCursor = atvSeq.fullRange.upperBound
                guard atvSeq.tag == 0x30,
                      let oidElem = try? readElement(in: bytes, at: atvSeq.contentRange.lowerBound, limit: atvSeq.contentRange.upperBound),
                      oidElem.tag == 0x06,
                      let valElem = try? readElement(in: bytes, at: oidElem.fullRange.upperBound, limit: atvSeq.contentRange.upperBound) else {
                    continue
                }
                let oidBytes = Array(bytes[oidElem.contentRange])
                let valString = String(bytes: bytes[valElem.contentRange], encoding: .utf8)
                if oidBytes == commonNameOID, let valString, !valString.isEmpty {
                    commonName = valString
                } else if oidBytes == organizationOID, let valString, !valString.isEmpty {
                    orgName = valString
                }
            }
        }
        return commonName ?? orgName
    }

    private static func parseBasicConstraintsCA(in bytes: [UInt8], extensionsWrapperRange: Range<Int>) -> Bool {
        guard let extSeq = try? readElement(in: bytes, at: extensionsWrapperRange.lowerBound, limit: extensionsWrapperRange.upperBound),
              extSeq.tag == 0x30 else {
            return false
        }
        var cursor = extSeq.contentRange.lowerBound
        while cursor < extSeq.contentRange.upperBound {
            guard let ext = try? readElement(in: bytes, at: cursor, limit: extSeq.contentRange.upperBound) else {
                break
            }
            cursor = ext.fullRange.upperBound
            guard ext.tag == 0x30,
                  let oidElem = try? readElement(in: bytes, at: ext.contentRange.lowerBound, limit: ext.contentRange.upperBound),
                  oidElem.tag == 0x06 else {
                continue
            }
            if Array(bytes[oidElem.contentRange]) != basicConstraintsOID {
                continue
            }
            var innerCursor = oidElem.fullRange.upperBound
            guard var nextElem = try? readElement(in: bytes, at: innerCursor, limit: ext.contentRange.upperBound) else {
                return false
            }
            // Optional critical BOOLEAN (tag 0x01)
            if nextElem.tag == 0x01 {
                innerCursor = nextElem.fullRange.upperBound
                guard let octets = try? readElement(in: bytes, at: innerCursor, limit: ext.contentRange.upperBound) else {
                    return false
                }
                nextElem = octets
            }
            // extnValue OCTET STRING (tag 0x04) containing SEQUENCE { cA BOOLEAN DEFAULT FALSE, ... }
            guard nextElem.tag == 0x04,
                  let bcSeq = try? readElement(in: bytes, at: nextElem.contentRange.lowerBound, limit: nextElem.contentRange.upperBound),
                  bcSeq.tag == 0x30,
                  bcSeq.contentRange.lowerBound < bcSeq.contentRange.upperBound,
                  let caBool = try? readElement(in: bytes, at: bcSeq.contentRange.lowerBound, limit: bcSeq.contentRange.upperBound),
                  caBool.tag == 0x01,
                  let firstByte = bytes[caBool.contentRange].first else {
                return false
            }
            return firstByte != 0x00
        }
        return false
    }
}

/// Pure, deterministic SPKI pinning policy evaluator enforcing anti-MITM invariants:
/// 1. When no pins exist for `host`, defer to system CA trust; if untrusted, reject with
///    ``UntrustedCertificateInfo`` for L2 TOFU user confirmation.
/// 2. When approved pins exist for `host`:
///    - If leaf (`chain[0]`) SPKI matches an approved pin AND leaf is within its validity
///      window, accept directly (TLS `CertificateVerify` proves leaf private key possession).
///    - If only a non-leaf cert (`chain.dropFirst()`) matches an approved pin, cryptographic
///      chain trust (`systemTrustEvaluator`) AND CA `basicConstraints` + validity MUST pass
///      first — forged `[attackerLeaf, victimPinnedCert]` chains are ALWAYS rejected with
///      ``SPKIPinningError/pinMismatch(_:)``.
public enum SPKIPinningEvaluator: Sendable {
    public static func evaluate(
        host: String,
        certificateChainDER: [Data],
        approvedPins: Set<String>,
        now: Date = Date(),
        systemTrustEvaluator: () -> Bool
    ) -> SPKIPinningOutcome {
        guard let leafDER = certificateChainDER.first else {
            return .reject(.emptyCertificateChain(host: host))
        }

        let leafInfo: CertificateInspection
        do {
            leafInfo = try X509SPKIExtractor.inspect(certificateDER: leafDER)
        } catch {
            return .reject(.invalidCertificateDER)
        }

        let normalizedPins = Set(
            approvedPins
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        if !normalizedPins.isEmpty {
            // Exact leaf SPKI match: check leaf validity window and accept.
            if normalizedPins.contains(leafInfo.spkiSHA256) {
                guard isWithinValidityWindow(leafInfo, at: now) else {
                    return .reject(.expiredOrNotYetValid(host: host, spkiSHA256: leafInfo.spkiSHA256))
                }
                return .useCredential
            }

            // Non-leaf match: MUST verify CA basicConstraints + validity for every intermediate up to
            // the matched CA AND full cryptographic trust via systemTrustEvaluator (SecTrustEvaluateWithError).
            var matchedCAValid = false
            var allIntermediatesValidCA = true
            for certDER in certificateChainDER.dropFirst() {
                guard let info = try? X509SPKIExtractor.inspect(certificateDER: certDER),
                      info.isCA,
                      isWithinValidityWindow(info, at: now) else {
                    allIntermediatesValidCA = false
                    break
                }
                if normalizedPins.contains(info.spkiSHA256) {
                    matchedCAValid = allIntermediatesValidCA
                    break
                }
            }

            if matchedCAValid && isWithinValidityWindow(leafInfo, at: now) && systemTrustEvaluator() {
                return .useCredential
            }

            return .reject(
                .pinMismatch(
                    SPKIPinMismatchInfo(
                        host: host,
                        subject: leafInfo.subject,
                        expectedPins: normalizedPins,
                        actualSPKISHA256: leafInfo.spkiSHA256
                    )
                )
            )
        }

        // No pins configured for host: evaluate standard OS trust store.
        if systemTrustEvaluator() {
            return .performDefaultHandling
        }

        return .reject(
            .untrustedCertificate(
                UntrustedCertificateInfo(
                    host: host,
                    subject: leafInfo.subject,
                    spkiSHA256: leafInfo.spkiSHA256,
                    validUntil: leafInfo.notAfter
                )
            )
        )
    }

    private static func isWithinValidityWindow(_ info: CertificateInspection, at now: Date) -> Bool {
        guard let notBefore = info.notBefore, let notAfter = info.notAfter else {
            return false
        }
        return now >= notBefore && now <= notAfter
    }
}

/// `URLSessionDelegate` implementing per-server SPKI SHA-256 pinning and TOFU capture
/// for private-LAN self-signed FDBase deployments.
// safety-audit: NSObject subclass required by URLSessionDelegate; all mutable state is guarded by OSAllocatedUnfairLock.
public final class SPKIPinningDelegate: NSObject, URLSessionDelegate, SPKIPinRegistrarProtocol, @unchecked Sendable {
    private struct State: Sendable {
        var pinsByServerID: [String: Set<String>] = [:]
        var hostByServerID: [String: String] = [:]
        var pinsByHost: [String: Set<String>] = [:]
        var lastErrorByHost: [String: SPKIPinningError] = [:]
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    private let credentialVault: (any CredentialVaultProtocol)?

    public init(credentialVault: (any CredentialVaultProtocol)? = nil) {
        self.credentialVault = credentialVault
        super.init()
    }

    public func registerPins(_ pins: Set<String>, for serverID: String, host: String) async throws {
        let normalizedHost = Self.normalizeHost(host)
        let normalizedPins = Set(
            pins.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        if let credentialVault {
            try await credentialVault.saveSPKIPins(normalizedPins, for: serverID)
        }

        state.withLock { store in
            store.pinsByServerID[serverID] = normalizedPins
            store.hostByServerID[serverID] = normalizedHost
            Self.rebuildHostIndex(&store)
        }
    }

    public func pins(for serverID: String) async throws -> Set<String> {
        let cached = state.withLock { $0.pinsByServerID[serverID] }
        if let cached {
            return cached
        }
        if let credentialVault {
            let persisted = try await credentialVault.readSPKIPins(for: serverID)
            if !persisted.isEmpty {
                state.withLock { store in
                    store.pinsByServerID[serverID] = persisted
                    Self.rebuildHostIndex(&store)
                }
            }
            return persisted
        }
        return []
    }

    public func clearPins(for serverID: String) async throws {
        if let credentialVault {
            try await credentialVault.saveSPKIPins([], for: serverID)
        }
        state.withLock { store in
            store.pinsByServerID.removeValue(forKey: serverID)
            store.hostByServerID.removeValue(forKey: serverID)
            Self.rebuildHostIndex(&store)
        }
    }

    /// Loads persisted SPKI pins for `serverID` from the credential vault into the
    /// synchronous TLS challenge lookup table for `host`.
    public func hydratePinsFromVault(serverID: String, host: String) async throws {
        guard let credentialVault else { return }
        let persisted = try await credentialVault.readSPKIPins(for: serverID)
        let normalizedHost = Self.normalizeHost(host)
        state.withLock { store in
            store.pinsByServerID[serverID] = persisted
            store.hostByServerID[serverID] = normalizedHost
            Self.rebuildHostIndex(&store)
        }
    }

    public func approvedPins(forHost host: String) -> Set<String> {
        let normalized = Self.normalizeHost(host)
        return state.withLock { $0.pinsByHost[normalized] ?? [] }
    }

    /// Atomically retrieves and clears the last TLS rejection recorded for `host`
    /// so `FDBNetworking` can map a cancelled challenge to `FDBAppError.spkiPinMismatch`
    /// or `FDBAppError.tlsError` (TOFU).
    public func consumeLastTLSError(forHost host: String) -> SPKIPinningError? {
        let normalized = Self.normalizeHost(host)
        return state.withLock { $0.lastErrorByHost.removeValue(forKey: normalized) }
    }

    public func peekLastTLSError(forHost host: String) -> SPKIPinningError? {
        let normalized = Self.normalizeHost(host)
        return state.withLock { $0.lastErrorByHost[normalized] }
    }

    public func recordTLSError(_ error: SPKIPinningError, forHost host: String) {
        let normalized = Self.normalizeHost(host)
        state.withLock { $0.lastErrorByHost[normalized] = error }
    }

    // MARK: - URLSessionDelegate

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = Self.normalizeHost(challenge.protectionSpace.host)
        let approved = approvedPins(forHost: host)
        let chainDER = Self.extractCertificateChainDER(from: serverTrust)

        let outcome = SPKIPinningEvaluator.evaluate(
            host: host,
            certificateChainDER: chainDER,
            approvedPins: approved,
            systemTrustEvaluator: {
                SecTrustEvaluateWithError(serverTrust, nil)
            }
        )

        switch outcome {
        case .useCredential:
            state.withLock { _ = $0.lastErrorByHost.removeValue(forKey: host) }
            completionHandler(.useCredential, URLCredential(trust: serverTrust))

        case .performDefaultHandling:
            state.withLock { _ = $0.lastErrorByHost.removeValue(forKey: host) }
            completionHandler(.performDefaultHandling, nil)

        case let .reject(pinningError):
            state.withLock { $0.lastErrorByHost[host] = pinningError }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    private static func extractCertificateChainDER(from trust: SecTrust) -> [Data] {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else {
            return []
        }
        return chain.map { SecCertificateCopyData($0) as Data }
    }

    private static func normalizeHost(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func rebuildHostIndex(_ store: inout State) {
        var rebuilt: [String: Set<String>] = [:]
        for (serverID, host) in store.hostByServerID {
            guard !host.isEmpty, let pins = store.pinsByServerID[serverID], !pins.isEmpty else {
                continue
            }
            rebuilt[host, default: []].formUnion(pins)
        }
        store.pinsByHost = rebuilt
    }
}
