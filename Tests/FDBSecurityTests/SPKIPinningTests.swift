import CryptoKit
import FDBCore
import FDBSecurity
import Foundation
import Testing

@Suite("SPKI Pinning & X.509 DER Parser")
struct SPKIPinningTests {
    // Minimal deterministic DER builder for X.509 v3 test fixtures
    private static func derTLV(tag: UInt8, content: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [tag]
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(0x81)
            out.append(UInt8(len))
        } else {
            out.append(0x82)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(contentsOf: content)
        return out
    }

    private static func makeSyntheticCertDER(
        commonName: String,
        spkiKeyBytes: [UInt8],
        notBeforeUTC: String = "250101000000Z",
        notAfterUTC: String = "350101000000Z",
        isCA: Bool = false
    ) -> (certDER: Data, spkiDER: Data) {
        // version [0] EXPLICIT INTEGER v3 (2)
        let version = derTLV(tag: 0xA0, content: derTLV(tag: 0x02, content: [0x02]))
        // serialNumber INTEGER 1
        let serial = derTLV(tag: 0x02, content: [0x01])
        // signature AlgorithmIdentifier SEQUENCE { OID 1.2.840.10045.4.3.2 (ecdsa-with-SHA256) }
        let sigAlg = derTLV(tag: 0x30, content: derTLV(tag: 0x06, content: [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        // Name SEQUENCE { SET { SEQUENCE { OID 2.5.4.3 (CN), UTF8String } } }
        let cnAtv = derTLV(
            tag: 0x30,
            content: derTLV(tag: 0x06, content: [0x55, 0x04, 0x03])
                + derTLV(tag: 0x0C, content: Array(commonName.utf8))
        )
        let nameSeq = derTLV(tag: 0x30, content: derTLV(tag: 0x31, content: cnAtv))
        // Validity SEQUENCE { UTCTime, UTCTime }
        let validity = derTLV(
            tag: 0x30,
            content: derTLV(tag: 0x17, content: Array(notBeforeUTC.utf8))
                + derTLV(tag: 0x17, content: Array(notAfterUTC.utf8))
        )
        // SubjectPublicKeyInfo SEQUENCE { AlgorithmIdentifier, BIT STRING }
        let keyAlg = derTLV(tag: 0x30, content: derTLV(tag: 0x06, content: [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]))
        let pubKeyBitString = derTLV(tag: 0x03, content: [0x00] + spkiKeyBytes)
        let spkiBytes = derTLV(tag: 0x30, content: keyAlg + pubKeyBitString)

        // Extensions [3] EXPLICIT SEQUENCE { Extension(basicConstraints) }
        let bcValue = derTLV(tag: 0x30, content: isCA ? derTLV(tag: 0x01, content: [0xFF]) : [])
        let bcExt = derTLV(
            tag: 0x30,
            content: derTLV(tag: 0x06, content: [0x55, 0x1D, 0x13])
                + derTLV(tag: 0x01, content: [0xFF]) // critical = true
                + derTLV(tag: 0x04, content: bcValue)
        )
        let extensions = derTLV(tag: 0xA3, content: derTLV(tag: 0x30, content: bcExt))

        let tbs = derTLV(
            tag: 0x30,
            content: version + serial + sigAlg + nameSeq + validity + nameSeq + spkiBytes + extensions
        )
        let signatureValue = derTLV(tag: 0x03, content: [0x00, 0xDE, 0xAD, 0xBE, 0xEF])
        let cert = derTLV(tag: 0x30, content: tbs + sigAlg + signatureValue)
        return (Data(cert), Data(spkiBytes))
    }

    @Test("DER parser extracts exact SPKI TLV bytes and computes canonical sha256/ pin")
    func derParserExtractsExactSPKI() throws {
        let (certDER, expectedSPKI) = Self.makeSyntheticCertDER(
            commonName: "fdbase.corp.local",
            spkiKeyBytes: Array(repeating: 0x42, count: 65),
            isCA: false
        )

        let extracted = try X509SPKIExtractor.extractSPKIDERBytes(fromCertificateDER: certDER)
        #expect(extracted == expectedSPKI)

        let expectedHash = "sha256/" + Data(SHA256.hash(data: expectedSPKI)).base64EncodedString()
        let computedPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: certDER)
        #expect(computedPin == expectedHash)
        #expect(X509SPKIExtractor.isValidSPKIPin(computedPin))

        let inspection = try X509SPKIExtractor.inspect(certificateDER: certDER)
        #expect(inspection.subject == "fdbase.corp.local")
        #expect(inspection.spkiSHA256 == expectedHash)
        #expect(inspection.isCA == false)
        #expect(inspection.notBefore != nil)
        #expect(inspection.notAfter != nil)
    }

    @Test("Accepts valid pinned leaf directly even when OS trust store rejects self-signed cert")
    func acceptsPinnedLeafWithinValidityWindow() throws {
        let (leafDER, _) = Self.makeSyntheticCertDER(
            commonName: "lan.fdbase.local",
            spkiKeyBytes: Array(repeating: 0x11, count: 65)
        )
        let leafPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: leafDER)
        let now = Date(timeIntervalSince1970: 1_800_000_000) // ~2027

        let outcome = SPKIPinningEvaluator.evaluate(
            host: "lan.fdbase.local",
            certificateChainDER: [leafDER],
            approvedPins: [leafPin],
            now: now,
            systemTrustEvaluator: { false }
        )
        #expect(outcome == .useCredential)
    }

    @Test("Rejects expired pinned leaf certificate")
    func rejectsExpiredPinnedLeaf() throws {
        let (expiredDER, _) = Self.makeSyntheticCertDER(
            commonName: "expired.fdbase.local",
            spkiKeyBytes: Array(repeating: 0x22, count: 65),
            notBeforeUTC: "200101000000Z",
            notAfterUTC: "220101000000Z"
        )
        let leafPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: expiredDER)
        let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027

        let outcome = SPKIPinningEvaluator.evaluate(
            host: "expired.fdbase.local",
            certificateChainDER: [expiredDER],
            approvedPins: [leafPin],
            now: now,
            systemTrustEvaluator: { false }
        )
        #expect(outcome == .reject(.expiredOrNotYetValid(host: "expired.fdbase.local", spkiSHA256: leafPin)))
    }

