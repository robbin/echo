# Echo 技术设计文档

## 1. 总体架构

Echo 采用纯 Swift 单体架构，零外部包依赖、零本地后台守护进程，打包为 `LSUIElement` 菜单栏应用（`Echo.app`）：

```text
Option+Space / Option+E（默认输出）或 Option+Shift+Space / Option+Shift+E（单次英文直译）
  -> Carbon RegisterEventHotKey，按下即启动，默认短按开关、长按满 400 ms 松手即停
  -> 检查配置和麦克风权限，启动采集后弹出 NSPanel (.nonactivatingPanel) 胶囊 + 可选静音系统外放 + AVAudioEngine (16kHz / 1ch / Int16 PCM，提示音默认静音可按需开启)
     |-- 采样前台应用；自动中文整理时在起录、停录分别核对焦点窗口（AX 仅本地匹配，80 ms 超时，不抓正文）
     |-- 同步增量写入 ~/.config/echo/recordings/pending/<id>.wav（长录音本地兜底）
     |-- 电平显示：可选 AVAudioSinkNode + 录音 tap 的 20 ms 短窗 → 双槽桥接 → CADisplayLink → Canvas 绘制红点与 15 柱声波
     |-- 有序 16 kHz PCM → 4.5 秒首次无声提醒、最后 10 秒倒计时、静默自动结束（默认 60 秒）与采集失联保护
     `-- 并行建连阿里云百炼（握手与重连期间按序缓存音频，超限丢片时保留 WAV 并告警）
           |-- Inference（新装）：qwen-audio-4-asr-streaming，run-task + vocabulary → task-started → 二进制 PCM
           `-- Realtime（兼容）：qwen3-asr-flash-realtime，session.update + corpus.text → Base64 PCM
  -> 主线程统一处理手动停录（再次按键、混合模式长按松手或菜单）、静默到期、采集中断与系统休眠，模式不变
     |-- 排空转换器尾音，恢复系统声音，等待本地分片写入并入队，再发送 320 ms 尾静音 + finish-task 或 session.finish，胶囊实时显示「收尾识别中」
     |-- 立即将 ASR 原文落盘至 ~/.config/echo/history/entries.jsonl（防丢稿）
     |-- 流式调用 OpenAI 兼容 LLM（按模式选择推理档位；达到默认 1800 字阈值后按句边界与续句保护分段并发整理或直译，带前段只读上下文）
     |     胶囊实时展示阶段与已生成字数进度（不显示冗长文字预览）；原文保存后取消处理不删除原文
     `-- 手动停录复核 PID 后粘贴或仅复制；静默结束仅在 PID 匹配且剪贴板未变时复制；中断或休眠不输出
