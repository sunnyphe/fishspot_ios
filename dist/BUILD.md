# 构建记录

| 版本 | 构建 | 产物 | 大小 | SHA-256 | Workflow |
| --- | --- | --- | --- | --- | --- |
| v1.0.0 | 1 | `Fishspot-iOS-v1.0.0-unsigned.ipa` | 1198701 B | `e68d630080e87e0297fedb9dd82d326bcb4b7359c33041dd2bc9a72068b8378b` | run 47492848744 |

- 构建环境：GitHub Actions `macos-15`，Xcode 16，`xcodebuild archive`
- 签名：`CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO`、`CODE_SIGN_IDENTITY=""`
- 校验：IPA 内无 `_CodeSignature`，`codesign -dv` 无 `Authority=Apple`
- 包内版本：`CFBundleShortVersionString = 1.0.0`、`CFBundleVersion = 1`、最低系统 iOS 16.0
