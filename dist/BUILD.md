# 构建记录

| 版本 | 构建 | 产物 | 大小 | SHA-256 | Workflow |
| --- | --- | --- | --- | --- | --- |
| v1.0.1 | 2 | `Fishspot-iOS-v1.0.1-unsigned.ipa` | 1208839 B | `0dbbd7a9d7aa72c5737c96f19810e37c6b23385fd86f822bb045effaba913ff5` | run 47498801899 |
| v1.0.0 | 1 | `Fishspot-iOS-v1.0.0-unsigned.ipa` | 1198701 B | `e68d630080e87e0297fedb9dd82d326bcb4b7359c33041dd2bc9a72068b8378b` | run 47492848744 |

- 构建环境：GitHub Actions `macos-15`，Xcode 16，`xcodebuild archive`
- 签名：`CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO`、`CODE_SIGN_IDENTITY=""`
- 校验：IPA 内无 `_CodeSignature`，`codesign -dv` 无 `Authority=Apple`
- 包内版本：v1.0.1 为 `1.0.1 (4)`，v1.0.0 为 `1.0.0 (1)`；最低系统 iOS 16.0
