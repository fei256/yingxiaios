# iOS 打包

- 日常修改后只说“打包”或“出个真机测试包”时，在包含本次修改的分支手动运行 `Build iOS IPA`，显式选择 `ipa_mode=device`。要求正式交付或归档时选择 `archive`。用户明确指定模式时按指定值执行。
- `checks` 保持默认的 `auto`：`device` 只打包、跳过模拟器回归，`archive` 执行全部检查。修改涉及界面交互、播放或 iOS 16.1 兼容，或用户要求完整测试时，选择 `checks=full`。交付 `device` 包时说明本次没有运行模拟器回归。
- 交付时核对 Actions 运行的提交与拟交付的提交一致，并核对附件中 `ipa-delivery.json` 的 `source_commit`、`build_mode`、构建号和 IPA 的 SHA-256。

# 分支选择

- 默认在当前开发分支 `codex/aether-only-ios16.1` 上提交，保持编译缓存连续。
- 满足任一条件时，从开发分支切出新分支 `codex/<主题>`：
  - 试验性改动，可能整体放弃；
  - 预计跨多个模块或改动大量 Swift 文件，需要单独审查后再合并；
  - 开发分支已被其他 worktree 占用并有未完成的改动（先运行 `git worktree list` 和 `git status` 检查）。
- 开新分支时告诉用户：第一次打包是冷构建，约 30–40 分钟。
- 新分支完成后合并回开发分支并删除，不长期保留。
