import Testing
import ToneUI

@Suite("ToneUI Generated Tokens Contract")
struct ToneUITokensTests {
    @Test("Generated ToneTokens matches Tone UI v1.3 TN-BRAND-111 invariants")
    func verifiesGeneratedTokens() {
        #expect(ToneUISystem.specVersion == "1.3.0")
        #expect(ToneUISystem.brandCode == "TN-BRAND-111")
        #expect(ToneTokens.Typography.xs.size >= 12.0)
        #expect(ToneTokens.TouchTargets.iosMinPt >= 44.0)
        #expect(ToneTokens.Radii.lg == 16.0)
        #expect(ToneTokens.Motion.snappy.settleMs <= 250)
    }
}
