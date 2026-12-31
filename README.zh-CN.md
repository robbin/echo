# Echo

[![CI](https://github.com/robbin/echo/actions/workflows/ci.yml/badge.svg)](https://github.com/robbin/echo/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/robbin/echo)](https://github.com/robbin/echo/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000.svg)
![Swift 6 · Zero Dependencies](https://img.shields.io/badge/Swift-6%20%C2%B7%200%20deps-F05138.svg)

[English](README.md) | 简体中文

Echo 是一款极简的 macOS 原生菜单栏语音转文字工具，使用纯 Swift 编写，零第三方依赖，不需要安装庞大的 Xcode，也不依赖常驻本地的 AI 守护进程。

按下快捷键即刻开麦，实时流式识别语音、自动去除口癖与中途改口、结合个人词表纠错，确认输入焦点未切换后直接粘贴上屏。

如果你关心 Echo 的定位与取舍，或正在对比同类桌面语音输入工具，可以先看 [Echo 产品设计哲学](docs/philosophy.md)、[Echo vs Typeless 对比](docs/echo-vs-typeless.md) 与 [Echo vs 微信输入法 / 豆包输入法对比](docs/echo-vs-wechat-doubao.md)。

## 界面预览

| 录音浮窗胶囊（非激活，不抢焦点） | 菜单栏控制与状态 |
| :---: | :---: |
| <img src="docs/images/recording-capsule.png" alt="Echo 录音浮窗胶囊" width="275" /> | <img src="docs/images/menu-bar.png" alt="Echo 录音中菜单栏下拉界面" width="320" /> |
| <img src="docs/images/recording-capsule-en.png" alt="Echo 英文直译录音浮窗胶囊" width="304" /> | <img src="docs/images/menu-bar-en.png" alt="Echo 菜单栏英文直译入口" width="320" /> |

## 核心特点

- 纯 Swift 原生轻量：直接基于 AppKit、Foundation、AVAudioEngine 与 Carbon 构建，零外部包依赖，内存与电量开销极低。
- 两种录音手势：默认用 `Option+Space` 或 `Option+E`。长段口述可以短按开始、再按结束；一两句短指令可以按住说话，松手即停。
- 中文口述，直接输出英文：按 `Option+Shift+Space` 或 `Option+Shift+E` 开始英文直译。Echo 保留识别原文，直接生成英文，不先生成中文整理稿。通常每段调用一次 LLM；检测到疑似上文重复时，仅对异常段重试一次。
- 不抢焦点、保护剪贴板：非激活浮窗胶囊展示实时声波与处理进度。自动粘贴前复核前台应用 PID，临时写入和恢复仅在本机生效。Echo 会标记临时内容，但第三方剪贴板管理器可能仍会保存它。
- 长口述不丢稿：录音同步增量写入本地 WAV，识别原文先原子落盘再整理或翻译；支持十几分钟连续口述（服务端自动切句 + 断线重连）。默认在原文达到 1800 字时自动分段并发处理，合并时保留列表衔接和英文词间空格。录音或处理时可在菜单或胶囊中取消；临时热键注册成功时也可按 `Esc`。
- 双层个人词表：`vocab.txt` 为 ASR 提供即时热词或声学上下文，也为 LLM 提供纠错参考，支持专词与 `错词 -> 正确词` 映射。
- 模型与配置完全可控：自带 API Key 直连阿里云百炼实时 ASR 与任意 OpenAI 兼容 LLM（Ollama Cloud、DeepSeek 官网、百炼等），快捷键、录音静音、留底数量均可自定义。
- 本地存储与隐私：不抓取屏幕或编辑器正文，不读取剪贴板历史，不收集任何账号或遥测数据；配置、历史与录音全部保存在 `~/.config/echo/`（目录权限 `0700`，文件权限 `0600`）。

## 系统要求

- macOS 14.0（Sonoma）及以上
- 带 Swift 6 工具链的 Apple Command Line Tools，无需安装完整 Xcode。四个 SwiftPM target 均使用 Swift 6 语言模式。
- 离线脚本与测试需要 Python 3.9+。可使用符合版本要求的 `/usr/bin/python3` 或 Homebrew Python 3.9+，用 `python3 --version` 检查。
- 一个阿里云百炼 API Key（需有权使用所选流式识别模型，新装默认 `qwen-audio-4-asr-streaming`）
- 可选：一个 OpenAI 兼容 LLM API Key（Ollama Cloud、DeepSeek 官网或百炼，用于中文整理和英文直译；关闭 LLM 后仅可输出 ASR 原文）

## 5 分钟快速上手

### 第一步：安装 Apple Command Line Tools

打开「终端」（Terminal），检查是否已安装 Swift 编译工具链：

```bash
xcode-select -p
```

如果提示未安装，执行下面命令并在弹窗中点击安装：

```bash
xcode-select --install
```

安装完成后可确认 Swift 版本：

```bash
swift --version
```

### 第二步：拉取代码并一键本地安装

Echo 目前仅通过[官方公开仓库](https://github.com/robbin/echo)和[版本 Git tag](https://github.com/robbin/echo/tags) 分发源码，不提供预编译应用或经 Apple 公证的安装包。默认构建使用本地 ad-hoc 签名（`-`），未经 Developer ID 签名或 Apple 公证。本地自签名证书仅用于稳定本机签名身份，减少重复授权。

```bash
git clone https://github.com/robbin/echo.git
cd echo
./scripts/install.sh
```

`./scripts/install.sh` 会自动完成以下四步：

1. 运行离线单元测试确认环境正常（如需跳过可加 `--skip-tests`）
2. 编译 Release 版本并打包成 `build/Echo.app`（自动写入当前 Git 版本号）
3. 将新包复制到目标目录下的临时目录并验证签名，确认目标应用已退出后再原子替换，默认安装到 `/Applications/Echo.app`
4. 自动启动 Echo；加 `--no-launch` 可只安装不启动

更新前请先结束录音，等待整理完成。脚本只向目标路径下正在运行的 Echo 请求正常退出，最多等待约 8 秒。若仍未退出，会中止安装，不会强杀；请手动退出后重试。替换前会再次检查目标，拒绝符号链接、缺少 Echo 可执行文件或应用标识信息不符的旧包。复制、签名验证或原子替换失败时，旧包保留在原处。

可用 `--dest <目录>` 指定安装位置，例如 `./scripts/install.sh --dest "$HOME/Applications" --no-launch`。用 `-h` 或 `--help` 查看参数。

以后代码更新时，只需在仓库目录再次执行：

```bash
git pull && ./scripts/install.sh
```

核验构建产物和默认安装位置的签名（使用 `--dest` 时请替换第二条命令的路径）：

```bash
codesign --verify --deep --strict --verbose=1 build/Echo.app
codesign --verify --deep --strict --verbose=1 /Applications/Echo.app
```

`codesign --verify` 只检查当前制品的签名完整性。确认源码来源请核对官方公开仓库及对应版本 tag。如需回退，检出上一个已知正常的 Git tag，重新构建并安装即可。重装不会改动 `~/.config/echo/` 下已有的配置和历史。

### 第三步：填写 API Key 配置

首次启动 Echo 后，点击顶部菜单栏图标 -> 「打开配置 (config.json)」。如果尚未创建配置，也可以直接从示例模板复制。升级时请保留已有文件，不要用模板覆盖：

```bash
mkdir -p -m 700 ~/.config/echo
cp -n config.example.json ~/.config/echo/config.json
chmod 600 ~/.config/echo/config.json
```

在 `~/.config/echo/config.json` 中填入你的 API Key（也可以留空 `apiKey`，通过环境变量 `DASHSCOPE_API_KEY` 和 `OLLAMA_API_KEY` / `DEEPSEEK_API_KEY` 提供）。完整示例与常见服务商配置见下文「配置说明」。

如果只需要 ASR，请显式设置 `llm.enabled = false`。润色默认开启，未配置 LLM Key 时菜单顶部会提示；需要润色的录音会因润色失败而留在 `recordings/pending/`，即使已回退输出原文，也不会按普通录音配额清理。

仅识别的最小配置示例（在 `asr.apiKey` 中填写百炼 Key，或用环境变量提供）：

```json
{
  "asr": { "provider": "dashscope-inference", "apiKey": "", "apiKeyEnv": "DASHSCOPE_API_KEY" },
  "llm": { "enabled": false }
}
```

成本参考：按作者本人重度使用核算，每月的 API 费用大约在 20 元人民币左右，其中约 90% 是实时 ASR 语音识别的花费，润色调用占比很小；普通用户日常使用的话，每月预计在 10 元人民币以内。

### 第四步：授予权限并开始使用

1. 首次使用时，短按 `Option+Space` 或 `Option+E`，在 macOS 的「麦克风」权限提示中点击允许。
2. 如需识别完成后自动粘贴上屏，点击菜单栏里的「开启辅助功能权限」，在「系统设置 -> 隐私与安全性 -> 辅助功能」中勾选 Echo。未开启辅助功能权限时，Echo 仍可正常识别并自动复制到剪贴板，手动按 `Cmd+V` 粘贴即可。
3. 默认开启混合模式。短按一下，松手后继续录音，说完再按任一录音热键结束。也可以按住说话，长按满 400 毫秒后松手即停。如果此时录音还在启动，松手会取消本次启动。
4. 只想点按开关？空闲时在菜单中取消勾选「长按热键松手即停（短按仍为开关）」。设置会保存，重启后仍然有效。

自动粘贴前，若系统明确报告当前焦点是密码输入框，Echo 会跳过粘贴，不写入剪贴板。录音和转写照常进行，结果保留在「最近记录」。部分应用不会标明密码框，无法识别时仍按普通输入框处理。

如果无法备份剪贴板，或在发送粘贴键前检测到剪贴板被改写，Echo 会跳过自动粘贴并提示原因。可从「最近记录」手动复制结果。

录音时可点胶囊的取消按钮；菜单标有 `(Esc)` 时也可按 `Esc`。处理时取消不会丢失已保存的原文。录音或整理时从「最近记录」复制，剪贴板仍会更新，提示不会遮住声波或进度。

### 静默自动结束录音

默认连续 60 秒没有检测到说话，Echo 会自动结束录音。开录后一直没说话也适用。最后 10 秒，胶囊显示倒计时，不播放倒计时提示音；继续说话后，倒计时消失并重新计时。混合模式下按住发起键时，静默时限至少为 5 分钟，松手即停的规则不变。

自动结束后只复制，不自动粘贴。只有从起录到输出剪贴板未变，且停录时和输出时能确认同一个前台应用，才会复制结果。中途复制过其他内容、前台应用变化或无法确认时，结果只保存在「最近记录」。没有识别到内容时不碰剪贴板。

在 `config.json` 顶层设置 `"silenceAutoStopSeconds": 0` 可关闭，下次录音生效。旧配置未写此项也默认启用 60 秒。关闭后仍会提示首次无声，并在采集失联或系统即将休眠时保护录音。录音中休眠会停止录音、恢复系统声音并保留本地 WAV，不复制也不粘贴。若停录后处理期间系统休眠，处理成功的结果只保存在「最近记录」，唤醒后不会自动写入剪贴板。

### 中文口述，输出英文

1. 在 `config.json` 中开启 `llm.enabled` 并配置 LLM Key。未就绪时，菜单会显示原因，英文录音不会启动麦克风或 ASR。
2. 单次翻译：按 `Option+Shift+Space` / `Option+Shift+E`，或选择「开始英文直译录音」。看到菜单栏和录音胶囊的 `EN` 后说中文。录音热键的短按和长按规则同上，也可以在菜单选择「结束并翻译」。输出模式在启动时锁定，停录按哪个键都不会改变它。
3. 连续翻译：空闲时勾选「默认输出为英文（重启后恢复中文）」，之后两个默认主热键 `Option+Space` / `Option+E` 都会启动英文直译。取消勾选即恢复中文。此开关只在内存中生效，不写入配置文件。

英文直译不受短句阈值限制。翻译失败时不会把中文当作译文粘贴或复制；已保存的原文可在「最近记录」找回，录音留在 `recordings/pending/`。中文整理失败时仍按 `fallbackToRawOnPolishError` 决定是否输出原文，并明确提示回退。

「最近记录」中，`[EN]` 表示已有英文译稿，`[待翻译]` 和 `[翻译失败]` 表示可从原文重试。「重新翻译并复制」会更新这条英文记录；「翻译为英文并复制」只临时翻译 ASR 原文，不改原记录或 WAV。历史动作只复制，不自动粘贴。

## 创建本地自签名证书（强烈推荐）

默认打包使用临时签名（ad-hoc，`-`）。每次重新编译安装 `Echo.app` 后，macOS 可能会认为应用签名已变，要求重新勾选「麦克风」和「辅助功能」权限。

在钥匙串里创建本地自签名证书，后续构建复用同一签名身份，可减少重复授权：

1. 打开系统自带的「钥匙串访问」（Keychain Access）。
2. 在顶部菜单栏依次点击：「钥匙串访问 -> 证书助理 -> 创建证书…」。
3. 按以下内容填写：
   - 名称：`Echo Dev`（可自定义，记住这个名字）
   - 身份类型：自签名根证书
   - 证书类型：代码签名
4. 点击「创建」，之后一路点「继续」和「完成」。
5. 回到终端，验证证书已可用：

```bash
security find-identity -v -p codesigning
```

看到类似 `"Echo Dev"` 的有效签名身份后，以后安装或更新时带上 `ECHO_SIGN_IDENTITY` 环境变量即可：

```bash
ECHO_SIGN_IDENTITY="Echo Dev" ./scripts/install.sh
```

也可以把它写进 `~/.zshrc`，以后直接跑 `./scripts/install.sh` 就会自动使用该证书：

```bash
export ECHO_SIGN_IDENTITY="Echo Dev"
```

## 配置说明

配置文件位于 `~/.config/echo/config.json`（权限 `0600`），完整默认模板见 [config.example.json](config.example.json)。顶层、`asr`、`llm` 及每个热键对象都可以只填要修改的字段。缺省或 `null` 通常使用默认值；`translateHotkey` 设为 `null` 或 `[]` 会关闭翻译热键，ASR 协议和推理档位按下方兼容规则处理。类型错误仍会报错。

新安装默认请求中文整理 `low`、英文直译 `high`。升级不会自动改写已有配置或开启思考。旧文件没有英文档位时，英文继续沿用基础档位，切换静音重存也不会自动补上 `high`。如果连 `llm` 或所有思考字段都没有，两种模式仍按旧默认关闭思考。

想沿用旧设置，只需保留原文件。想分别调节两种模式，在 `llm` 中明确写入 `reasoningEffort` 和 `translateReasoningEffort`。例如中文用 `"none"`、英文用 `"high"`。思考可能延长等待首字的时间，实际分档和耗时取决于服务端与模型。

### 选择百炼语音识别协议

没有配置文件时，Echo 默认使用 `dashscope-inference` 和 `qwen-audio-4-asr-streaming`。升级不会改写已有文件。`{}`、缺少 `asr`、`asr` 为 `null` 或空对象、只填 Key 或只配 `/asr` 等代理路径，都会继续使用 `dashscope-realtime`。省略 `provider` 或设为 `null` 时，只有路径恰好是 `/api-ws/v1/inference` 才选用 Inference（忽略大小写和末尾斜杠）。

切换时在 `asr` 对象内保留凭据，把 `provider` 设为 `"dashscope-inference"`；要回退则设为 `"dashscope-realtime"`。使用标准服务时，删除原来的 `endpoint` 和 `model`，Echo 会按协议补齐下列配对。显式填写的值不会被替换，空串也不会触发默认值。使用代理时请保留代理地址，明确指定对应的协议和模型。改完可用 `swift run echo-cli doctor` 离线核对。

- Inference：`wss://dashscope.aliyuncs.com/api-ws/v1/inference`，模型 `qwen-audio-4-asr-streaming`。切换到同协议模型（如 `qwen-audio-3.1-asr-flash-streaming`）只需改 `model`。
- Realtime：`wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime`，模型 `qwen3-asr-flash-realtime`。只改 `model` 不会改写地址中的模型参数。

### 常见润色服务端点配置

按需将下列示例中的 `llm` 对象合并到已有配置，保留原有 ASR、热键和其他设置。环境变量须对 Echo 进程可见，从访达启动的应用可能不继承终端的环境变量。

1. Ollama Cloud（默认）

```json
{
  "llm": {
    "enabled": true,
    "baseUrl": "https://ollama.com/v1",
    "model": "deepseek-v4.1-flash",
    "apiKey": "",
    "apiKeyEnv": "OLLAMA_API_KEY",
    "disableThinking": false,
    "reasoningEffort": "low",
    "translateReasoningEffort": "high"
  }
}
```

2. DeepSeek 官网直连

```json
{
  "llm": {
    "enabled": true,
    "baseUrl": "https://api.deepseek.com",
    "model": "deepseek-flash",
    "apiKey": "",
    "apiKeyEnv": "DEEPSEEK_API_KEY",
    "disableThinking": false,
    "reasoningEffort": "low",
    "translateReasoningEffort": "high"
  }
}
```

直连推荐 `deepseek-flash`。Echo 会按本次档位一起发送 `thinking.type` 与 `reasoning_effort`，设为 `"none"` 时关闭思考。

3. 阿里云百炼同账号润色（只需一个百炼 Key）

```json
{
  "llm": {
    "enabled": true,
    "baseUrl": "https://dashscope.aliyuncs.com/compatible-mode/v1",
    "model": "qwen-flash",
    "apiKey": "",
    "apiKeyEnv": "DASHSCOPE_API_KEY",
    "disableThinking": false,
    "reasoningEffort": "low",
    "translateReasoningEffort": "high"
  }
}
```

百炼 `qwen-flash` 及 `qwen-flash-*` 仅发送 `enable_thinking` 开关，不发送具体强度。上例的 `low` 和 `high` 都表示开启；需要关闭时把对应档位设为 `"none"`。

4. 关闭润色，仅使用实时语音识别原文

在 `llm` 对象内设置 `"enabled": false`，直接输出 ASR 原文。英文直译和「重新润色并复制」也会禁用；重新开启后可手动整理短句。取消重试不会改写历史。

数字规范化只在中文整理和英文直译阶段进行，不改写 ASR 原文。模型优先用阿拉伯数字表示实际数量和数字串，如「一二三四」写作 `1234`、「零零一二」写作 `0012`。中文整理时，「看一下」「星期一」等保留汉字。关闭 LLM，或原文短于 `llm.minCharsToPolish`（默认 4 字）而跳过中文自动整理时，不做转换。

### 配置项与合法范围

下表列出新装默认值。数值越界时 Echo 拒绝加载配置；浮点数须有限，字数、并发数、保留数量、毫秒数和静默停录秒数均为整数。录音期间从菜单切换静音只更新这一项，其他磁盘改动等本次会话结束后生效。

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| `asr` / `llm` | 下列字段组成的对象 | 可只填部分字段。已有文件的 ASR 协议和推理档位按上文兼容规则处理 |
| `asr.provider` | `"dashscope-inference"` | WebSocket 协议，可选 `dashscope-inference` 或 `dashscope-realtime` |
| `asr.endpoint` | `wss://dashscope.aliyuncs.com/api-ws/v1/inference` | WebSocket 地址，须有主机名，不含用户名或密码；支持 `ws` 和 `wss`，远端请用 `wss` |
| `asr.model` | `"qwen-audio-4-asr-streaming"` | Inference 通过 `run-task` 发送模型名，不允许留空 |
| `asr.apiKey` / `asr.apiKeyEnv` | `""` / `DASHSCOPE_API_KEY` | 优先使用 `apiKey`，为空时读取对应环境变量 |
| `asr.vadThreshold` | `0.2` | 仅 `dashscope-realtime` 使用，服务端语音活动检测阈值，`-1.0`～`1.0`，越低越灵敏 |
| `asr.vadSilenceMs` | `800` | 两种协议通用，服务端静默切句时长（200～6000 毫秒），不控制停录 |
| `llm.enabled` | `true` | 仅使用 ASR 时设为 `false`，无需配置 LLM Key |
| `llm.baseUrl` | `https://ollama.com/v1` | HTTP(S) 接口根地址，须有主机名，不含用户名、密码、查询参数或片段。Echo 追加 `/chat/completions` |
| `llm.model` | `"deepseek-v4.1-flash"` | 服务商的模型标识 |
| `llm.apiKey` / `llm.apiKeyEnv` | `""` / `OLLAMA_API_KEY` | 优先使用非空密钥，否则从指定环境变量读取 |
| `llm.reasoningEffort` | `"low"` | 新装基础档位，中文直接使用。`"none"` 关闭思考；显式档位优先于旧开关 |
| `llm.translateReasoningEffort` | `"high"` | 只覆盖英文直译；缺省、`null`、空串或纯空白均继承基础档位 |
| `llm.disableThinking` | `false` | 旧配置兼容字段。仅基础档位缺省、`null` 或空白时生效：`true` 关闭，`false` 沿用服务商默认；旧文件缺少此字段按 `true` 处理 |
| `llm.temperature` | `0.1` | 0～2。请求开启思考时省略，关闭思考或沿用服务商默认时发送 |
| `llm.timeoutSeconds` | `120` | 请求超时秒数，大于 0 且不超过 3600 |
| `llm.minCharsToPolish` | `4` | 0～10000。仅限制中文自动整理；手动重试和英文直译不受此限制 |
| `llm.chunkPolishThresholdChars` | `1800` | 0～1000000，0 关闭分块。去掉首尾空白后，原文字数达到该阈值时自动分段并发整理或翻译，优先在段落和句末切分 |
| `llm.chunkTargetChars` / `llm.maxConcurrentChunks` | `850` / `3` | 长稿分段目标字数（1～100000，实际计算下限 200）与最大并发段数（1～32） |
| `silenceAutoStopSeconds` | `60` | 连续静默后结束录音的秒数，整数 `20`～`600`，`0` 关闭；缺省或 `null` 为 60，不接受 `20.0` 等浮点写法。与服务端静默切句独立 |
| `hotkeyMode` | `"hybrid"` | 短按开关，长按满 400 毫秒松手即停；`"toggle"` 仅点按开关 |
| `hotkey` | `Option+Space` / `Option+E` | 主热键，按默认输出模式录音。接受热键对象数组或旧版单对象，`[]` 无效 |
| `translateHotkey` | `Option+Shift+Space` / `Option+Shift+E` | 单次英文直译，接受数组或单对象。`null` 或 `[]` 关闭这组热键 |
| `vocabPath` | `""` | 默认读取配置目录中的 `vocab.txt`。模板显式写出 `~/.config/echo/vocab.txt`，两种写法均跟随 `ECHO_CONFIG_DIR` |
| `historyLimit` | `1000` | 本地历史保留 1～100000 条（菜单栏下拉只展示最新 20 条） |
| `keepAudioRecordings` | `1000` | 正常完成的顶层录音 WAV 保留上限，0～100000 份 |
| `muteBackgroundAudio` | `true` | 录音期间自动静音默认输出设备，结束或取消后恢复原状态（也可在菜单栏一键切换） |
| `interactionSounds` | `false` | 是否播放开始、结束与取消提示音 |
| `pasteRestoreDelayMs` | `150` | 自动粘贴后延迟恢复原剪贴板的等待时间（0～60000 毫秒，实际最低 80） |
| `fallbackToRawOnPolishError` | `true` | 仅控制中文整理失败时是否回退输出 ASR 原文，英文直译始终不回退 |

排版与并发分块是两件事。每块原文去掉首尾空白后达到 150 字，Echo 会提醒模型在语义推进、转折或举例处自然分段。单一意思不硬拆，明显换题的短文也可分段。段间空一行，连续列表项只换行一次。

长稿达到并发阈值（默认 1800 字）后优先在自然段和句末切分，尽量避开改口和连续列举。超长句先找弱标点或空白，再按长度切分。按原顺序合并时，自然段或句末用空行分隔，连续列表项只换行一次；句中切点不加空行，英文词间按需补空格。每次请求的 JSON 或 SSE 成功响应上限为 4 MiB，SSE 单行上限为 1 MiB。若超限、服务端报错、截断或拦截任一段，整次整理或翻译按失败处理，不输出半稿。

### 自定义全局快捷键

新装时两组热键都可并行使用，不必在键盘和小键盘之间切换配置。用 Mac 键盘时可以按 `Option+Space`。用 KeySilk 等可编程蓝牙小键盘时，可以把左键映射为 `Option+E`，右键映射为 `Return`，等文字上屏后再按右键提交。若小键盘只发送一次短按，用点按开关即可。

以下是 `config.json` 中的默认热键设置。旧配置若只绑定了 `Option+E`，想同时使用空格键组合，可参照示例修改对应字段：

```json
{
  "hotkeyMode": "hybrid",
  "hotkey": [
    { "key": "space", "modifiers": ["option"] },
    { "key": "e", "modifiers": ["option"] }
  ],
  "translateHotkey": [
    { "key": "space", "modifiers": ["option", "shift"] },
    { "key": "e", "modifiers": ["option", "shift"] }
  ]
}
```

- `hotkeyMode` 缺省或为 `null` 时使用 `"hybrid"`。改成 `"toggle"` 后，按一次开始、再按一次结束，松手不触发动作。
- 每组可以写一个对象或对象数组。显式配置替换整组，不追加默认键。例如 `{"hotkey":{"key":"r"}}` 只绑定 `Option+R`。对象内缺省或为 `null` 的 `key` 补 `"e"`，`modifiers` 在主热键组补 `["option"]`，在翻译组补 `["option","shift"]`。
- `hotkey` 缺省或为 `null` 时启用两个默认主热键，`[]` 会报错。省略 `translateHotkey` 会启用两个默认翻译热键；写 `null` 或 `[]` 才能关闭，菜单仍可启动英文直译。通过菜单保存设置时，启用的热键组写成数组，关闭的翻译组写成 `null`。
- `key` 支持 `a`–`z`、`space`、`return`、`tab`。`modifiers` 至少包含一个修饰键：`option` / `alt`、`command` / `cmd`、`control` / `ctrl`、`shift`。Echo 只用 Carbon 组合热键，不占用单键 `Fn`，不申请输入监控权限（见[热键设计](docs/philosophy.md)）。
- 同组重复组合只保留第一个。两组有重叠时主热键优先，只跳过冲突的翻译组合。按键或修饰键拼写错误会提示，不影响同组其他有效组合。

保存后无需重启，空闲时打开菜单即可查看实际生效的组合。例如 `Option+Space` 被占用但 `Option+E` 可用时，菜单会提示占用，状态栏不亮告警图标。启用的整组没有可用组合或配置有误时，状态栏会显示警告。更换热键失败时，Echo 会尽量保留旧组合。

### 个人词表（`vocab.txt`）

点击菜单栏「打开词表 (vocab.txt)」即可编辑 `~/.config/echo/vocab.txt`，格式示例见 [vocab.example.txt](vocab.example.txt)：

```text
# 纯词条：提高中英混说专词识别率
SwiftPM
PostgreSQL
Kubernetes

# 显式纠错映射（支持 ->、=>、→）
K8S -> Kubernetes
Swfit -> Swift
```

每次录音开始时重新加载，无需重启。ASR 只接收纯词条和映射右侧的正确词，不发送左侧误听词。Inference 将这些词作为即时热词写入 `parameters.vocabulary`（权重 4），无需在百炼控制台预建词表。Echo 忽略大小写去重，跳过超过 64 个字符的词条，最多发送 2000 条、合计不超过 20000 个字符。Realtime 通过 `corpus.text` 发送最多 4000 个字符的声学上下文。

整理和翻译时，LLM 会收到完整词条和纠错映射；英文直译使用英文说明，词条和映射仍按原内容及顺序作为只读参考。只填写可与服务商分享的内容。

### 数据目录与隐私留底

Echo 直连你配置的服务，不经过 Echo 中转。ASR 会收到音频流，也可能收到个人词表中的词条提示。整理或翻译时，Echo 将转写原文和词表提示发送给配置的 LLM，可附带停录时确认的应用基础名。窗口标题不发送给模型，也不写入新历史。升级不会清除旧历史中已有的标题；重新润色、重新翻译和临时翻译旧记录时，Echo 会省略未经标记的应用名。

只有首次自动整理 1–120 字的中文口述时，才可能附带近 3 分钟的整理稿（最多 2 条，合计不超过 200 字）。Echo 用辅助功能在起录和停录时核对应用身份和焦点窗口。仅当两次核对一致、标题有效且相同，才会选取本次启动以来同一窗口会话中无告警、无错误的中文整理稿。同一应用的不同窗口即使标题相同，也不共享整理稿。标题和窗口标识只在内存中短暂用于匹配，重启后关联清空。

标题缺失、仅为应用名、读取超时、窗口或标题变化、应用 PID 或标识不同，均不附带最近历史。英文直译、手动重试、历史临时翻译和 CLI 回放也不附带最近历史。长稿分段只参考同一次口述的前段原文末尾。手动改写后的稿件，以及英文、未知模式、禁用历史、取消、失败或跳过整理的记录，都不会作为上文发送。

Echo 在本地检查模型是否在段首或分块接缝照搬了本次请求附带的长段上文。若当前分块原文不足以支持这段文字，会丢弃回答，仅用该块原文、词表和原有模式及分块提示重试一次，不再发送应用名或上文。检查只针对字面重复，不判断跨语言改写。处理进度只显示计数，不预览未校验的模型回答。

若重试仍命中，整次整理或翻译失败，不保存或输出可疑稿。首次录音保留 ASR 原文和 `recordings/pending/` 中的录音；中文整理按 `fallbackToRawOnPolishError` 决定是否输出原文，英文直译不回退。手动重试失败不会替换已有成功稿。

手动停录后切换应用，或无法确认粘贴目标时，只复制不自动粘贴。静默自动结束时不附带应用名或最近历史，本条也不作为后续口述的上文。

默认目录为 `~/.config/echo/`（可通过环境变量 `ECHO_CONFIG_DIR` 切换隔离目录）：

- `~/.config/echo/config.json`（`0600`）：服务端点、快捷键与运行参数
- `~/.config/echo/vocab.txt`（首次创建时 `0600`）：个人词表与误听纠错映射
- `~/.config/echo/history/entries.jsonl`（`0600`）：默认保留最近 1000 条转写记录（含 ASR 原文与整理稿或英文译稿）；菜单从最近一次已发布的内存快照读取最新 20 条及总数，不等待磁盘提交。超过 20 条时显示 `最近记录（20 / 总数）`。当天显示 `HH:mm`，其他日期显示 `MM-dd HH:mm`
- `~/.config/echo/history/entries.unreadable.jsonl`（`0600`）：重写历史前保留无法解码的非空原始行，按历史条数上限保留最近的记录。转存失败时不改写主历史。恢复文件可能含口述正文，请妥善保管。
- `~/.config/echo/latency.log`（`0600`）：仅 App 录音写入，保留最近 1000 行，不含正文。觉得慢时看最后一行：`total` 是停录到输出的总耗时，`asr` 和 `llm` 是识别收尾和润色或翻译耗时，`reconnect` 和 `chunks` 是重连次数和分段数
- `~/.config/echo/recordings/pending/`（`0700`）：新录音先写入此目录；异常退出、历史写入失败、识别、整理或翻译失败、原文待处理及存在识别或 WAV 写入、关闭告警的录音都会留在这里，不受普通录音配额清理影响
- `~/.config/echo/recordings/` 顶层：仅无告警且处理完成的录音移入此处，默认保留最近 1000 条（16 kHz 单声道 WAV，约 1.9 MB/分钟，权限 `0600`）

短句等自动跳过润色的录音在无告警时会进入顶层配额。之后手动重新润色失败时，仍在顶层的 WAV 会移回 `pending/`，即使对应历史被挤出也不会被配额清理。

出现 `[录音文件异常]` 时，即使重新润色成功，录音也会继续留在 `pending/`。若识别异常且无转写文本，可在菜单栏「最近记录」中的 `[识别失败]` 条目里点击「在访达中显示录音文件」找回原音频；若历史写入失败或意外退出尚未落盘，可直接到 `recordings/pending/` 目录查找 WAV。

### 用 latency.log 排查识别问题

录音时，单次握手超过 2.5 秒（Inference 包括等待 `task-started`），或一帧音频发送停滞 3 秒，Echo 会尝试重连，按原顺序补发未发送成功的音频。停录后等连接就绪最多 4 秒，整个识别收尾最多 8 秒。服务提前结束会话，或重连后最终转写为空时，录音一律保留在 `recordings/pending/`。

每行先记录时间、状态（`ok`、`fallback`、`failed`、`cancelled`、`no_speech`）和录音时长 `dur`（秒）。`ok` 不代表一定执行了粘贴。有 ASR 诊断时，日志行尾会追加以下字段。耗时单位为毫秒，`-` 表示未观测到：

- `asr_end` 是识别终止原因，`phase` 是结束前的阶段。例如 `ready_timeout` 表示连接未及时就绪，`finish_ack_timeout` 表示未及时收到结束确认。
- `att` 是连接尝试总数，`open` 是本次 WebSocket 打开耗时，`ready` 是从启动到首次就绪的耗时，括号内 `ack` 表示收到配置确认，`fb` 表示等待确认超时后继续，仅 Realtime 允许。
- `tx`、`pend`、`drop` 分别是发送成功、尚未发送成功、缓冲溢出的音频字节数，不计尾静音。比如 `tx=0 | pend=96000 | drop=0` 表示 3 秒音频还没发出去，并非缓冲溢出。
- `fin` 是结束请求发送状态和是否收到结束事件（1 或 0），`ack` 是发送完成到收到确认的耗时，`ws`、`net` 分别是对端关闭码、网络或 HTTP 短码。日志不含转写、地址、凭据或报错正文。

## 命令行工具（`echo-cli`）与开发验证

### 离线只读检查

`doctor` 与 `history` 不联网，缺少配置时不创建目录。`doctor` 列出主热键组和英文直译热键组、热键模式、静默自动结束设置，并按条目提示无效组合和跨组冲突。它不探测系统热键占用，实际生效的组合以 App 菜单为准。

`doctor` 显示 ASR 节点、协议、模型、英文翻译就绪状态、中文和英文各自的请求档位、英文是否继承以及实际发送的推理参数。它会标明百炼仅支持开关的情况，不探测服务端能力。端点只输出协议、主机、端口与路径，去除 URL 中的用户名、密码、查询参数及片段。上游错误摘要中的 HTTP 和 WebSocket 地址也按相同规则脱敏。录音整理、翻译和历史操作的 LLM HTTP 错误只显示状态码和本地安全提示，即使旧记录的应用名被省略也一样。CLI 直接整理时若附带应用名或前段上文，也采用这一规则。

```bash
swift run echo-cli doctor
swift run echo-cli history          # 默认展示最近 20 条
swift run echo-cli history --all    # 查看全部本地历史
```

`echo-cli history` 直接显示历史中已有的耗时（如 `ASR收尾 340ms, LLM 790ms`），缺失显示 `-`，不读取 `latency.log`。

### 显式联网联调与音频回放

`replay` 按文件完整回放，不受 App 静默自动结束设置影响。`polish` 和 `replay` 会调用已配置的在线服务，建议在临时目录中隔离测试：

```bash
(
  set -e
  export ECHO_CONFIG_DIR
  ECHO_CONFIG_DIR="$(mktemp -d)"
  trap 'rm -rf "$ECHO_CONFIG_DIR"' EXIT

  swift run echo-cli polish "呃那个我今天试一下 Echo 和 SwiftPM 的联调"
  swift run echo-cli polish --translate --app Mail "能不能把周五的会议改到下周一？"
  swift run echo-cli replay --verbose /path/to/sample.wav
  swift run echo-cli replay --translate --fast /path/to/sample.wav
)
```

上例需先在环境中提供相应的 Key（默认 ASR 用 `DASHSCOPE_API_KEY`，LLM 用 `OLLAMA_API_KEY`）。`polish --translate` 直接翻译文本，`replay --translate` 先识别音频再直译。翻译不可用或失败返回退出码 1；`--translate` 与 `--no-polish` 互斥，同时指定返回 2。

`polish --app` 只填写应用基础名（如 `Mail`），不要填窗口标题。遇到 `应用名 - 标题` 形式时仅取第一个分隔符前的应用名；含换行、控制字符、标签尖括号或名称过长时省略场景。

`replay` 默认使用独立临时历史与录音目录（等同于 `--no-history`），结束后自动清理。识别失败时只报告原因，不提示已留底。只有显式传入 `--save-history` 才写入目标配置目录，连续回放也不会把前一条整理稿发送给 LLM；识别失败且已保存录音时，会提示查看该目录下的 `recordings/pending/`。

批量联网评测默认做中文整理，加 `--translate` 改为英文直译。每条样本使用独立临时配置和历史目录。报告标明模式与请求档位，保留段落和列表换行。英文模式只把成功完成、模式匹配且有非空译稿的记录计为成功，回退原文不算成功。

```bash
python3 scripts/benchmark-samples.py /path/to/samples --output /tmp/echo-polish.md
python3 scripts/benchmark-samples.py /path/to/samples --translate --config /path/to/test-config.json --output /tmp/echo-english.md
```

样本文件须位于指定目录内。`.pcm` 直接回放；`.ogg`、`.wav`、`.m4a`、`.mp3` 需要 FFmpeg 转换。可用 `ECHO_FFMPEG_BIN` 指定可执行路径或命令名，指定无效时直接报告错误。未指定时依次查找 `PATH` 中的 `ffmpeg` 和 `/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg`。清单不接受播放列表或其他格式。文件扩展名不区分大小写。

不传 `--config` 时，从 `config.example.json` 提取新装默认的 ASR 协议、端点、模型和推理档位，使用空词表。显式指定旧配置时沿用旧协议兼容规则。显式传入空路径会报错退出，不回退到默认服务。传入有效路径时从指定配置提取允许的参数和词表快照，不复制 `apiKey` 或 `apiKeyEnv`。识别与润色分别选择凭据：

- ASR：仅 `wss://dashscope.aliyuncs.com` 和 `wss://dashscope-intl.aliyuncs.com` 使用 `DASHSCOPE_API_KEY`。省略 `asr.endpoint` 时按所选协议使用对应的百炼端点。自定义端点须传 `--asr-api-key-env ENV_NAME`。
- LLM：标准 HTTPS 主机 `ollama.com`、`api.deepseek.com`、`dashscope.aliyuncs.com` 分别使用 `OLLAMA_API_KEY`、`DEEPSEEK_API_KEY`、`DASHSCOPE_API_KEY`。自定义端点须传 `--llm-api-key-env ENV_NAME`。

标准端点只接受默认端口或显式 `:443`。两个参数都只传环境变量名，不传密钥本身。缺少必需参数或变量名无效时，脚本会在构建和回放前退出。

### 离线测试、覆盖率门禁与打包

日常开发可用 `swift run echo-tests` 全量回归；未设置 `ECHO_CONFIG_DIR` 时执行器自动隔离到临时目录。`swift run echo-tests --filter <pattern>` 按测试名子串筛选，不区分大小写。加 `--list` 只列名称，`-h` 或 `--help` 显示用法。零匹配退出码为 1，参数错误为 2。

```bash
swift run echo-tests --filter mute
swift run echo-tests --filter=timeout --list
```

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
git diff --check
```

- 覆盖率门禁递归统计 `Sources/EchoCore/` 下的全部 Swift 文件：全局 Lines ≥ 90%、Functions ≥ 88%、Regions ≥ 85%，单文件 Lines ≥ 80%。运行 `./scripts/test-coverage.sh --html` 可生成本地逐行报告 `.build/coverage/html/index.html`。
- `./scripts/build-app.sh` 在工作区暂存并验签，成功后原子替换 `build/Echo.app`，自动从最近 Git tag 注入版本号并展示在菜单栏底部（可通过 `ECHO_VERSION` 覆盖），不覆盖已安装的 `/Applications/Echo.app`。
- [GitHub Actions](.github/workflows/ci.yml) 在推送到 `main`、推送 `v*` 标签或向 `main` 提交 PR 时运行覆盖率、评测脚本测试、CLI 构建及测试和 App 打包。`bash -n` 逐个检查安装、打包、覆盖率和配置同步脚本的语法，不执行安装或同步。

## 延伸文档

- [CHANGELOG.md](CHANGELOG.md)：各版本变更与未发布改动
- [docs/philosophy.md](docs/philosophy.md)：Echo 的产品设计哲学、设备分工判断与知识工作者核心场景
- [docs/echo-vs-typeless.md](docs/echo-vs-typeless.md)：Echo 与 Typeless 的架构、资源占用、隐私与使用方式对比
- [docs/echo-vs-wechat-doubao.md](docs/echo-vs-wechat-doubao.md)：Echo 与微信输入法、豆包输入法的产品定位、隐私边界与可控性对比
- [docs/design.md](docs/design.md)：系统架构、长录音容错、双层词表、润色 Prompt 边界与测试门禁设计
- [TODO.md](TODO.md)：版本里程碑与真机验收清单
- [AGENTS.md](AGENTS.md)：仓库工程边界与核心约束

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
