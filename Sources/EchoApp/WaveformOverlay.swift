import AppKit
import EchoCore
import QuartzCore
import SwiftUI

@MainActor
final class WaveformRenderState: ObservableObject {
    @Published var snapshot: WaveformSnapshot = .idle
}

@MainActor
final class OverlayModel: ObservableObject {
    typealias Mode = OverlayMode

    @Published var mode: Mode = .hidden
    @Published var outputMode: OutputMode = .polish
    @Published var escapeRegistered = true
    @Published var elapsedText: String = "00:00"
    @Published private(set) var recordingReminder: RecordingReminder = .normal
    @Published var audioWarning: String? {
        didSet {
            if mode == .recording { refreshReminder() }
        }
    }
    private var noAudioWarning = false
    private var countdownSeconds: Int?
    @Published var livePreview: String = ""
    @Published var polishingStage: PipelineStage? = nil

    var onCancel: (() -> Void)?

    func resetForRecording() {
        livePreview = ""
        elapsedText = "00:00"
        polishingStage = nil
    }

    func updateReminder(noAudioWarning: Bool, countdownSeconds: Int?) {
        guard mode == .recording else { return }
        self.noAudioWarning = noAudioWarning
        self.countdownSeconds = countdownSeconds
        refreshReminder()
    }

    private func refreshReminder() {
        let next = RecordingReminder(audioWarning: audioWarning, countdownSeconds: countdownSeconds,
                                     noAudioWarning: noAudioWarning)
        if recordingReminder != next { recordingReminder = next }
    }

    func clearReminder() {
        noAudioWarning = false
        countdownSeconds = nil
        if recordingReminder != .normal { recordingReminder = .normal }
    }
}

private struct WaveformCanvasView: View {
    @ObservedObject var renderState: WaveformRenderState

    var body: some View {
        let snapshot = renderState.snapshot
        Canvas { context, size in
            let midY = size.height / 2
            let halo = CGRect(x: 0, y: midY - 7, width: 14, height: 14)
            let core = halo.insetBy(dx: 3, dy: 3)
            context.fill(Path(ellipseIn: halo), with: .color(.red.opacity(0.34 * snapshot.voiceGlow)))
            context.fill(Path(ellipseIn: core), with: .color(.red.opacity(0.62 + 0.38 * snapshot.voiceGlow)))

            for (index, value) in snapshot.bars.enumerated() {
                let height = 3.2 + CGFloat(value) * 24.8
                let x = 14 + 10 + CGFloat(index) * (2.8 + 2.5)
                let rect = CGRect(x: x, y: midY - height / 2, width: 2.8, height: height)
                let opacity = value > 0.01 ? 0.48 + 0.52 * value : 0.36
                context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(.white.opacity(opacity)))
            }
        }
        .frame(width: 14 + 10 + 77, height: 28)
    }
}

struct WaveformPillView: View {
    @ObservedObject var model: OverlayModel
    let renderState: WaveformRenderState

    var body: some View {
        ZStack {
            switch model.mode {
            case .hidden:
                EmptyView()
            case .recording:
                recordingPill
            case .polishing:
                polishingPill
            case .toast(let message, let isError):
                toastPill(message: message, isError: isError)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var recordingPill: some View {
        HStack(spacing: 8) {
            if model.outputMode == .translateToEnglish {
                Text("EN")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color.white))
                    .fixedSize()
            }
            WaveformCanvasView(renderState: renderState)

            Text(model.elapsedText)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.9))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            if let message = model.recordingReminder.message {
                if model.recordingReminder == .noAudio {
                    Label(message, systemImage: "mic.slash.fill")
                        .font(.system(size: 11)).foregroundColor(.yellow).fixedSize()
                        .help("请检查麦克风")
                } else {
                    Text(message).font(.system(size: 11)).monospacedDigit().foregroundColor(.yellow)
                        .lineLimit(2).minimumScaleFactor(0.85)
                }
            }

            cancelButton("取消本次录音")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(pillBackground)
    }

    private var polishingPill: some View {
        HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)

            VStack(spacing: 2) {
                Text(model.polishingStage?.statusTitle ?? "收尾识别中…")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1).minimumScaleFactor(0.8)
                if let warning = model.audioWarning {
                    Text(warning).font(.system(size: 11)).foregroundColor(.yellow)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }

            cancelButton(model.outputMode == .translateToEnglish ? "取消转写或翻译" : "取消转写或整理")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(pillBackground)
    }

    private func toastPill(message: String, isError: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundColor(isError ? .yellow : .green)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white.opacity(0.92))
                .lineLimit(3)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
        .background(pillBackground)
    }

    private func cancelButton(_ title: String) -> some View {
        Button(action: { model.onCancel?() }) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.65))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(title + (model.escapeRegistered ? " (Esc)" : ""))
    }

    private var pillBackground: some View {
        Capsule()
            .fill(Color.black.opacity(0.86))
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.38), radius: 12, y: 4)
    }
}

