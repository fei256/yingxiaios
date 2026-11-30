# iOS 打包

- 日常修改后只说“打包”或“出个真机测试包”时，在包含本次修改的分支手动运行 `Build iOS IPA`，显式选择 `ipa_mode=device`。要求正式交付或归档时选择 `archive`。用户明确指定模式时按指定值执行。
- 交付时核对 Actions 运行的提交与拟交付的提交一致，并核对附件中 `ipa-delivery.json` 的 `source_commit`、`build_mode`、构建号和 IPA 的 SHA-256。
