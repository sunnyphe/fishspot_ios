# 构建产物

未签名 IPA 由 GitHub Actions 在 macOS 运行器上构建（`CODE_SIGNING_ALLOWED=NO`），
不进版本库（体积大且二进制不适合入库）。

- 下载：仓库 Actions → 最近一次 `Build unsigned IPA` → artifact
  `Fishspot-iOS-v1.0.0-unsigned`，或 Releases 中同名标签附件。
- 本地构建产物可放这里，文件名格式：`Fishspot-iOS-v<版本>-unsigned.ipa`。
