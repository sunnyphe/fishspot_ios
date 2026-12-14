import Foundation
import LocalAuthentication

enum BiometricError: LocalizedError {
    case unavailable(String)
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let m): return m
        case .cancelled: return "已取消面容验证"
        case .failed(let m): return m
        }
    }
}

/// 面容 ID / 触控 ID 封装。只做「设备是否可用」与「弹系统验证」，不碰登录态。
enum BiometricAuth {
    static var biometryName: String {
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        switch ctx.biometryType {
        case .faceID: return "面容 ID"
        case .touchID: return "触控 ID"
        default: return "生物识别"
        }
    }

    static var isAvailable: Bool {
        let ctx = LAContext()
        var err: NSError?
        return ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    static func authenticate(reason: String) async throws {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            throw BiometricError.unavailable("当前设备不支持\(biometryName)或尚未设置，请先在系统设置中开启")
        }
        let name = biometryName
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { ok, error in
                if ok {
                    cont.resume()
                    return
                }
                if let ns = error as NSError?,
                   ns.code == LAError.userCancel.rawValue
                    || ns.code == LAError.appCancel.rawValue
                    || ns.code == LAError.systemCancel.rawValue {
                    cont.resume(throwing: BiometricError.cancelled)
                } else {
                    cont.resume(throwing: BiometricError.failed("\(name)验证失败，请重试"))
                }
            }
        }
    }
}
