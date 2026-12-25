import FDBCore
import Foundation
import LocalAuthentication

/// Face ID / Touch ID / Optic ID local authentication helper using `LAContext`
/// (`LAPolicy.deviceOwnerAuthentication`), with graceful fallback when a device
/// has no passcode or biometric hardware configured.
public struct BiometricAuthHelper: BiometricAuthProtocol, Sendable {
    private let allowFallbackWhenPasscodeNotSet: Bool

    public init(allowFallbackWhenPasscodeNotSet: Bool = true) {
        self.allowFallbackWhenPasscodeNotSet = allowFallbackWhenPasscodeNotSet
    }

    public func capability() async -> BiometricCapability {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        return Self.mapBiometryType(context.biometryType)
    }

    public func authenticate(reason: String) async throws -> Bool {
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            if let nsError = policyError, Self.isNoPasscodeOrUnavailableError(nsError) {
                return allowFallbackWhenPasscodeNotSet
            }
            return false
        }

        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .systemCancel, .appCancel:
                return false
            case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled:
                return allowFallbackWhenPasscodeNotSet
            default:
                return false
            }
        }
    }

    public static func mapBiometryType(_ type: LABiometryType) -> BiometricCapability {
        switch type {
        case .faceID:
            return .faceID
        case .touchID:
            return .touchID
        case .opticID:
            return .opticID
        case .none:
            return .none
        @unknown default:
            return .none
        }
    }

    private static func isNoPasscodeOrUnavailableError(_ error: NSError) -> Bool {
        guard error.domain == LAError.errorDomain,
              let code = LAError.Code(rawValue: error.code) else {
            return false
        }
        switch code {
        case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled:
            return true
        default:
            return false
        }
    }
}
