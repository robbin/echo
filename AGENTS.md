# AGENTS.md

Echo 是开源、极简的 macOS 原生菜单栏语音输入工具。
核心路径：全局热键 → 采集与实时转写 → 保存原文 → 可选润色 → 安全粘贴或复制。

## 产品边界

- 只服务单一 macOS 桌面重工作流与知识工作者，聚焦高频短句指挥 AI、长段连续口述写作与整理、中文口述直出地道英文（详见 `docs/philosophy.md`）。
- 不做移动端或跨平台客户端，不做系统输入法（IME），不替换用户原有键盘。
- 坚决不霸占单键 `Fn`，不做复杂浮窗、多模式输入法或情感分析。
- 不引入本地重型 ASR/LLM 守护进程或可能串话的结果缓存。
- 本开源仓库不内置账号、计费、默认 API Key 或云端中转服务，全部由用户在本地自行配置。

## 文档职责

| 文件 | 主责 |
| --- | --- |
| `README.md` / `README.zh-CN.md` | 面向新用户的双语上手安装、自签名、配置示例、CLI 联调与 CI 入口 |
| `docs/philosophy.md` | 产品设计哲学、移动端与桌面端工作环境区分、知识工作者核心场景与产品取舍 |
| `docs/echo-vs-typeless.md` | 与 Electron 语音输入工具（Typeless）的架构、资源占用与适用场景对比 |
| `docs/echo-vs-wechat-doubao.md` | 与微信输入法、豆包输入法的产品定位、隐私边界、可控性与适用场景对比 |
| `docs/design.md` | 模块边界、协议、时序、容错、参数与设计依据 |
| `TODO.md` | 里程碑、当前版本进度与待验证的真机场景 |
| `config.example.json` | 可解码的示例配置与默认值，凭据留空 |
| `vocab.example.txt` | 公开词条、误听映射与格式示例 |

改动归入对应主文档；涉及用户操作时同步 README，涉及配置或词表时同步模板。
协议、参数、Prompt 或架构变更同步设计文档。不要在本文件重复易变的实现细节。

## 十条硬红线

1. 应用纯 Swift，使用 SwiftPM 和命令行打包。零第三方依赖，不建 Xcode 工程，纯 CommandLineTools 可完整编译测试。
2. `EchoCore` 只依赖 Foundation，不引入 AppKit、Carbon、AVFoundation 或 CoreAudio。可测试的业务状态与算法留在核心库，平台资源生命周期由 `EchoApp` 管理。
3. 全局热键使用 Carbon `RegisterEventHotKey`，不劫持单键 `Fn`，不申请输入监控；浮窗使用非激活 `NSPanel`，不抢焦点。
4. 本地 WAV 保序增量写入 `recordings/pending/`，不等待网络。只有无告警且已完成的录音才转入顶层配额，清理不得进入 pending。
5. ASR 原文成功落盘后才允许润色。历史写入须加跨进程锁并重读合并；失败必须报告，取消或迟到的重试不得覆盖成功稿。
6. 会话资源有明确所有者，旧任务不得修改新会话。所有出口清理 tap 和临时热键，恢复静音。
7. 测试、CLI 调试和评测用临时 `ECHO_CONFIG_DIR`，不得触碰真实 `~/.config/echo/`。回放默认隔离，只有显式 `--save-history` 才写目标历史；评测禁止读取目录外的样本。
8. 不抓取屏幕或编辑器正文，不读剪贴板历史，不跨应用注入最近历史。写剪贴板和发粘贴键前复核应用 PID。不得记录或打印密钥、URL 凭据及查询参数、敏感错误正文。
9. 交付前必须通过下列验证；不要跳过失败项、删错误分支或用无断言测试凑覆盖率。
10. 覆盖 `/Applications/Echo.app`、运行 `scripts/install.sh` / `scripts/sync-config.sh` 或修改远程配置须逐项获得明确授权。普通改动不替换运行中的 App。

## 开发与验证

- `Sources/EchoCLI/` 用于命令行联调；`Tests/EchoCoreTests/` 为离线 Swift 测试可执行体。
- 开发中可用 `swift run echo-tests` 快速回归。网络和并发场景优先使用替身与可控事件。
- 真机与联网验收须另行确认。私人录音、词表、历史、评测报告和主机地址不入库。
- 运行时目录权限 `0700`，配置、历史与录音文件权限 `0600`。

交付前在仓库根目录依次执行：

```bash
for script in scripts/install.sh scripts/build-app.sh scripts/test-coverage.sh scripts/sync-config.sh; do
  bash -n "$script" || exit 1
done
python3 -m unittest Tests/test_architecture.py
python3 -m unittest Tests/test_scripts.py
./scripts/test-coverage.sh
python3 -m unittest Tests/test_benchmark_samples.py
swift build --product echo-cli
python3 -m unittest Tests/test_cli.py
./scripts/build-app.sh
```

最后检查 `git diff --check`、差异和未跟踪文件。发布包只生成在当前工作区的 `build/Echo.app`。