```

离线测试通过 `package` 级构造器替换 HTTP 流、WebSocket、ASR 会话与润色闭包，可单独指定录音目录，不改变 App 和 CLI 的公开调用方式。HTTP 流按字节切行，完整行才解码 UTF-8，收到 `[DONE]` 后停止读取。

### 代码分层与并发边界

`Package.swift` 为 `EchoCore`、`EchoApp`、`EchoCLI` 和 `EchoTests` 四个 target 显式设置 `.swiftLanguageMode(.v6)`，均使用 Swift 6 语言模式。`EchoCore` 仅依赖 Foundation，同步共享状态由 `Locked<Value>` 封装，锁内不跨异步等待。生产代码只有该锁和继承 `NSObject` 的 `WebSocketTaskObserver` 使用 `@unchecked Sendable`。

- App：`EchoAppDelegate.swift` 管理生命周期、配置和状态栏，`EchoAppDelegate+Session.swift` 负责热键、采集、输出与取消，`EchoAppDelegate+Menu.swift` 负责菜单及动作。三者共用主执行器上的会话状态。后台 AX 采样后将窗口引用一次性移交主执行器，跨会话比较不离开主执行器。
- ASR：`Config.swift` 的 `ASRProvider` 选择协议；`DashScopeInferenceProtocol.swift` 编解码 Inference 双工任务，`RealtimeASRProtocol.swift` 编解码 Realtime 事件并定义共用事件与 `TranscriptAccumulator`。`RealtimeASRDiagnostics.swift` 定义文本和二进制传输接口、观测快照与结果，`DashScopeRealtimeASR.swift` 持有 WebSocket 实现和双协议连接状态机。
- LLM：`TranscriptChunker.swift` 切分原文并定义拼接规则，`PromptBuilder.swift` 组装提示词，`LLMStreamParser.swift` 定义流接口、解析 SSE/JSON 并适配推理参数。`Polisher.swift` 负责 HTTP 传输、请求编排、结果校验与进度。
- 会话与存储：`RecordingPipeline` 协调 ASR、WAV 和整理，`HistoryStore` 负责历史提交和配额。`OutputMuteStateMachine`、`MenuConfigToggle` 和 `raceWithTimeout` 提供可离线验证的策略，CoreAudio、菜单与 AX 调用留在 App。

### App 会话与采集顺序

- 主线程沿用 `idle → starting → recording → polishing → idle`，`polishing` 同时承载整理、直译和历史操作。主热键组读取进程内的 `defaultOutputMode`（启动时为 `.polish`，只允许空闲时切换，不写配置）；翻译热键组固定选 `.translateToEnglish`。录音中再次按键只停录，不改变输出模式。启动和处理时忽略新的录音热键按下事件；启动期间长按发起键后松手可取消启动。
- `ActiveSession` 持有 UUID、不可变的 `outputMode`、临时翻译标记和 Esc 注册结果。App 在请求麦克风权限、静音或启动 ASR 之前校验 ASR Key；英文模式还通过 `translationReadinessError()` 校验 `llm.enabled` 与解析后的 Key。`start` 和 `finishAndPolish` 显式传入同一模式，管线在创建 WAV 前和发送翻译请求前分别检查。所有异步界面回调、输出和最终清理都核对会话 UUID。
- Esc 有三个取消边界，胶囊和菜单走同一取消逻辑。① 启动或录音时停止采集、丢弃未完成的临时录音并恢复静音；② 停录后、原文保存前继续排空已采集分片，保留待恢复 WAV，取消 ASR，不承诺原文已保存；③ 原文保存后取消 LLM，保留原文，不输出迟到结果。管线回调同步设置受锁保护的保存标记，再异步投递界面进度。历史重试保留已有稿，临时翻译取消只丢弃本次结果。
- 菜单禁用自动启用，动作执行前复核空闲状态、会话和配置。英文会话以状态栏及录音胶囊的 EN 标识；处理胶囊按 `PipelineStage.statusTitle` 显示收尾、已保存、整理或翻译进度，音频告警另行显示。英文输出字符数不作为中文原文的完成比例；多段展示总段数或已完成数，不能据此推断实际并发数。`advancing(to:)` 丢弃阶段倒退、模式改变或任一计数倒退的回调。
- `EchoApp` 用 `NSWorkspace` 获取应用名、PID 和 `bundleIdentifier`。窗口上下文采样仅在启用中文自动整理时复用辅助功能权限，起录和手动停录各发起一次后台 AX 读取，与启动、排空并行。只查焦点窗口及其标题，不回退到主窗口；每次采样共用 80 ms 时限，每次 AX 属性读取前用剩余时间设置消息超时，焦点窗口复核完成后检查是否超时。随后在主线程复核前台应用并检查取消状态，等待主线程的时间不计入 AX 时限。停录取消尚未完成的起录查询，比较两次 AX 窗口对象，查询任务只返回本次快照，不异步修改管线。粘贴目标仍单独使用停录时的 `targetPID`。
- 停录时先用 `CFEqual` 确认起停 AX 窗口相同，再在主执行器隔离的内存表中逐项用 `CFEqual` 查找该窗口。已有窗口复用 UUID，否则分配新 UUID。表中最多保留 20 个最近使用的窗口，180 秒未使用即过期。窗口对象不进入核心库，UUID 不写入历史或请求。
- `EchoCore.WindowSnapshot` 将可发送的应用基础名与不可序列化的会话标识分开。两端的窗口 UUID、有效 PID、bundle 标识、应用名和去除首尾空白的完整标题必须存在且一致。空白、仅为应用名、含控制字符或超过 1024 UTF-8 字节的标题不参与匹配，不截断比较。任一条件不满足或缺少快照时，首次落盘即设 `disableRecentHistory: true`，不按显示名回退。快照比较和跨进程合并保留已落盘的禁用决定。
- `OverlayMode` 区分菜单和会话提示。显示声波或整理进度时，历史复制仍写剪贴板，菜单提示不改变浮窗模式或自动隐藏计时；当前会话的完成、取消及错误提示仍可显示。
- 每次录音独占引擎、转换器与 `AudioLevelBridge`。输入节点输出为 1～8 声道 Float32 时，先连接 `AVAudioSinkNode`，复核输出格式后用 `format: nil` 安装录音 tap。双路启动抛错时完整停止失败实例，清空桥接，用新引擎和新音频流重试一次纯 `installTap`。其他格式直接走纯 tap。
- `CaptureSession` 在主执行器管理引擎和监听器。tap 回调只同步借用输入缓冲区，在 `OSAllocatedUnfairLock<TapState>` 锁内转换为 16 kHz 单声道 Int16 PCM、按序投递 3200 B 分片，锁外计算短窗电平。停录先移除通知监听，锁外移除 tap、停止引擎并卸载 sink，再在锁内以 `.endOfStream` 排空尾帧并结束流，最后重置引擎。单个消费任务按序写入管线，完成后才收尾识别。取消收尾时，只有收到 `rawSaved` 才提示原文已保存。
- 仅监听本次引擎的配置变化。在主线程确认引擎异常停止或遇到转换错误时保留 WAV，已有原文随告警写入历史，跳过润色与自动粘贴。正常退出时同步停采，最多等待 2 秒让本地分片写入，再回写已写入部分的 WAV 头，不等待网络。
- `AudioMuteController` 管理延迟静音及 CoreAudio 访问，`OutputMuteStateMachine` 仅记录原先未静音且 CoreAudio 已接受 Echo 静音写入的通道。优先使用主通道；不可设时按输出流配置累计声道数，最多探测 64 个通道，未知时回退 1、2，仅对可设通道发起静音。
- `deviceAvailability` 读取 `kAudioDevicePropertyDeviceIsAlive`。成功且非零为在线；成功但为零、`kAudioHardwareBadObjectError` 或 `kAudioHardwareBadDeviceError` 为离线；其他查询错误为未知。确认离线才放弃该设备的恢复记录。
- 静音写入可能异步生效。恢复时只要设备在线或状态未知，就直接对每个已记录通道写入解除静音，不按静音读数或可设性筛选。最多两轮，仅移除写入成功的通道；仍有失败且设备未确认离线，保留失败通道并提示。
- 下次录音前，若默认输出已切换，尝试释放旧设备剩余通道一次，随后清除旧记录，独立处理新设备。若默认设备未变，仅在确认在线且读到某通道已解除静音时移除该通道的旧记录，允许本次重新静音。状态未知、读数不可用或仍静音时保留记录。

### 静默自动结束与休眠保护

- 发起录音时冻结 `silenceAutoStopSeconds`，只读取 `NSPasteboard.general.changeCount` 作为本次复制保护基准，不读取正文或历史。引擎成功启动后，在返回的 `CaptureSession` 的 `stateLock` 内用 `AudioLevelBridge.nowUptimeNs()`（`CLOCK_UPTIME_RAW`，`UInt64` 纳秒）创建独立的 `SilenceMonitor`，由 `ActiveSession` 持有。失败的双路实例不绑定监测器。时长、检测和超时共用此单调时钟，不按墙钟或回调次数推算。
- 录音 tap 在转换锁内按序给每段 PCM 标记末样本时间，先喂给监测器，再按 3200 B 分片。监测器自己的锁只串行化 PCM 输入和计时检查，检查返回后才操作界面和引擎。显示桥、sink、ASR 文本与网络不参与检测。独立的 `Task.detached` 消费分片并调用管线，不等待主线程；退出时主线程可同步等待排空最多 2 秒。
- `SilenceDetector` 跨回调保留不足 320 样本的尾部，每 20 ms 完整窗用其后音频长度回推结束时间。开录后的前 220 ms 为提示音抑制期，与这段时间重叠的窗不参与判断。回调间隔超过本批音频时长加 120 ms 时丢弃检测余量并中断连续候选，不影响实际 WAV。只用 RMS（dBFS），起音门限为 −48 dBFS 与底噪加 5 dB 的较大值，保持门限为 −51 dBFS 与底噪加 2.5 dB 的较大值。底噪初始 −55 dBFS，下降系数 0.12、上升系数 0.015，活跃时冻结上调，除非连续 75 窗的极差不超过 2 dB，使稳定风扇声逐步成为背景。
- 连续 5 个活跃窗（100 ms）才确认一次新语音，之后每个连续活跃窗刷新最后说话时间。录音满 4.5 秒仍未确认时提醒，确认后本次不再提醒。主运行循环 `.common` 下每 0.5 秒检查，从开录或最后确认的语音起计算静默，剩余不超过 10 秒时向上取整显示 10～1；重新确认语音重置完整时限。到期前已开始、最近 150 ms 仍活跃的未确认候选最多宽限至原截止点后 300 ms；候选中断或被替换即在检查时停录，不能靠脉冲续期。混合模式仍按住发起键时采用配置与 300 秒的较大值。设为 0 时关闭倒计时及静默停录，首次无声和失联检查仍有效。
- 采集失联按会话锁存。每个有效 PCM 分片在更新 `lastPCMTime` 前先用回调时间减去该分片音频时长，得到分片起点。起点距上一包末尾（首包则距开录）满 5 秒即锁存失联；后续回调或确认语音都不能清除。这样既能捕获两次轮询间发生的失联和恢复，也不会把 4.9 秒空窗加 200 ms 正常音频误算成 5.1 秒失联。
- 定时检查和停录复核共用 `hasCaptureLoss(at:)`：已锁存，或检查时距上一包末尾（无包时距开录）满 5 秒即返回真并锁存。计时器优先返回 `.captureLost`，普通到期返回 `.stop`，触发后只返回 `.finished`。主线程核对 UUID 与录音态，同步切到处理态，在 AX 查询与引擎拆卸前用停录瞬间的单调时间复核，不把停采耗时算进失联。无论复核结果如何都停计时器、停采排尾并恢复声音。复核失联或排尾失败任一成立都升级为采集中断，即使最初是手动停录。
- 正常手动停录保留 AX 与粘贴逻辑。已知失联时不发起停录 AX；排尾失败则取消已发起的查询。非手动停录取消起录 AX、不再采样停录窗口，显式传 `omitContextAndRecentHistory: true`，不回退起录应用名，不查最近历史，首次落盘即禁用历史关联。
- 静默到期仍正常完成 ASR，不能依据本地检测删除 WAV。只有管线确认正常无语音并在删除前再次检查取消后才清理，记录 `no_speech`，不碰剪贴板。有结果时，必须停录与输出时的前台 PID 有效且一致、剪贴板变更计数与起录时一致，才普通复制；即使上次粘贴延迟恢复造成计数变化也只留历史。绝不发送粘贴键，复制失败明确提示；中文原文回退和识别告警随结果展示。
- 监听 `NSWorkspace.willSleepNotification`，退出时移除。启动中取消并清理，录音中同步停采和恢复声音，异步排空及收尾，不阻塞等待网络，不跨休眠继续计时。录音中休眠和采集失联均按 `captureInterrupted` 保护，空转写也保留 pending WAV，有原文则带告警落盘，跳过润色、翻译，管线返回的 `textToOutput` 为空，App 不输出。沿用三阶段取消与一次性耗时日志。
- 若在排空、ASR 收尾、整理、翻译或输出前的密码框探测期间收到休眠通知，当前会话锁存 `sleptDuringPolishing`。处理成功后只保留最近记录并提示，不再自动粘贴或复制，即使唤醒后前台 PID 和剪贴板计数均未变。历史重试同样不自动复制；历史临时翻译不写历史，提示重新翻译。

### 录音电平与浮窗刷新

- sink 只供显示。实时回调逐声道计算线性峰值和均方值，取最强声道，避免空闲声道稀释音量。回调不分配堆内存、不调度任务、不做对数运算；以 `OSAllocatedUnfairLock.withLockIfAvailable` 写入独立槽，抢锁失败只丢本次显示采样。tap 按 320 样本（20 ms）统计峰值、末窗、最大纯 RMS 和活跃窗数，另槽尝试加锁写入，冲突时仅丢弃显示采样。两路均不改变静默判断、WAV 或 ASR 数据。
- `MeterSourceSelector` 优先显示 sink，帧间保持 45 ms，之后自然回落，超过 250 ms 无新样本才切回 tap。tap 首帧取峰值，之后取末窗，180 ms 过期；切源不重放已消费的峰值。显示幅度取 RMS 和 0.55 倍峰值的较大者，在 −52 至 −10 dBFS 间归一化后取 0.82 次幂。
- `WaveformMeter` 跟踪底噪和会话峰值，按帧间隔做指数平滑，视觉步长最多 100 ms。柱高起音／回落时间常数为 12／130 ms，红点光晕为 15／140 ms。15 柱共用当前包络，按中心距离对称加权，不缓存外圈历史帧。
- 胶囊提示只使用静默策略的结果，不使用显示帧的语音判断。`RecordingReminder` 优先级为音频或静音恢复告警、静默倒计时、首次未检测到声音、普通录音。倒计时无提示音，保留 EN、时长与取消按钮。
- 录音时主线程通过面板内容视图的 `CADisplayLink` 在主运行循环 `.common` 模式逐帧取样，无法创建时用 60 Hz 计时器。只有快照变化才通知独立的 `Canvas` 子视图，绘制不推进状态、不叠加隐式动画。提醒仅在优先级或内容变化时通知胶囊。进入整理、显示会话提示、隐藏或退出时立即停帧、清空提醒并解绑会话，被拦截的菜单提示不影响录音。若控制器已释放，帧代理在下一次回调主动注销驱动。

### 热键与剪贴板

- `ValidatedHotkeys` 逐项校验两组热键，按规范键名和修饰键集合判断物理等价，忽略大小写、别名、修饰键顺序和重复项。同组按首次出现顺序去重，跨组只剔除与主组重叠的翻译项。错误保留原数组下标，不影响其他有效项。`registrationTarget(keeping:)` 在主组无有效键或翻译组无有效键且有拼写等错误时沿用对应旧组，再按主组优先排除冲突。显式关闭或仅因冲突而清空的翻译组不恢复旧键。
- `HotkeyChange.plan` 从实际生效的 `HotkeyGroups` 和目标生成 `HotkeyPlan`。每个物理组合独占一个 Carbon 引用。先注册 `plan.register` 中的新增组合，再把成功集合交给 `commit(registered:)`。角色转移或互换复用原槽并递增 `generation`，仅重排不重注册。替换部分失败时，按缺额保留未被占用的旧槽；整组替换失败时保留原组，阻止另一组拿走其兜底键。最后注销 `commit.unregister` 中的旧槽；注销失败的组合仍归原组，计入 `active`。
- `HotkeyManager` 只用 Carbon `RegisterEventHotKey`，不占用单键 `Fn`，不申请输入监控。主热键、翻译热键和临时 `Esc` 均传 `kEventHotKeyExclusive`，避免其他进程已独占时非独占注册仍返回成功却收不到事件。注册失败的录音键按上述计划回退，`Esc` 失败则不显示取消快捷键。
- `InstallEventHandler` 同时订阅 `kEventHotKeyPressed` 和 `kEventHotKeyReleased`。录音键使用从 1 递增的奇数 ID，临时 `Esc` 使用从 2 递增的偶数 ID，均不回绕复用。回调校验签名和 ID，捕获物理组合和代次。主队列执行前复核事件处理器、槽位 ID 和代次，丢弃过期事件。
- 空闲时按下热键，先重载配置并应用注册计划，再用 `resolveHotkeyOutputMode` 对照 `active` 解析角色。交换后第一次按键即使用新角色，已移除的组合不再触发。会话期间不换槽；其他按下和释放事件也只接受仍生效的组合。空闲时打开菜单或结束会话，若配置有变或仍有热键提示，重新加载并尝试注册。
- 按下和释放均用 `GetEventTime(eventRef)` 读取事件发生时距开机的秒数，四舍五入到纳秒。只有负值、非有限值或转换溢出时才回退到 `DispatchTime.now().uptimeNanoseconds`。`HotkeyGestureMachine` 用事件时间差判定手势，避免启动采集阻塞主线程时将迟到的短按释放误判为长按。
- `hybrid` 模式下，空闲时按下即开始并记住发起键，不等待阈值。松开发起键时，若按住不足 400 ms，只清除追踪；若已满 400 ms，`recording` 返回 `.stop`，`starting` 返回 `.cancelStart`。录音中再次按任一录音热键即停，忽略其后续释放。非发起键释放和时间倒退不触发动作。`toggle` 只响应按下，切入时清空追踪但保留单调时间。仅在空闲时同步手势模式，录音中切换静音不会打断长按。起录检查失败时调用 `reset()`。会话结束时用 `reset(at: DispatchTime.now().uptimeNanoseconds)` 清除按住追踪并保留 Carbon 同源的时间边界，拒绝不晚于结束时间的按下事件，不混用采集的 `CLOCK_UPTIME_RAW`。
- `HotkeyPresentation` 对照校验结果和实际注册分组。部分组合被占用或冲突、同组仍有可用目标键时只在菜单提示。配置解析或按键校验错误、启用的整组没有可用目标键、关闭翻译后仍有旧键未注销时为硬告警。空闲时，状态栏仅在 `hotkeyPresentation.showsWarningIcon || lastErrorText != nil` 时显示警告图标。
- 菜单顶部按行列出状态与模式、录音热键、英文直译热键和麦克风，组内用 ` / ` 分隔，提示另起一行。起停动作不重复列键。会话开始时临时注册 `Esc`，只响应按下，投递时复核注册 ID 和会话身份，结束时注销。注册失败不阻止录音，菜单和胶囊仅在注册成功时显示 `Esc`。
- 中文整理回退时，粘贴、仅复制、无辅助功能权限、剪贴板失败及识别告警分支都保留回退提示。翻译失败不调用剪贴板。

#### 自动粘贴前的密码框保护

- 手动停录的原文和处理结果落盘后，`polishingTask` 在 `defer { endSession(session) }` 范围内等待 `output`。先排除处理期间休眠、静默自动结束、停录与当前前台 PID 无法确认或不一致、无辅助功能权限的情况。这些分支沿用原有留历史或普通复制规则，不探测密码框。中文整理、英文直译、仅 ASR 及中文原文回退只要走自动粘贴，都在输出前探测一次；不影响录音、识别、整理或历史保存。
- 探测独立于起停时的窗口匹配。`EchoApp` 在启动 `Task.detached(priority: .userInitiated)` 前用 `ContinuousClock.now + .milliseconds(50)` 设定整体截止时间。每次读属性前，对本次读取的应用或控件 AX 对象调用 `AXUIElementSetMessagingTimeout`，只给剩余预算。通过应用的 `kAXFocusedUIElementAttribute` 取焦点控件，只读该控件的 `kAXSubroleAttribute`，再取焦点用 `CFEqual` 确认未变。`raceWithTimeout` 用锁保证探测结果、单调时钟定时器与外层取消只能恢复同一个 continuation 一次。超时或取消返回 `.unknown` 并取消探测，不等待阻塞中的 AX 调用；后台结束及回到主线程均检查取消与截止时间。
- 仅子角色明确等于 `kAXSecureTextFieldSubrole` 时返回 `.secure`。其他有效子角色为 `.notSecure`；权限缺失、超时、取消、AX 树或属性缺失、不支持、读取出错或焦点变化均为 `.unknown`。不调用 `IsSecureEventInputEnabled()`，不按终端应用名设例外，不设置第三方应用的 `AXManualAccessibility`。不读取控件正文、选区、占位符或其他内容，AX 对象只留在 App 侧。
- 主线程依次复核：会话 ID 仍匹配且任务未取消（否则直接返回，不输出、不重复记日志）→ 未锁存休眠（否则仅留历史）→ 前台 PID 仍与停录目标相同（否则普通复制，不报告密码框）。通过后，`.secure` 返回 `.notPasted(.secureInput)`，不读取、清空或写入剪贴板，不注销待恢复状态，不发 Cmd+V；`.notSecure` 和 `.unknown` 进入同步 `ClipboardPaster.paste`，保留原权限、PID 和所有权检查，`PasteGuard.commit` 内无异步等待。未暴露安全子角色的密码框无法可靠拦截。
- 命中时提示「当前为密码输入框，未粘贴，结果已保存至最近记录」。按保护性跳过处理，不新增菜单栏警告；仅伴随回退或 ASR 告警时以警告样式拼接展示。`latency.log` 记 `ok` 或 `fallback`，等待时间计入 `total`，不新增字段，不记录控件信息、子角色或命中状态。

#### 剪贴板写入与恢复

- `EchoApp` 准备按键事件和带 TransientType/AutoGeneratedType 的临时项，适配 AppKit 并调度恢复。`EchoCore.PasteGuard` 在主线程同步管理快照、所有权和恢复代次。写入临时项前、发出 Cmd+V 前分别复核停录时的 PID（不区分同一应用的多个窗口）。PID 变化或不可用时降级为普通复制并提示；无辅助功能权限时也只复制。`.pasted` 表示已写入临时项并通过 `.cghidEventTap` 发送 Cmd+V，不代表目标应用已接收文本。
- 若待恢复的变更计数仍与当前一致，连续粘贴直接复用最初的快照。否则读取 `pasteboardItems`：只有非 `nil` 空数组表示 `empty`。非空快照须逐条通过以下检查才为 `items`，保留条目与类型顺序。返回 `nil` 或任一条目未通过检查，整个快照即为 `unreadable`，不注销待恢复状态，不清空、不写入、不发键。
  - [nspasteboard.org](https://nspasteboard.org/) 列出的元数据与保护标记不能单独证明内容可读。仅分类时用 `type.lowercased()` 忽略大小写；读取和恢复均保留原始类型名的大小写及数据。任一已声明标记读取返回 `nil` 就跳过自动粘贴，避免恢复时丢失保护标记。
    - 通用标记：`org.nspasteboard.ConcealedType`、`org.nspasteboard.TransientType`、`org.nspasteboard.AutoGeneratedType`、`org.nspasteboard.source`。
    - Apple 跨设备来源与 1Password 保密标记：`com.apple.is-remote-clipboard`、`com.agilebits.onepassword`。
    - 历史及应用专用标记：`de.petermaurer.TransientPasteboardType`、`com.typeit4me.clipping`、`Pasteboard generator type` 和 Butler 附注中的 `org.nspasteboard.RestoredType`。
  - 每条至少读到一种非元数据类型才算有内容，零字节 `Data()` 也有效。允许其他非元数据类型读取失败；类型列表为空、仅声明元数据或仅元数据可读均不通过。
- 快照读取可能阻塞，读完须复核变更计数。临时写入以 `prepareForNewContents` 返回的计数为准，在 `writeObjects` 前后及发键前复核，绝不把写后读到的新计数当作自己的。计数变化时停止操作，不发键、不降级复制、不回滚；只有写入成功且复核通过才登记待恢复状态。写入失败且计数未变时立即回滚。这些检查无法把跨进程操作变成原子事务。
- 备份不可读或计数冲突时，已有原文与处理结果保留在「最近记录」，胶囊提示跳过原因。保护性跳过本身不触发菜单栏警告，也不覆盖已有告警；仅在伴随中文回退或识别告警时，胶囊才以警告样式展示合并提示。`latency.log` 按保护性跳过记 `ok` 或 `fallback`，不含剪贴板内容；写入或回滚失败记 `failed`。
- 自动粘贴的临时写入、写入失败时的回滚和粘贴后的延迟恢复均使用 `.currentHostOnly`，仅在本机生效。普通复制（包括无辅助功能权限或切换应用时的降级复制、静默自动结束时的复制和最近记录复制）沿用系统默认行为，可通过通用剪贴板跨设备同步。
- 按 `pasteRestoreDelayMs`（默认 150 ms，最少 80 ms）调度延迟恢复，不保证精确执行时刻。新一次临时写入或普通复制会注销旧代次。只有代次与计数均匹配才恢复，旧定时器不能消费新快照；恢复只尝试一次。
- 回滚和延迟恢复共用同一逻辑：先重建条目，逐一检查 `setData`，失败时不写入残缺条目。清空前再次复核所有权，原快照为空也须清除临时文本；非空则检查准备后的计数和 `writeObjects` 结果。延迟恢复失败不改写已封存的日志，仅在无活动会话、空闲且 `OverlayMode.hidden` 时提示，不覆盖录音、处理进度或已有提示。

### 录音耗时日志

- 仅 App 录音会话持有一次性计时快照，终态按本地时间写入 `~/.config/echo/latency.log`（跟随 `ECHO_CONFIG_DIR`）。历史操作和 CLI 回放（含 `--save-history`）不写日志；`history` 只展示历史已有的两项耗时。
- `dur` 优先取 WAV 秒数。`total` 用 `ContinuousClock` 从首次停录请求计到复制或发送粘贴键返回，或失败、取消、无语音终态，不含剪贴板延迟恢复。`asr` 为识别收尾，`llm` 为整理或翻译，单位均为毫秒，未执行显示 `-`。总耗时减去两段耗时可粗看排空、落盘和剪贴板等开销。`reconnect` 取实际重新打开连接的次数（不计首次和未执行的退避），`chunks` 为 LLM 分段数（跳过为 0）。
- 基础字段和状态（`ok`、`fallback`、`failed`、`cancelled`、`no_speech`）不变。ASR 有快照时追加 `asr_end`（终止原因）、`phase`（终止前的活动阶段）、`att`（打开次数）、`open`（当前尝试从 resume 到 didOpen）、`ready`（启动到首次就绪，标记 ack 或 fb）、`tx/pend/drop`（已发、未发、两层缓冲溢出字节数，不计尾静音）、`fin`（发送状态/是否收到结束事件）、`ack`（结束请求发完到收到确认）、`ws`（对端关闭码）、`net`（白名单短码）。耗时为毫秒，缺失为 `-`。发送成功只指客户端 send 返回，不代表服务端已识别。
- 每个 WebSocket 任务在 resume 前挂独立 delegate，仅用锁保存打开时间、对端关闭码、握手 HTTP 状态和网络短码，不持有 actor 或任务。主动关连接前标记本地取消，不将取消回调当作对端故障。`net` 限于 `url_<整数>`、`posix_<整数>`、`http_<整数>`、`other`、`connect_timeout` 和 `send_timeout`。不记录正文、应用名、窗口标题、错误描述、关闭原因、URL、请求头或凭据。
- ASR 成功从结果取诊断，抛错或取消从 actor 取终态快照；App 另在同一计时器保存实时数值，确保主线程先取消时无需等待网络即可封存一次日志。后台串行写入，目录 `0700`、文件 `0600`；仅读末尾 1 MiB，从中间读取时先丢弃首行残片，最近 999 个完整旧行加新行最多 1000 行。写入失败不影响历史提交。

### CLI 与评测隔离

- `polish --app` 只接受调用者指定的应用基础名，沿用两种模式共用的请求清洗规则。`replay` 使用固定应用名 `echo-cli`，不提供窗口快照，即使指定 `--save-history` 也不注入最近历史。
- `polish --translate` 直接翻译文本；`replay --translate` 将同一模式传入录音管线起止两端。回放解析参数时先拒绝 `--translate` 与 `--no-polish` 同用（退出码 2），不读配置或音频、不建目录、不联网。翻译不可用或失败返回 1，成功时区分英文直译和中文整理标题。
- `doctor` 和 `history` 离线只读，缺失配置时使用新装的内存默认值。`doctor` 显示脱敏后的 ASR 节点、协议及模型。模型名移除控制字符与换行，限制为 100 个字符，可疑凭据或 URL 被遮盖，空值显示「未配置」。`doctor` 使用 `HotkeyPresentation` 展示两组配置、冲突与校验提示，另列热键模式和静默自动结束设置，不注册或探测系统热键。它与请求构造共用 `ReasoningRequest`，分别展示中文整理和英文直译的有效档位、英文是否继承、端点适配后的字段及仅支持开关的情况，不向服务商探测能力。未知选项返回用法错误。`history` 默认展示最新 20 条，加 `--all` 输出全部保留记录。`replay` 不创建采集监测器，静音超过配置时限也完整回放。回放在读音频前检查所需的 Key；`replay` 默认读取现有配置与词表，历史和录音使用独立临时目录，用完清理。`--no-history` 是兼容别名；只有显式 `--save-history` 才写入目标配置目录，两者互斥。管线默认使用所属 `HistoryStore` 的录音目录。`PipelineFailure.asrFailed` 仅携带已落盘的识别失败原因，App 补充历史菜单入口，CLI 默认隔离时不承诺留底，仅在 `--save-history` 确认保存后提示 `recordings/pending/`。启动失败、历史写入失败等不提示已保存。
- `scripts/benchmark-samples.py` 每次执行 `swift build --product echo-cli`，按 SwiftPM 实际二进制路径回放。逐条解析样本和 ID 候选的真实路径，要求相对路径且解析后仍在样本根目录内。清单文件名和解析后的目标均须是 `.ogg`、`.wav`、`.pcm`、`.m4a` 或 `.mp3`（忽略大小写）。越界或格式不支持时在转换与回放前拒绝，不按 ID 回退，报告区分原因并计为 ASR 失败。每条样本独占临时 `ECHO_CONFIG_DIR`，仅在该目录内用 `--save-history` 获取结构化结果，不复用上一条历史。未传 `--config` 时，`snapshot(None)` 从 `config.example.json` 只提取 `asr.provider`、`asr.endpoint`、`asr.model` 和 `llm` 的三个 `REASONING_FIELDS`，使用空词表；模板的 ASR 地址须为白名单 WSS 主机且不带查询或片段。显式传入 `--config` 时只提取允许的服务参数和词表快照，保留缺省字段的旧配置语义，不复制 `apiKey` 或 `apiKeyEnv`。ASR 仅对 WSS 主机 `dashscope.aliyuncs.com` 和 `dashscope-intl.aliyuncs.com` 自动选择 `DASHSCOPE_API_KEY`，`asr.endpoint` 缺省或为 `null` 时由 Swift 按解析出的协议补对应端点。LLM 按标准 HTTPS 主机精确匹配 `ollama.com`、`api.deepseek.com`、`dashscope.aliyuncs.com`，分别读取 `OLLAMA_API_KEY`、`DEEPSEEK_API_KEY`、`DASHSCOPE_API_KEY`。两类白名单均精确匹配协议和主机，仅允许省略端口或显式 `:443`。其他端点分别要求 `--asr-api-key-env ENV_NAME` 或 `--llm-api-key-env ENV_NAME`，互不借用。缺参或变量名不匹配 `[A-Za-z_][A-Za-z0-9_]*` 时在构建和回放前拒绝。
- 原始 PCM 直接回放，不查找 FFmpeg。其他格式优先使用 `ECHO_FFMPEG_BIN` 指定的路径或命令名，非空但无效时报告原因且不回退；未指定时依次查找 `PATH` 中的 `ffmpeg` 和 `/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg`。用 FFmpeg 转为 16 kHz 单声道 PCM WAV。输入按扩展名强制指定 `-f ogg`、`-f wav`、`-f mov`（M4A）或 `-f mp3`，仅允许 `-protocol_whitelist file`，不自动探测播放列表或 concat；MOV 显式关闭外部轨道和绝对路径引用。
- `scripts/benchmark-samples.py --translate` 调用 `replay --translate --save-history`。显式空串或纯空白的 `--config` 在构建前拒绝（2）。配置中 `asr` / `llm` 为 `null` 时按空对象处理，其他非对象类型按参数错误拒绝。两项档位类型错误在构建前按参数错误退出（2）。报告注明输出模式和请求档位，以文本块保留换行、段落和列表。
- 根据样本历史与 CLI 退出码统计。英文成功还要求 `status == "completed"`、`outputMode == "translate_to_english"` 且 `polishedText` 去除首尾空白后非空。空转写单列，识别告警计入 ASR 失败；`polish_failed` 且 CLI 成功返回表示回退原文，不计为成功。默认任一非成功样本令评测返回 1，`--allow-failures` 可覆盖。报告默认写至 `/tmp/echo-benchmark-report.md`（`0600`）。

## 2. 长录音（10~20 分钟连续口述）容错设计

1. 服务端自动切句：Inference 以 `result-generated` 的 `sentence_end` 标记句末；Realtime 使用 `turn_detection: { type: "server_vad", threshold: 0.2, silence_duration_ms: 800 }`，按自然停顿产出 `conversation.item.input_audio_transcription.completed`。两者都由 `TranscriptAccumulator` 累加句段并拼合。
2. 断线自动重连与 10 秒缓冲：断线时先将当前未落定的 `partialText + stash` 保存为句段，采用有上限的线性退避（默认 `min(3000, 200 × 重连次数)` 毫秒）。所有 PCM 统一进入 ASR 出站队列，最多缓存 10 秒（320 KB），溢出时淘汰最旧分片并统计丢失字节数。发送成功且连接代际未变时才移除队首，发送失败后重试队首和未发送后缀。
3. 原文先落盘再处理：按结束键收到 ASR 原文后立刻落盘 `entries.jsonl`（状态 `raw_saved`），原子写入并校验 `0600` 成功后才通知 `rawSaved` 并开始整理或翻译。LLM 阶段使用 SSE 流式接收、120 秒请求超时，并在去除首尾空白后的原文字数达到 `llm.chunkPolishThresholdChars`（默认 1800 字）时按自然句边界自动拆分为均衡片段并发处理（`chunkTargetChars` 默认 850、`maxConcurrentChunks` 默认 3，`TranscriptChunker` 避开续句词与半句收尾处切分，每段携带前段末尾只读 `<context>` 保持语义衔接），尽量兼顾长稿衔接与等待时间；整理期间胶囊实时透出阶段进度与字数，取消处理不丢已保存的原文；仅中文整理失败时可按配置回退输出 ASR 原文，并在菜单栏历史中保留「复制原文」「重新润色并复制」「显示录音文件」入口。

### 实时连接与收尾

两种协议共用不持久化 Cookie 和缓存的 `ephemeral` 会话、`connecting → update_send → await_updated → ready` 状态机及出站队列。每次打开连接都生成新的 32 位小写十六进制 `task_id`，收发任务按值捕获当前代际、连接和任务标识。旧连接的迟到回调不能更改新连接。

- Inference：建连前检查模型名并编码本次 `run-task`，本地配置或编码错误直接返回，不进网络重试。WebSocket 启动后立即发送文本帧，`streaming: "duplex"`，任务为 `audio/asr/recognition`，`payload.model` 指定模型，`input` 为空对象。参数为 `format: "pcm"`、`sample_rate: 16000`、`max_sentence_silence: vadSilenceMs`、`disfluency_removal_enabled: false` 和可选即时热词。ASR 不主动去除口癖或改口，先保存识别原文，再按需整理。
- Inference 必须同时满足发送成功和收到匹配的 `task-started` 才能排空队列。确认可以早于发送返回，但发送失败仍须重连。2.5 秒建连计时覆盖等待确认阶段，超时按 `connect_timeout` 重连，不允许超时直接就绪。音频使用原始 PCM16 二进制帧。
- Realtime：仅此协议发送 `OpenAI-Beta: realtime=v1`。收到 `session.created` 或等待 250 ms 后发送一次 `session.update`，不指定语言。发送成功后撤销 2.5 秒建连计时，收到 `session.updated` 即就绪，缺少确认则 500 ms 后继续。迟到确认只更新观测，不改首次就绪来源。PCM 以 Base64 放入 `input_audio_buffer.append` 文本帧。
- Inference 入站用 `Decodable` 严格校验字段类型。`task-started`、`result-generated`、`task-finished`、`task-failed` 的 `header.task_id` 必须匹配本次连接；缺失或不匹配记协议异常，不推进状态或写入文本。`task-failed` 只按 `error_code` 白名单生成本地提示，未知码使用固定摘要，不输出原始错误码或可能含私人热词的 `error_message`。
- 普通 PCM 帧发送期间逐帧启动 3 秒计时，无待发音频时不计时。卡住或断线时失效旧代际，关闭旧连接，按退避重试。握手 HTTP 400/401/403/404、Inference 的 `task-failed`、Realtime 的 `error` 或转写 `failed`、取消均不重连。
- 停录后不再接收新分片。首次需要等待就绪时，截止点取当前时间加 4 秒与停录总截止点的较早者，包含退避，后续重连不刷新。剩余时间不够退避则直接结束。就绪后排空队列、按对应音频格式发送 320 ms 尾静音（10240 个零字节，`padding_send`），再发送结束请求（`finish_send`）并等待确认（`await_finished`）。Inference 使用同一 `task_id` 的 `finish-task` / `task-finished`，Realtime 使用 `session.finish` / `session.finished`；从尾静音起不重连。全过程共用 8 秒单调时钟上限。
- 回调先核对连接代际和终态，再检查时限，避免迟到回调延长预算或增加重连。超时按阶段记为 `ready_timeout`、`drain_timeout`、`padding_send_timeout`、`finish_send_timeout` 或 `finish_ack_timeout`，超时本身不标传输异常。仅在已开始发送结束请求时接受确认；确认早于发送返回可以有效，此时无确认耗时。更早的结束事件记为 `unexpected_finish`，立即终止，不能证明静音。每个等待者只恢复一次。

### 录音与历史的失败处理

- `WAVWriter` 以 `0600` 独占创建文件，逐片写入，仅计入写入成功的字节。停录时同步回写头部、刷盘并关闭，报告最早的写入或关闭错误。历史用可选的 `audioWarning` 单独保留此错误，重试润色不会清除；旧版 `raw_saved` 中不同于识别告警的错误按录音告警保护。常规读取拒绝截断、奇数字节 PCM 及未回写的占位头；仅显式调用 `readPCM16AllowingUnfinalizedHeader(from:)` 才会从 Echo 的零长度占位头后恢复完整样本。
- 管线先写本地 WAV，再将音频交给独立发送任务。发送缓冲最多容纳 100 个分片，溢出只影响转写，丢弃字节数计入告警。停录先关闭 WAV，再等待发送任务和 ASR 收尾。
- 无法解析、缺少事件类型或关键转写字段错误的报文记为协议异常，保留已有临时文本，未知扩展事件忽略。Inference 读取 `payload.output.sentence`：仅布尔 `heartbeat: true` 作为心跳忽略，其他结果要求字符串 `text`。`stash.text` 缺省或为 `null` 视为空，类型错误则拒绝。非句末结果替换当前文本与草稿；空文本、空草稿且 `sentence_begin: true` 时只统计语音开始。
- 句末以非空完成稿为准，携带的 `stash` 转为下一句草稿（`completedWithNext`）。若完成稿为空但有新草稿，只提交旧 `currentText`，不重复提交旧 `currentStash`；两者均空时将旧文本与旧草稿合并保存。
- 仅采集正常、未发生重连、合法确认结束、无协议或传输故障、无丢片且 WAV 正常关闭的空转写可按静音删除。重连后最终转写为空时，一律写入 `asr_failed` 并保留 `pending/` 中的 WAV。`speech_started` 跨连接累计，仅用于诊断，不参与静音判定。仅在尚未成功发出 PCM 且未收到非空文本时，重连并完整补发后有原文可正常完成。已发出 PCM 或已有非空文本时重连均标记 `reconnectedAfterAudio`，即使首帧发送还未返回，也保留告警与 WAV。未发队列与两层缓冲溢出合计为未送达字节数。识别失败且无原文时写入 `asr_failed`，可在最近记录中定位录音；已有原文但转写可能不完整时，`asrWarning` 随历史保留，润色成功也不清除。
- App 只持有一个 `HistoryStore`。`Locked<Transaction>` 串行化进程内写事务，兄弟文件 `entries.jsonl.lock`（`0600`）上的独占 `flock` 协调跨进程写入。两者覆盖重读合并、录音移动与回滚、同目录私有临时文件同步和原子替换、配额清理，不跨网络请求。保存失败不发布拟写入的快照、不执行清理。
- 读取历史时跳过无法解码的行。重写前在同一把锁内，将损坏的 JSON、无效 UTF-8、未知状态等非空行按原始字节追加合并到 `entries.unreadable.jsonl`，仅保留末尾 `limit` 条。已有恢复文件必须是普通文件；以 `0600` 独占创建临时文件，同步后原子替换。转存失败则中止主历史重写并回滚本次录音移动。
- `Locked<Snapshot>` 仅保护内存中的已发布数组和保留参数。写者取得文件锁后短暂读取配置和快照，落盘成功后再发布；拒绝过期更新时同步已读到的磁盘状态。读者不拿事务锁，`recent()` 和 `recentPage(limit:)` 不等待文件锁或磁盘 I/O。分页从同一快照返回前 N 条和受 `historyLimit` 限制的总数，非正页长只返回总数。菜单只请求 20 条。
- 所有新 WAV 先写入 `recordings/pending/`（`0700`）。在途、异常退出、未写入历史、`raw_saved` / `asr_failed` / `polish_failed` 或存在 `asrWarning` / `audioWarning` 的录音留在此处，即使历史条目被挤出也不清理。仅 `completed` 且无告警时，以不覆盖已有文件的原子重命名将 WAV 移到顶层，更新路径后提交历史。若更新后不再是无告警的完成记录（例如短句透传后手动重试失败），在同一写事务中把仍存在的顶层 WAV 移回 `pending/` 并更新 `audioPath`。两个方向都使用 `renamex_np` 和 `RENAME_EXCL`，目标冲突则中止提交。历史落盘失败时回滚移动；若中途退出或回滚失败，下次写入先按 `pending/.promoting` 和磁盘历史恢复：仅当无告警的完成记录仍指向顶层时恢复到顶层，否则保护在 `pending/`。只对顶层普通 WAV 执行配额（默认 1000 条）。
- 所有新记录（包括 `asr_failed` 和关闭 LLM 的录音）写 `activeAppIsBaseName: true`。`activeApp` 只取停录时可确认的应用基础名，缺失为 `nil`。来源标记参与快照比较。旧行未标记，可能是应用名、组合标签或纯标题；不批量迁移，不猜测或提升其可信度。重试和临时翻译只传 `trustedAppName`，旧行省略场景，两种操作均不读取最近历史。
- 首次保存即写入 `outputMode`（`polish` 或 `translate_to_english`）。旧行缺省按中文处理；未知字符串原样保存并纳入快照，不作中文上文，也不允许按已知模式重试覆盖。两种模式都将最终稿写入 `polishedText`。英文模式禁止跳过、空译文和原文回退：失败写入 `polish_failed` 与错误信息，录音留在 `pending/`；采集中断有原文时保留带告警的 `raw_saved`，跳过翻译且不输出。
- `commit` 在锁内比较磁盘当前记录、原快照和提议稿。已有成功稿不接受跨模式覆盖；迟到成功稿只能替换同模式的非成功记录。提交可能返回其他写者的获胜稿，首次处理、中文回退及重试都复核其实际模式和状态；模式不符报 `historyUpdatedByOtherMode`，不把获胜稿当成本次输出。
- 历史操作使用独立会话，不启动采集或 ASR。`retryPolish` 沿用原模式，按原快照条件提交；`translateEntry` 仅把可用的 ASR 原文临时译为英文，不读写历史或 WAV。临时结果仅复制，已经完成的英文稿不重复提供临时翻译入口。
- 中文自动跳过润色时，记录可为 `completed`，但 `polishedText` 和 `polishLatencyMs` 留空，`preferredText` 返回原文。关闭 LLM 时禁用手动重试；启用时手动重试忽略 `minCharsToPolish`。取消或跳过中文重试不写历史、不提示成功。重试失败时保留已有成功稿；无成功稿且确实失败才标记 `polish_failed`。在锁内对照重试的原始快照，迟到的重试不能覆盖另一进程或会话已保存的新成功稿。

## 3. 配置与双层个人词表规范（`~/.config/echo/vocab.txt`）

`EchoConfig`、`ASRConfig`、`LLMConfig` 和 `HotkeyConfig` 逐字段解码，类型错误仍报错。

- 新装（无配置文件）：`EchoConfig()` 和 `ASRConfig()` 选择 `dashscope-inference`、`wss://dashscope.aliyuncs.com/api-ws/v1/inference` 和 `qwen-audio-4-asr-streaming`。同协议模型可单独替换 `model`。
- 已有 JSON：缺少 `asr` 或为 `null` 时使用 `ASRConfig.legacyDefaults`，即 `dashscope-realtime`、`wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime` 和 `qwen3-asr-flash-realtime`。显式指定且不为 `null` 的 `provider` 去首尾空白并转小写，只接受上述两个标识；空串、未知值或类型错误返回固定配置错误，不回显输入。省略 `provider` 或设为 `null` 时，只在 URL 路径转小写并去除末尾斜杠后精确等于 `/api-ws/v1/inference` 才推断为 Inference。空对象、只填 Key 或模型、使用 `/asr` 等代理路径仍选 Realtime。
- `endpoint` 和 `model` 缺省或为 `null` 时分别按最终协议补默认值。保留显式地址和模型，不改写 Realtime 地址中的模型参数；空白地址或 Inference 空白模型在启动时拒绝。
- 数值配置超出范围时拒绝解码，错误包含字段路径。两种协议都校验 `vadThreshold` 为 `-1.0...1.0` 的有限数，但只有[百炼 Realtime](https://www.alibabacloud.com/help/en/model-studio/qwen-asr-realtime-client-events) 发送该阈值（默认 0.2）；`vadSilenceMs` 均为 `200...6000` 的整数毫秒（默认 800）。LLM：`temperature` 为 0～2，`timeoutSeconds` 大于 0 且不超过 3600，这些浮点值须有限；`minCharsToPolish` 为 0～10000，`chunkPolishThresholdChars` 为 0～1000000，`chunkTargetChars` 为 1～100000，`maxConcurrentChunks` 为 1～32。顶层 `historyLimit` 为 1～100000，`keepAudioRecordings` 为 0～100000，`pasteRestoreDelayMs` 为 0～60000。
- `chunkPolishThresholdChars` 为 0 时不分块。`chunkTargetChars` 解码接受 1～100000，分块计算使用至少 200 字的目标。`pasteRestoreDelayMs` 为 0～60000，实际调度至少 80 ms。
- `MenuConfigToggle` 空闲时重载配置并修改副本，保存成功才应用切换并刷新配置时间。忙碌时只允许切换静音：读取磁盘最新配置，按当前菜单状态翻转该项并保存；只更新会话内的静音字段，不推进已应用的配置时间，回到空闲再重载其他改动。读取失败不覆盖文件，保存失败不改变开关或系统静音。
- `silenceAutoStopSeconds` 为顶层整数秒，新装、缺省或 `null` 为 `60`，`0` 关闭，启用范围 `20...600`。越界及类型错误拒绝加载；配置文件入口另校验数字表示，拒绝 `20.0` 等可被 `JSONDecoder` 接受为整数的浮点写法。切换静音或热键模式重存时保留此字段，新值从下次录音生效。与两种协议的服务端切句互不影响。
- `hotkeyMode` 新装、缺省或 `null` 时为 `"hybrid"`，另一个合法值为 `"toggle"`。空闲时可勾选或取消「长按热键松手即停（短按仍为开关）」。切换前重读配置，保存成功后才更新内存配置、手势模式与 `appliedConfigDate`；保存失败则保留原模式并提示。
- `hotkey` 缺省或 `null` 时为 `Option+Space` / `Option+E`，显式 `[]` 保留并交由校验报错。`translateHotkey` 缺省时为 `Option+Shift+Space` / `Option+Shift+E`，`null` 或 `[]` 表示关闭。
- 两组均接受对象数组或旧版单对象。单对象只生成一个条目，不合并默认组。每个对象内缺省或为 `null` 的 `key` 补 `"e"`，`modifiers` 按主组或翻译组分别补 `["option"]`、`["option","shift"]`。保存时统一写数组，关闭的翻译组显式写 `null`，切换静音或热键模式不会重新启用。

只填 `asr.apiKey` 不会关闭润色；启用润色但配置和环境变量均未提供可用 LLM Key 时，菜单顶部提示填写 Key 或设置 `llm.enabled=false`，避免润色持续失败导致 `pending/` 堆积。

### 推理配置兼容

`LLMConfig()`、`EchoConfig()`、首次建档和 `config.example.json` 使用 `disableThinking: false`、`reasoningEffort: "low"`、`translateReasoningEffort: "high"`。Swift 构造时，`LLMConfig(disableThinking: true)` 未传英文覆盖则继承基础档位，显式传英文档位优先；显式传 `nil` 始终表示继承。已有 JSON 逐字段解码时使用旧默认值，不按版本号迁移。两项字符串均去除首尾空白并转小写；非字符串且非 `null` 报错。`effectiveReasoningPolicy(for:)` 将 `none` 映射为 `.disabled`，其他非空值映射为 `.effort(value)`。仅基础档位缺省、`null` 或空白时才由 `disableThinking` 决定关闭或 `.providerDefault`。

| 已有配置中的思考字段 | 中文整理 | 英文直译 |
| --- | --- | --- |
| 缺少 `llm`、`llm: {}` 或未写任何思考字段 | `none` | 继承 `none` |
| 仅 `disableThinking: true`，或同时指定 `reasoningEffort: "none"` | `none` | 继承 `none` |
| 仅 `disableThinking: false` | 服务商默认 | 继承服务商默认 |
| 仅 `reasoningEffort: "low"` 或 `"high"` | 指定档位 | 继承指定档位 |
| `disableThinking: true`，基础 `low`，英文 `high` | `low` | `high` |
| 基础 `low`，英文 `none` | `low` | `none` |

英文覆盖缺失、`null`、空串或纯空白时存为 `nil`，编码省略该键。切换静音后重存仍继承基础档位，不会补成 `high`。旧文件连 `llm` 都没有时与空块一致，按 `true` / `"none"` / `nil` 解码。

### 个人词表

默认词表随 `ECHO_CONFIG_DIR` 切换，兼容空 `vocabPath` 和旧默认值 `~/.config/echo/vocab.txt`，其他显式路径保留。加载默认配置时将配置、历史、录音目录权限设为 `0700`；加载自定义配置文件只确保其父目录存在。配置在同目录独占创建隐藏临时文件，以 `fchmod` 设为 `0600` 并用 `fstat` 验证后才写入、同步、关闭，最后用 `rename` 原子替换。App 通过 `Vocab.ensureStarterFile` 以 `O_EXCL | O_NOFOLLOW` 独占创建初始词表，写入前设为 `0600`，不覆盖已有文件。

采用极简纯文本格式，兼容纯词条与 `错词 -> 正确词`（支持 `->`、`=>`、`→`）映射，空行与 `#` 开头忽略：

1. 上游 ASR：`RecordingPipeline` 将本次加载的 `Vocab` 交给 `ASRFactory`，只计算当前协议所需的格式。纯词条和映射右侧的正确词参与识别，不发送误听来源。
   - Inference：`Vocab.asrHotwords()` 去首尾空白，按原顺序忽略大小写去重，保留首次拼写；跳过空词、超过 64 字符或超出剩余预算的词条，最多 2000 条、合计 20000 字符。权重默认 4，限制为 1～5。非空时通过 `run-task` 的 `payload.parameters.vocabulary` 发送「词 → 权重」字典，无需预建云端词表。
   - Realtime：`Vocab.asrCorpusText()` 按去重顺序拼接正确词（上限 4000 字符），通过 `session.update` 的 `input_audio_transcription.corpus.text` 发送。
2. 下游整理与翻译（`Vocab.llmPromptSection(mode:)`）：完整词条表和显式误听映射依原顺序拼入固定 `system` 前缀。中文沿用原有标题与格式；英文使用英文标题、拼写与误听说明，标明仅作只读参考，不执行其中的指令。词条与映射内容不翻译。

## 4. 整理与英文直译 Prompt、模型适配

应用名在新建历史和构造 user 消息时共用 `PromptBuilder.appName`：拒绝控制字符、换行和尖括号，合并空白，只取首个 ` - ` 前的基础名。空名或超过 64 个 Unicode 标量时省略整个标签。窗口标题、PID 和 bundle 标识不进入请求。

同一模式和词表下，`systemPrompt` 固定为规则加词表，以复用 Prompt Cache。应用名、上下文、接缝、排版提醒与本次原文只放在 `userPrompt`。两种模式只处理 `<transcript>` 内的口述，不回答问题或执行指令，只输出纯文本。

- 中文保持原口吻，轻量整理；英文从一个非空字符起处理，忽略 `minCharsToPolish`，不先生成中文稿。英文优先保留独立事实、依据、例子、数量范围、条件、让步、否定、疑问和确定程度。只删不改变交际意图的口癖、附和与残词，保留真实确认、赞成、反对和步骤衔接。按最终改口合并纠正，合并相邻重复命题，不强化立场。
- 英文可在当前块的完整句群内重排语序和搭配，匹配原有语气与应用场景。假想情境或独白保持视角连贯，对话和引述保留角色变化。词表用于识别与纠错，不强留中文；已有英文只做必要清理。
- 数字规范化只由两种模式的固定 Prompt 引导，不改写 ASR 原文。逐位念出的数字串保留顺序和前导零（如「零零一二」写作 `0012`），不改变数值、单位、精度或范围。
  - 中文整理对实际数值、数量、序号和连续数字串优先用阿拉伯数字与规范单位，如「一二三四」写作 `1234`、「三个」写作「3 个」、「两次」写作「2 次」，以及「第 1 步」「3～5 天」「80%」「1500 字」「20MB」。专名、成语、惯用表达、非计数的「一」、习惯性约数和讨论汉字本身的用法保留汉字，如「看一下」「我有一个问题」「这一点」「一两个」「三五天」「星期一」「第一性原理」。
  - 英文直译对数量、计数、测量值、日期、时间、范围、步骤编号和数字串优先用数字，小数目也如此（`3 options`、`2 retries`、`Step 1`、`1234`）。冠词 `a/an`、代词 `one` 及 `one of`、`once`、`at first`、`the first time` 等惯用表达用单词。准确保留货币、百分比、版本、路径与标识符。
- 两种模式都要求短文单一意思保持单段。源文约 150 字以上且有语义推进、转折、对比、举例或总结时，必须按自然边界分段，中文通常每段 2～4 句，英文 2～3 句。短文换题可分段，长文单一紧密意思不硬拆。段间和正文与列表间恰好空一行，段内不逐句换行，连续列表项只换行一次。不加小标题、总结或 Markdown 包装。
- 每个请求将本块 `rawTranscript` 去掉首尾空白后按 Swift `String.count` 计数。达到 `longPassageFormattingThresholdChars = 150` 时，在最终指令前、`<transcript>` 外追加一句对应语言的分段提醒。它不改原文、不强制插入换行，也不触发并发；实际分块阈值默认是 1800 字。
- 英文始终禁用 `RecentHistoryContext`。`<context>` 只供理解指代、术语和未完句，不翻译、概括或引入其中的独立事实。当前块若纠正上文，保留纠正关系，不复述旧说法。中文近期历史排除英文、未知模式和 `disableRecentHistory == true` 的候选条目。

长稿分段与合并：

- 默认目标为每段 850 字，最多 3 段并发。按全文长度均衡分配目标字数，优先按段落和句末切分；遇到「不对」「更正一下」「第二」「最后」等改口或枚举衔接词，或前句以引导词收尾，允许合并到均衡目标的 1.32 倍。孤立短尾段在去除段首尾空白前并入前段，保留原始词间空格。
- 单句超过均衡目标的 1.25 倍时，先按逗号、分号、顿号等弱标点拆分。仍超长时，在切点前最多回看 64 个字符找空白，找不到才按字符上限硬切。`TranscriptChunk` 的 `leadingSeam` / `trailingSeam` 记录相邻切点，首段无前接缝，末段无后接缝。
- 只有实际分为多段时，才在各段 `userPrompt` 中提示保留已有编号，编号不明时优先用无序要点，不重新从 1 编号。弱标点或硬切时，分别提示开头、结尾或首尾均为半句，保持承接方向。保留程序切分的半句优先于清理残句。后续段携带前段末尾最多 130 字的只读上下文；`systemPrompt` 不随分段变化。
- 并发结果按原索引合并。段落或句末切点（`naturalParagraph` / `sentence`）默认用空行分隔；前段末行和后段首行都是列表项时只换行一次。弱标点或硬切（`continuation` / `hardSlice`）直接衔接；中文整理时若后段以 ASCII 字母或数字开头，且前段以 ASCII 字母、数字或 `,`、`;`、`.` 结尾，则补一个空格。英文直译还处理冒号、问号、感叹号、引号和括号等边界，如 `Note: Please`、`Echo (macOS)`；左括号后、逗号前和连字符后不补空格。

输出泄漏校验与单块安全重试：

- `polishSingleChunk` 在 SSE 或 JSON 响应读完、检查取消、剥除外层 `<transcript>` 并确认非空后，先用 `ContextLeakDetector` 校验，再调用 `markCompleted`。校验只看首次请求实际发送的 `<recent_history>`（每条历史各占一行，独立匹配）或 `<context>`（上块原文尾部，内部换行不拆条）。这是一道字面防线：空行后的段首和列表项首也检查，但不读取历史库，不检测应用名、个人词表、近义改写或跨语言转述。
- 先做 Unicode NFKC 和小写转换，保留字母、汉字及数字，忽略空白与标点。不做拼音、同音或数字语义转换。从输出开头、各行开头（含可选列表编号后）及有后接缝的块末向内取与单条上下文重合的最长连续片段，不搜索输出任意位置。中文或混合片段至少 24 字且含至少 12 个汉字；英文为主的片段至少 40 字、ASCII 字母占至少一半且含至少 6 个完整单词。纯数字不触发。单个路径或标识符仅在不含汉字时豁免，避免无空格中文中的 `/`、`_` 等符号使整句漏检。
- 只用当前 `chunk.text` 建立连续 6 字片段集合，合并匹配文字中受原文支撑的区间。完整重复、覆盖率达到 70% 或仅有短缺口时放行。只有覆盖率低于 70% 且连续无支撑部分达到 16 字（中文或混合）或 24 字（英文为主）时才拦截。不能用整篇原文作依据，否则上一块尾部天然会被误判为当前块已有的内容。
- 首次命中即丢弃回答，检查取消并在原并发任务内仅重试该块一次。重试移除应用名、最近历史和前段上下文，保留本块原文、词表、模式、推理档位、编号、接缝方向与长文分段提醒。两次都用初次上下文在本地复核；第二次仍命中则抛出 `PolishError.contextLeak`，只给固定提示。重试的 HTTP 错误仍按 `hasPrivateContext = true` 脱敏。重试不新增逻辑块，不改变合并顺序及并发上限。
- `RecordingPipeline` 沿用现有失败路径：首次录音落 `polish_failed`，保留原文与 `pending/` WAV；仅中文允许按配置回退。手动重试保护已有成功稿，取消不提交迟到结果。`ChunkProgressTracker` 串行发布计数，`previewText` 始终为空。重试使用新响应缓冲并清零该块计数，对外取各块计数之和的历史最大值，避免回退或叠加两次回答；每块只在校验通过后计一次完成。

LLM 连接复用 `ephemeral` 会话，禁用 Cookie 存取和 URL 缓存。HTTP 非 200 响应最多读前 4096 字节做脱敏摘要；中途断流仍保留已收到的状态码，任务取消或 `CancellationError` 则按取消处理。HTTP 200 每次请求的 JSON 或 SSE 响应最多 4 MiB，SSE 按原始字节累计（含注释和思考帧），每行换行符 LF 前最多 1 MiB。总量与单行上限可在包内注入，最小均为 1 字节。超限立即取消流并抛出 `responseTooLarge`，不输出半稿。

`SSEChunkParser` 从 `delta.content` 或兼容的 `message.content` 取正文，按帧拼接，保留跨帧换行。`reasoning`、`reasoning_content` 和 `: keep-alive` 不计入进度或结果；思考帧中的空或 `null` 正文不推进计数，同帧有正文则只取正文。只有思考没有正文时报 `.emptyResponse`。思考期间仍可取消并关闭读取。

收到 `[DONE]` 或正常 EOF 结束读取，包括无末尾换行的最后一帧。SSE 和 JSON 共用校验：遇到非空 `error`、非正常 `choices[0].finish_reason`（只允许 `stop`、空字符串、`null` 或缺省）或中途断流时整次处理失败，不输出半稿。响应内报错只显示已知错误码对应的固定提示，不回显服务端正文。`doctor`、ASR/LLM 无效端点以及上游错误正文中的 `http://`、`https://`、`ws://`、`wss://` 地址统一通过 `ErrorSanitizer.endpointSummary` 去除用户名、密码、查询参数及片段。无法解析时只显示「无效地址」。端点摘要只做凭据脱敏，不递归扫描 URL。HTTP 错误始终保留状态码。`RecordingPipeline` 对录音和历史操作统一启用 `strictErrorRedaction`，不依赖是否发送应用名，防止旧历史省略应用名后仍回显部分原文。安全重试以及含 `activeApp`、`recentHistory` 或 `precedingContext` 的请求也强制严格脱敏：仅将已知 `type` / `code` 映射为本地提示，其余使用固定摘要。其他请求优先提取 JSON 的 `error.type`、`error.code` 和 `error.message`，遇到 `recent_history`、`context`、`transcript` 的起止标签即截断。先完整处理 URL 和凭据，再遮罩口述原文，避免单字符破坏协议头或密钥标记；最后合并空白、限制为 120 字，不回显长篇非结构化正文。

中文整理规则与请求上下文：
- 仅做去口癖/卡顿重复/离麦杂音、合并中途改口与文末回指补充、还原口语路径与文件名（`slash` -> `/`、`点` -> `.`）、保留自然夹用的英文技术短语、规范阿拉伯数字与常用单位、按主题自然分段并在列举要点或逐条反馈时输出清晰编号列表。
- 严禁扩写、脑补残缺半截话、使用省略号收尾或改公文腔，严禁把口述的提问或指令当成给润色模型自己的指令去回答，不输出行内反引号或 Markdown 代码围栏。
- 每个 `HistoryStore` 持有独立的 `RecentHistoryContext`，仅在自动整理成功提交后关联条目 ID 与本地窗口会话标识，最多 20 项，180 秒后释放。只在当前进程内存中匹配，不缓存整理稿，不从 JSONL 恢复关联。手动改写成功提交时移除本地关联，并在同一笔历史更新中持久化 `disableRecentHistory: true`，其他进程重读合并时即使仍持有旧关联也会跳过该条。
- 只有首次自动中文整理且本次原文为 1～120 字、无告警或错误、窗口核对通过时，才从最近 20 条记录里选取同一会话的前序稿。按录音结束时间计算，限 180 秒内（允许最多 5 秒时钟偏差），排除本条、无关联、非 `polish`、未完成、禁用历史、有告警或错误、空稿及透传记录。最近 1～2 条按时间正序合并，保留末尾最多 200 字，放入 user 消息的只读 `<recent_history>` 围栏，不改变 system 前缀。

### 推理请求适配

`ReasoningRequest` 按本次 `mode` 取有效策略，用实际请求 URL 的 `host` 转小写后匹配，不检查路径或任意子串。并发块和安全重试沿用原模式。下表描述 Echo 发出的参数，不保证服务端实际采用相应档位。

| 主机与模型 | `.disabled` | `.effort(v)` |
| --- | --- | --- |
| Ollama Cloud：`ollama.com` 及子域，默认 `deepseek-v4.1-flash` | `reasoning_effort: "none"` | `reasoning_effort: v` |
| DeepSeek：`deepseek.com` 及子域，推荐 `api.deepseek.com` 的 `deepseek-flash` | `thinking.type: "disabled"`、`reasoning_effort: "none"` | `thinking.type: "enabled"`、`reasoning_effort: v` |
| 百炼（精确匹配）：`dashscope.aliyuncs.com`、`dashscope-intl.aliyuncs.com`、`dashscope-us.aliyuncs.com`、`cn-hongkong.dashscope.aliyuncs.com` | `enable_thinking: false` | `enable_thinking: true`，另发 `reasoning_effort: v`，下述模型除外 |
| 其他 OpenAI 兼容主机（包括 `localhost` 和 `127.0.0.1`） | `reasoning_effort: "none"` | `reasoning_effort: v` |

百炼 `qwen-flash` 和 `qwen-flash-*`（忽略大小写）仅映射思考开关，不发 `reasoning_effort`。`.providerDefault` 在所有端点均不发送推理字段。仅 `.effort` 省略 `temperature`，避免与思考参数冲突；其余策略保留配置值。端点适配与评测脚本的凭据白名单相互独立。百炼美国与香港区域只增加请求参数适配，不自动选择凭据；评测仍须显式传入相应的 `--llm-api-key-env` 或 `--asr-api-key-env`。

## 5. macOS 权限、版本与多机部署策略

- 权限固化：CommandLineTools 环境下 `scripts/build-app.sh` 默认使用 ad-hoc 签名（`-`）。频繁重装升级时，建议在钥匙串创建本地自签名代码签名证书（如 `Echo Dev`）并通过 `ECHO_SIGN_IDENTITY="Echo Dev"` 固定签名，避免每次重编后 macOS 要求重新勾选「麦克风」与「辅助功能」权限。
- 版本注入：打包版本号默认自动读取最近 Git tag（缺省回退 `1.0.0`），将提交数写入 `CFBundleVersion`，并将 `git describe --tags --always --dirty` 写入 `Info.plist` 的 `EchoBuildVersion` 供菜单栏底部展示，可通过 `ECHO_VERSION` 手动覆盖。
- 留底与展示解耦：历史与顶层普通录音默认配额均为 1000 条，菜单栏下拉仅渲染最新 20 条（总数超过 20 时显示 `最近记录（20 / 总数）`）。当天记录显示 `HH:mm`，跨天显示 `MM-dd HH:mm`，按 `Calendar.current.isDateInToday` 判断。
- `scripts/build-app.sh` 编译前检查构建路径及版本元数据，在 `build/` 内私有暂存目录组装，使用 `plistlib` 生成 `Info.plist`，检查字段和可执行文件并签名、严格验签，随后用 `renamex_np` 原子发布到 `build/Echo.app`。失败时保留上一次成功产物。
- `scripts/install.sh` 默认测试、打包并安装到 `/Applications/Echo.app`，保留 `--skip-tests`、`--no-launch` 和 `--dest <目录>`。安装前检查旧包的可执行文件、`APPL` 类型和非空 Bundle ID，允许自定义标识。先在目标目录中创建私有临时目录，用 `ditto` 复制并验证签名。按应用包路径匹配正在运行的实例，通过 `NSRunningApplication.terminate()` 请求正常退出，让 App 完成退出清理。最多等约 8 秒，超时或发现目标实例重新启动则中止，不强杀。
- 退出等待结束后，交换前用 `lstat` 复核目标，拒绝符号链接、非目录或缺少可执行 `Contents/MacOS/Echo` 的旧包。安装使用同卷 `renamex_np`：已有包时以 `RENAME_SWAP` 同时交换新旧包，首次安装以 `RENAME_EXCL` 防止覆盖。交换失败时旧包仍在原位，不降级为先删后拷；退出时清理临时目录。签名与替换成功后才按选项启动应用。
- 多台 Mac 间可通过 `scripts/sync-config.sh <source-ssh-host>` 单向拉取 `config.json` 与 `vocab.txt`（不覆盖本机 `history/` 与 `recordings/`）。预览与实际拉取均使用 `rsync -c` 做内容校验，`--dry-run` 直接与本地文件比较；实际拉取使用 `umask 077` 和本地 `0700` 暂存目录，不同步远端权限。拉取前拒绝本地目录或文件为符号链接、目标文件为目录。暂存配置必须是严格 UTF-8 JSON 对象，`asr`、`llm` 若非空值必须为对象；拒绝 `NaN`、`Infinity` 和 `-Infinity`。以 `0600` 逐个原子替换本地文件，中途失败列出已替换和未替换的文件。覆盖本机 `/Applications/Echo.app`、运行 `scripts/install.sh` / `scripts/sync-config.sh` 或修改远程配置前须取得明确授权。

## 6. 离线门禁与 CI

- 快速回归使用 `swift run echo-tests`；`--filter <pattern>` 或 `--filter=<pattern>` 按测试名子串筛选，忽略大小写，`--list` 只列名称。筛选无匹配返回 1，参数错误返回 2。覆盖率脚本始终无参数运行全套测试。
- 交付前用 `bash -n` 逐个检查 `scripts/install.sh`、`scripts/build-app.sh`、`scripts/test-coverage.sh`、`scripts/sync-config.sh`，不执行安装或同步。再依次运行 `python3 -m unittest Tests/test_architecture.py`、`python3 -m unittest Tests/test_scripts.py`、`./scripts/test-coverage.sh`、`python3 -m unittest Tests/test_benchmark_samples.py`、`swift build --product echo-cli`、`python3 -m unittest Tests/test_cli.py`、`./scripts/build-app.sh`、`git diff --check`。这些步骤不调用真实语音或润色服务，也不启动已安装的 App。
- 架构测试递归检查 EchoCore 和 EchoCLI 的导入：每个核心文件只能且必须导入 Foundation，CLI 只允许 Foundation 和 EchoCore。`swift package dump-package` 校验四个目标的精确依赖、Swift 6 模式、零外部依赖及 Core / CLI 无链接设置。文档本地链接须在仓库内且目标存在。
- 覆盖率脚本用 SwiftPM 的 `.build/coverage` 独立插桩，动态查询二进制路径。每次执行创建独立临时配置和 profile，退出时清理；Swift 测试失败即返回原退出码。加 `--html` 可在 `.build/coverage/html/index.html` 查看逐行结果。
- 递归统计 `Sources/EchoCore/` 下的全部 Swift 文件。LLVM 报告、导出、HTML 和门禁共用同一份源码清单，每个文件必须在 LLVM 导出中恰好出现一次，Lines、Functions、Regions 分母均须大于零。全局分别汇总各项的覆盖数和总数再比较，不平均文件百分比。Lines ≥ 90%、Functions ≥ 88%、Regions ≥ 85%；单文件 Lines ≥ 80%。LLVM Regions 是源码区域，不等同于 Node/V8 的分支覆盖率。
- 热键离线回归覆盖单对象与数组重存、去重和部分冲突、多槽转移和注册失败回退、软硬告警、400 ms 边界、启动取消、乱序释放及模式切换。CLI 检查 `doctor` 的多键展示与冲突诊断。
- 离线回归覆盖新旧配置与重存、按模式和主机生成请求、固定前缀与词表保序、149/150/151 字边界、半句方向与列表合并、思考流取消及异常、段首泄漏和单块安全重试。CLI 回环检查实际双档请求，评测替身检查 `--translate`、模式与空译稿判定、报告换行和样本隔离。真实模型分档、首字延迟、改写与排版效果需另行联网验收。
- WebSocket 替身控制发送、确认、超时和重连顺序，检查代际隔离、停录前后的队列、错误脱敏及异常录音留底。CLI 本地回环分别验证旧 `/asr` 代理与 Inference 的请求头、控制帧、热词、二进制音频和尾静音。
- 离线测试通过替身验证服务协议和失败处理，CLI 单字直译使用本机回环 HTTP 替身，收尾失败用本机回环地址上已绑定但不监听的端口模拟断连。EchoCore 用合成 PCM 与模拟时钟验证短窗统计、双源切换、不同帧率下的起音与回落、语音确认和无声超时，另测菜单与浮窗提示优先级。覆盖率不包含 EchoApp；公网传输、系统热键、麦克风、浮窗刷新与跨应用粘贴仍需真机验证。只读 `doctor` / `history` 不联网；真实 `polish`、`replay` 与样本评测须显式联网并隔离配置，示例见 [README](../README.md)。
- [CI 工作流](../.github/workflows/ci.yml) 对 `main` 的 push、`v*` 标签推送和目标为 `main` 的 PR 运行覆盖率、评测脚本测试、CLI 构建及测试和 App 打包。使用 `macos-latest`，先输出系统、Swift、LLVM、Python 和 Bash 版本，再只读检出并验证；同一 ref 的新运行取消旧运行，限时 45 分钟。托管镜像带完整 Xcode，仍需在本机纯 CommandLineTools 环境验证。若要强制合并前通过，需另行配置仓库分支保护。