    @Test("Fail-closed: rejects pinned leaf certificate with malformed/unparseable ASN.1 validity dates")
    func rejectsMalformedValidityDatesFailClosed() throws {
        let (malformedValidityDER, _) = Self.makeSyntheticCertDER(
            commonName: "malformed-date.fdbase.local",
            spkiKeyBytes: Array(repeating: 0x33, count: 65),
            notBeforeUTC: "NOT_A_VALID_DATE",
            notAfterUTC: "ALSO_INVALID"
        )
        let leafPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: malformedValidityDER)
        let inspection = try X509SPKIExtractor.inspect(certificateDER: malformedValidityDER)
        #expect(inspection.notBefore == nil)
        #expect(inspection.notAfter == nil)

        let outcome = SPKIPinningEvaluator.evaluate(
            host: "malformed-date.fdbase.local",
            certificateChainDER: [malformedValidityDER],
            approvedPins: [leafPin],
            now: Date(timeIntervalSince1970: 1_800_000_000),
            systemTrustEvaluator: { false }
        )
        #expect(outcome == .reject(.expiredOrNotYetValid(host: "malformed-date.fdbase.local", spkiSHA256: leafPin)))
    }

    @Test("CRITICAL ANTI-MITM: Rejects forged [attackerLeaf, victimPinnedLeafCert] chain")
    func rejectsForgedChainWithNonCAPinnedCert() throws {
        let (attackerLeaf, _) = Self.makeSyntheticCertDER(
            commonName: "attacker.evil",
            spkiKeyBytes: Array(repeating: 0xAA, count: 65),
            isCA: false
        )
        let (victimLeaf, _) = Self.makeSyntheticCertDER(
            commonName: "victim.corp.local",
            spkiKeyBytes: Array(repeating: 0xBB, count: 65),
            isCA: false
        )
        let victimPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: victimLeaf)
        let attackerPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: attackerLeaf)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Even if systemTrustEvaluator returned true, a non-CA cert in position 1 cannot vouch for attackerLeaf!
        let outcome = SPKIPinningEvaluator.evaluate(
            host: "victim.corp.local",
            certificateChainDER: [attackerLeaf, victimLeaf],
            approvedPins: [victimPin],
            now: now,
            systemTrustEvaluator: { true }
        )
        #expect(
            outcome == .reject(
                .pinMismatch(
                    SPKIPinMismatchInfo(
                        host: "victim.corp.local",
                        subject: "attacker.evil",
                        expectedPins: [victimPin],
                        actualSPKISHA256: attackerPin
                    )
                )
            )
        )
    }

    @Test("CRITICAL ANTI-MITM: Rejects forged [attackerLeaf, victimPinnedCA] when SecTrust fails")
    func rejectsForgedChainWithPinnedCAWhenTrustFails() throws {
        let (attackerLeaf, _) = Self.makeSyntheticCertDER(
            commonName: "attacker.evil",
            spkiKeyBytes: Array(repeating: 0xCC, count: 65),
            isCA: false
        )
        let (pinnedCA, _) = Self.makeSyntheticCertDER(
            commonName: "Corp Internal Root CA",
            spkiKeyBytes: Array(repeating: 0xDD, count: 65),
            isCA: true
        )
        let caPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: pinnedCA)
        let attackerPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: attackerLeaf)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let rejected = SPKIPinningEvaluator.evaluate(
            host: "victim.corp.local",
            certificateChainDER: [attackerLeaf, pinnedCA],
            approvedPins: [caPin],
            now: now,
            systemTrustEvaluator: { false }
        )
        #expect(
            rejected == .reject(
                .pinMismatch(
                    SPKIPinMismatchInfo(
                        host: "victim.corp.local",
                        subject: "attacker.evil",
                        expectedPins: [caPin],
                        actualSPKISHA256: attackerPin
                    )
                )
            )
        )

        // When SecTrust DOES cryptographically verify the chain + CA basicConstraints is true, accept!
        let accepted = SPKIPinningEvaluator.evaluate(
            host: "victim.corp.local",
            certificateChainDER: [attackerLeaf, pinnedCA],
            approvedPins: [caPin],
            now: now,
            systemTrustEvaluator: { true }
        )
        #expect(accepted == .useCredential)
    }

    @Test("Unpinned untrusted certificate produces UntrustedCertificateInfo for TOFU prompt")
    func unpinnedUntrustedCertProducesTOFUInfo() throws {
        let (selfSigned, _) = Self.makeSyntheticCertDER(
            commonName: "selfsigned.local",
            spkiKeyBytes: Array(repeating: 0x77, count: 65)
        )
        let expectedPin = try X509SPKIExtractor.computeSPKISHA256Pin(fromCertificateDER: selfSigned)

        let outcome = SPKIPinningEvaluator.evaluate(
            host: "selfsigned.local",
            certificateChainDER: [selfSigned],
            approvedPins: [],
            systemTrustEvaluator: { false }
        )

        if case let .reject(.untrustedCertificate(info)) = outcome {
            #expect(info.host == "selfsigned.local")
            #expect(info.subject == "selfsigned.local")
            #expect(info.spkiSHA256 == expectedPin)
        } else {
            Issue.record("Expected untrustedCertificate rejection, got \(outcome)")
        }

        // System-trusted unpinned cert uses default handling
        let trustedOutcome = SPKIPinningEvaluator.evaluate(
            host: "public.fdbase.io",
            certificateChainDER: [selfSigned],
            approvedPins: [],
            systemTrustEvaluator: { true }
        )
        #expect(trustedOutcome == .performDefaultHandling)
    }

    @Test("SPKIPinningDelegate registers, hydrates, clears pins and records TLS rejections")
    func delegateRegistrarRoundTrip() async throws {
        let vault = KeychainStore(backend: InMemoryKeychainBackend())
        let delegate = SPKIPinningDelegate(credentialVault: vault)
        let pin = "sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

        try await delegate.registerPins([pin], for: "srv-1", host: "LAN.FDBASE.LOCAL")
        #expect(try await delegate.pins(for: "srv-1") == [pin])
        #expect(delegate.approvedPins(forHost: "lan.fdbase.local") == [pin])
        #expect(try await vault.readSPKIPins(for: "srv-1") == [pin])

        // Fresh delegate hydrates pins cleanly from KeychainStore
        let restored = SPKIPinningDelegate(credentialVault: vault)
        try await restored.hydratePinsFromVault(serverID: "srv-1", host: "lan.fdbase.local")
        #expect(restored.approvedPins(forHost: "lan.fdbase.local") == [pin])

        let err = SPKIPinningError.untrustedCertificate(
            UntrustedCertificateInfo(host: "lan.fdbase.local", subject: "CN=lan", spkiSHA256: pin)
        )
        restored.recordTLSError(err, forHost: "lan.fdbase.local")
        #expect(restored.consumeLastTLSError(forHost: "lan.fdbase.local") == err)
        #expect(restored.consumeLastTLSError(forHost: "lan.fdbase.local") == nil)

        try await restored.clearPins(for: "srv-1")
        #expect(restored.approvedPins(forHost: "lan.fdbase.local").isEmpty)
    }
}
