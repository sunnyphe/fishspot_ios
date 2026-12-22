import Foundation
import LocalAuthentication

enum BiometricError: LocalizedError {
    case unavailable(String)
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let m): return m
        case .cancelled: return "已取消验证"
        case .failed(let m): return m
        }
    }
}

/// 面容 ID / 触控 ID 封装。只做「设备是否可用」与「弹系统验证」，不碰登录态。
enum BiometricAuth {
    /// 设备型号标识（如 iPhone8,1 / iPhone15,2）。实体 Home 键机型只有指纹，
    /// 全面屏面容机型只有面容，按型号决定了界面文案与图标。
    static var deviceIdentifier: String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        return mirror.children.reduce("") { identifier, element in
            guard let value = element.value as? Int8, value != 0 else { return identifier }
            return identifier + String(UnicodeScalar(UInt8(value)))
        }
    }

    /// 带实体 Home 键（触控 ID）的 iPhone / iPad 型号（仅在系统未返回生物识别类型时兜底）
    private static let homeButtonModels: Set<String> = [
        "iPhone8,1", "iPhone8,2", "iPhone8,4",   // 6s / 6s Plus / SE(1)
        "iPhone9,1", "iPhone9,2", "iPhone9,3", "iPhone9,4", // 7 / 7 Plus
        "iPhone10,1", "iPhone10,2", "iPhone10,4", "iPhone10,5", // 8 / 8 Plus
        "iPhone12,8", "iPhone14,6", // SE(2) / SE(3)
        "iPad6,3", "iPad6,4", "iPad6,7", "iPad6,8", // iPad Pro 9.7 / 12.9 1代
        "iPad6,11", "iPad6,12", "iPad7,1", "iPad7,2", "iPad7,3", "iPad7,4",
        "iPad7,5", "iPad7,6", "iPad7,11", "iPad7,12",
        "iPad11,1", "iPad11,2", "iPad11,3", "iPad11,4", "iPad11,6", "iPad11,7",
        "iPad12,1", "iPad12,2", "iPad13,1", "iPad13,2", "iPad13,17",
        "iPad13,18", "iPad13,19", "iPad14,1", "iPad14,2",
        "iPad14,8", "iPad14,9", "iPad14,10", "iPad14,11", // iPad Air M2
        "iPad16,1", "iPad16,2" // iPad mini 7
    ]

    static var isTouchIDDevice: Bool {
        // 优先问系统实际硬件类型（不触发验证弹窗），避免新型号未收录时误判
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        if ctx.biometryType == .touchID { return true }
        if ctx.biometryType == .faceID { return false }
        return homeButtonModels.contains(deviceIdentifier)
    }

    static var isFaceIDDevice: Bool { !isTouchIDDevice }

    /// 登录方式名称：面容登录 / 指纹登录
    static var loginMethodName: String { isTouchIDDevice ? "指纹登录" : "面容登录" }

    /// 系统生物识别名称：面容 ID / 触控 ID
    static var biometryName: String {
        if isTouchIDDevice { return "触控 ID" }
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        switch ctx.biometryType {
        case .faceID: return "面容 ID"
        case .touchID: return "触控 ID"
        default: return "面容 ID"
        }
    }

    /// 当前设备可用的登录方式对应的 SF Symbol
    static var loginMethodIcon: String { isTouchIDDevice ? "touchid" : "faceid" }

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