/// Non-activating floating capsule panel at bottom-center of screen; never steals focus from active apps.
@MainActor
final class WaveformOverlayController {
    @MainActor
    private final class DisplayLinkProxy: NSObject {
        weak var owner: WaveformOverlayController?

        @objc func tick(_ sender: AnyObject) {
            // A late callback from an invalidated driver must not consume the next recording.
            guard let owner else {
                (sender as? CADisplayLink)?.invalidate()
                (sender as? Timer)?.invalidate()
                return
            }
            guard owner.displayLink === sender || owner.frameTimer === sender else { return }
            owner.stepFrame(nowNs: AudioLevelBridge.nowUptimeNs())
        }
    }

    let model = OverlayModel()
    private let renderState = WaveformRenderState()
    private var meter = WaveformMeter()
    private var activeBridge: AudioLevelBridge?
    private var startedAtUptimeNs: UInt64?
    private var lastTickUptimeNs: UInt64?
    private var displayLink: CADisplayLink?
    private var frameTimer: Timer?
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    private static let panelWidth: CGFloat = 680
    private static let panelHeight: CGFloat = 78

    func showRecording(
        bridge: AudioLevelBridge, startedAtUptimeNs: UInt64, outputMode: OutputMode, escapeRegistered: Bool
    ) {
        stopFrameDriver()
        hideWorkItem?.cancel()
        model.outputMode = outputMode
        model.escapeRegistered = escapeRegistered
        model.resetForRecording()
        activeBridge = bridge
        self.startedAtUptimeNs = startedAtUptimeNs
        model.mode = .recording
        model.updateReminder(noAudioWarning: false, countdownSeconds: nil)
        presentPanel()
        startFrameDriver()
    }

    func showPolishing(initialStage: PipelineStage, outputMode: OutputMode, escapeRegistered: Bool) {
        stopFrameDriver()
        hideWorkItem?.cancel()
        model.outputMode = outputMode
        model.escapeRegistered = escapeRegistered
        model.polishingStage = initialStage
        model.mode = .polishing
        presentPanel()
    }

    func updatePolishingStage(_ stage: PipelineStage) {
        guard model.mode == .polishing else { return }
        model.polishingStage = model.polishingStage?.advancing(to: stage) ?? stage
    }

    func showToast(_ message: String, isError: Bool = false, duration: Double = 2.2, source: ToastSource = .session) {
        guard model.mode.allowsToast(from: source) else { return }
        stopFrameDriver()
        hideWorkItem?.cancel()
        model.mode = .toast(message: message, isError: isError)
        presentPanel()

        let item = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    func hide() {
        stopFrameDriver()
        hideWorkItem?.cancel()
        model.mode = .hidden
        panel?.orderOut(nil)
    }

    private func startFrameDriver() {
        let proxy = DisplayLinkProxy()
        proxy.owner = self
        let tick = #selector(DisplayLinkProxy.tick(_:))
        if let link = panel?.contentView?.displayLink(target: proxy, selector: tick) {
            displayLink = link
            link.add(to: .main, forMode: .common)
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, target: proxy, selector: tick, userInfo: nil, repeats: true)
            frameTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func stopFrameDriver() {
        model.clearReminder()
        displayLink?.invalidate()
        displayLink = nil
        frameTimer?.invalidate()
        frameTimer = nil
        activeBridge = nil
        startedAtUptimeNs = nil
        lastTickUptimeNs = nil
        meter.reset()
        if renderState.snapshot != .idle { renderState.snapshot = .idle }
    }

    private func seconds(from start: UInt64, to end: UInt64) -> Double {
        Double(end >= start ? end - start : 0) / 1_000_000_000
    }

    private func stepFrame(nowNs: UInt64) {
        guard model.mode == .recording, let bridge = activeBridge, let startedAtUptimeNs else {
            stopFrameDriver()
            return
        }
        let dt = lastTickUptimeNs.map { seconds(from: $0, to: nowNs) } ?? (1.0 / 60)
        lastTickUptimeNs = nowNs
        let elapsed = seconds(from: startedAtUptimeNs, to: nowNs)
        let levels = bridge.consumeForFrame(nowNs: nowNs)
        let snapshot = meter.advance(displayLevel: levels.displayLevel, pcmVoiceLevel: levels.pcmVoiceLevel,
                                     dt: dt, elapsedSeconds: elapsed)
        if snapshot != renderState.snapshot { renderState.snapshot = snapshot }
    }

    private func presentPanel() {
        let panel = ensurePanel()
        let screen = screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let width = min(Self.panelWidth, max(320, visible.width - 40))
        let height = Self.panelHeight
        let x = visible.midX - width / 2
        let y = visible.minY + 26
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let hosting = NSHostingView(rootView: WaveformPillView(model: model, renderState: renderState))
        hosting.sizingOptions = []
        hosting.frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        hosting.autoresizingMask = [.width, .height]

        let newPanel = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .floating
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.hidesOnDeactivate = false
        newPanel.ignoresMouseEvents = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.contentView = hosting

        self.panel = newPanel
        return newPanel
    }

    private func screenWithMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }
}
