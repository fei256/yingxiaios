# iOS 打包

- 日常修改后只说“打包”或“出个真机测试包”时，在包含本次修改的分支手动运行 `Build iOS IPA`，显式选择 `ipa_mode=device`。要求正式交付或归档时选择 `archive`。用户明确指定模式时按指定值执行。
- `checks` 保持默认的 `auto`：`device` 只打包、跳过模拟器回归，`archive` 执行全部检查。修改涉及界面交互、播放或 iOS 16.1 兼容，或用户要求完整测试时，选择 `checks=full`。交付 `device` 包时说明本次没有运行模拟器回归。
- 交付时核对 Actions 运行的提交与拟交付的提交一致，并核对附件中 `ipa-delivery.json` 的 `source_commit`、`build_mode`、构建号和 IPA 的 SHA-256。
