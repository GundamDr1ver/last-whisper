import SwiftUI
import AppKit
import AVFoundation
import Carbon
import Combine

@main
struct VoiceInputApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Settings { SettingsView(model: delegate.model).frame(width: 560, height: 420).padding(24) }.defaultLaunchBehavior(.suppressed)
        MenuBarExtra {
            StatusMenu(model: delegate.model)
        } label: {
            StatusIcon(model: delegate.model)
        }
    }
}

struct StatusIcon: View {
    @ObservedObject var model: DictationModel
    var body: some View {
        Image(nsImage: SpeakeasyBrand.menuIcon)
            .renderingMode(.template)
            .foregroundStyle(model.recording ? Color.red : model.needsAttention ? Color.orange : Color.primary)
            .opacity(model.busy ? 0.55 : 1)
            .accessibilityLabel(model.recording ? "speakeasy：正在录音" : "speakeasy")
    }
}

struct StatusMenu: View {
    @ObservedObject var model: DictationModel
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        Text(model.message)
        if !model.timingSummary.isEmpty { Text(model.timingSummary).font(.caption) }
        Divider()
        Button(model.recording ? "停止录音 · F13" : "开始录音 · F13") { model.toggle() }.disabled(model.busy)
        Divider()
        Button("设置…") { NSApp.activate(ignoringOtherApps: true); openSettings() }.keyboardShortcut(",")
        Button("授权辅助功能…") { model.requestAccessibility() }
        Divider()
        Button("退出 speakeasy") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = DictationModel()
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var panel: NSPanel?
    private var observation: AnyCancellable?
    private var dismissTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.arguments.contains("--ui-smoke") {
            renderSettingsPreview()
            NSApp.terminate(nil)
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--normalization-smoke") {
            Task {
                var report: [String: Any]
                do {
                    let output = try await NumberNormalization.shared.normalize("版本零点三点八，价格零点零五元。")
                    report = ["success": output == "版本0.3.8，价格0.05元。", "text": output, "noAPIRequests": true, "noMicrophone": true]
                } catch { report = ["success": false, "error": error.localizedDescription] }
                let path = ProcessInfo.processInfo.environment["VOICEINPUT_NORMALIZATION_REPORT"] ?? "/private/tmp/speakeasy-normalization.json"
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: URL(fileURLWithPath: path)) }
                NSApp.terminate(nil)
            }
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--asr-smoke") {
            Task {
                var report: [String: Any]
                do {
                    guard let file = Bundle.module.url(
                        forResource: "api-test",
                        withExtension: "wav",
                        subdirectory: "Resources"
                    ) else { throw Failure("测试音频缺失。") }
                    let settings = OnlineSettings.load()
                    let text = try await CloudRecognition.transcribe(
                        AudioSamples.load(file),
                        settings: settings,
                        key: Keychain.read(account: settings.asrKeyAccount)
                    )
                    report = ["success": true, "text": text]
                } catch {
                    report = ["success": false, "error": error.localizedDescription]
                }
                let path = ProcessInfo.processInfo.environment["VOICEINPUT_ASR_REPORT"] ?? "/private/tmp/speakeasy-asr.json"
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                }
                NSApp.terminate(nil)
            }
            return
        }
        registerHotKey()
        observation = model.$phase.receive(on: RunLoop.main).sink { [weak self] phase in
            self?.updatePanel(phase)
        }
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.prepareForSleep() }
        })
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.recoverAfterWake() }
        })
    }
    private func renderSettingsPreview() {
        let directory = ProcessInfo.processInfo.environment["VOICEINPUT_UI_REPORT"] ?? "/private/tmp"
        let draft = SettingsDraft()
        let view = NSHostingView(rootView: SettingsView(model: model, draft: draft, preview: true).frame(width: 560, height: 420).padding(24).background(Color(nsColor: .windowBackgroundColor)))
        let settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 608, height: 468), styleMask: [.titled], backing: .buffered, defer: false)
        settingsWindow.contentView = view
        settingsWindow.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        settingsWindow.displayIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-online.png"))
            }
        }
        model.phase = .recording; model.audioLevel = 0.8
        let indicator = NSHostingView(rootView: AudioActivityView(model: model))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: AudioActivityView.size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false; window.backgroundColor = .clear
        window.contentView = indicator; window.orderFront(nil)
        indicator.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        if let bitmap = indicator.bitmapImageRepForCachingDisplay(in: indicator.bounds) {
            indicator.cacheDisplay(in: indicator.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("recording-indicator.png"))
            }
        }
        model.phase = .idle
    }
    private func updatePanel(_ phase: DictationModel.Phase) {
        dismissTask?.cancel()
        guard phase != .idle else {
            guard panel?.isVisible == true else { return }
            if model.wasCancelled { panel?.orderOut(nil); return }
            dismissTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                guard self?.model.phase == .idle else { return }
                self?.panel?.orderOut(nil)
            }
            return
        }
        if panel == nil {
            let window = SubtitlePanel(contentRect: NSRect(x: 0, y: 0, width: AudioActivityView.size.width, height: AudioActivityView.size.height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isFloatingPanel = true
            window.level = .floating
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.isMovableByWindowBackground = false
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AudioActivityView(model: model))
            window.delegate = self
            panel = window
            let saved = UserDefaults.standard.string(forKey: "subtitleFrame").map(NSRectFromString)
            if let saved, NSScreen.screens.contains(where: { $0.visibleFrame.contains(NSRect(origin: saved.origin, size: window.frame.size)) }) {
                window.setFrameOrigin(saved.origin)
            } else if let frame = (NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main)?.visibleFrame {
                window.setFrameOrigin(NSPoint(x: frame.midX - AudioActivityView.size.width / 2, y: frame.minY + 70))
            }
        }
        if panel?.isVisible != true {
            let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main
            if let panel, !NSScreen.screens.contains(where: { $0.visibleFrame.contains(panel.frame) }) {
                let saved = UserDefaults.standard.string(forKey: "subtitleFrame").map(NSRectFromString)
                if let saved, NSScreen.screens.contains(where: { $0.visibleFrame.contains(NSRect(origin: saved.origin, size: panel.frame.size)) }) {
                    panel.setFrameOrigin(saved.origin)
                } else if let frame = screen?.visibleFrame {
                    panel.setFrameOrigin(NSPoint(x: frame.midX - AudioActivityView.size.width / 2, y: frame.minY + 70))
                }
            }
            // Show the preview without taking focus from the destination input field.
            panel?.orderFrontRegardless()
        }
    }
    func windowDidMove(_ notification: Notification) {
        if let panel { UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: "subtitleFrame") }
    }
    func registerHotKey() {
        guard hotKey == nil else { return }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        _ = specs.withUnsafeMutableBufferPointer { events in
            InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
                let kind = GetEventKind(event)
                Task { @MainActor in
                    if kind == UInt32(kEventHotKeyPressed) { delegate.model.hotKeyPressed() }
                    else if kind == UInt32(kEventHotKeyReleased) { delegate.model.hotKeyReleased() }
                }
                return noErr
            }, events.count, events.baseAddress, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let result = RegisterEventHotKey(UInt32(kVK_F13), 0, EventHotKeyID(signature: 0x564F4943, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if result != noErr { model.message = "F13 已被占用，请通过菜单栏开始录音。" }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.shutdown()
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        dismissTask?.cancel()
        model.shutdown()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }
}

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
final class DictationModel: ObservableObject {
    enum Phase { case idle, preparing, recording, processing }
    @Published var phase: Phase = .idle
    @Published var text = ""
    @Published var message = "按 F13 开始，再按一次停止。"
    @Published var needsAttention = false
    @Published var audioLevel: Double = 0
    @Published var timingSummary = ""
    private var startCue: AVAudioPlayer?
    private var stopCue: AVAudioPlayer?
    private let delivery = DictationDelivery()
    private var engine: AVAudioEngine?
    private var capture: RecordingCapture?
    private var recognitionTask: Task<String, Error>?
    private var operationTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var engineObserver: NSObjectProtocol?
    private var hotKey = DictationHotKey()
    private(set) var wasCancelled = false
    private var settings = OnlineSettings()
    private var session = UUID()
    var busy: Bool { phase == .preparing || phase == .processing }
    var recording: Bool { phase == .recording }
    func toggle() {
        if phase == .recording { perform(.stop) }
        else if phase == .idle { perform(.start) }
    }
    func hotKeyPressed() {
        guard hotKey.pressedAt == nil else { return }
        perform(hotKey.press(idle: phase == .idle, recording: recording, now: ProcessInfo.processInfo.systemUptime))
        holdTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(DictationHotKey.holdDuration)); try Task.checkCancellation() } catch { return }
            guard let self else { return }
            self.perform(self.hotKey.held(now: ProcessInfo.processInfo.systemUptime))
        }
    }
    func hotKeyReleased() {
        holdTask?.cancel(); holdTask = nil
        perform(hotKey.release(now: ProcessInfo.processInfo.systemUptime))
    }
    private func perform(_ action: DictationHotKey.Action) {
        switch action {
        case .none: break
        case .start: operationTask = Task { await start() }
        case .stop: operationTask = Task { await stop() }
        case .cancel: cancelRecording()
        }
    }
    func cancelRecording() {
        guard phase != .idle else { return }
        text = ""; timingSummary = ""; wasCancelled = true
        failRecording(CancellationError(), preserve: false)
        needsAttention = false; message = "已取消，本次录音已丢弃。"
    }
    func start() async {
        guard phase == .idle else { return }
        wasCancelled = false
        needsAttention = false; text = ""; timingSummary = ""
        resetAudioPlayers()
        message = "正在准备麦克风…"; phase = .preparing
        let requestedAt = ProcessInfo.processInfo.systemUptime
        let id = UUID(); session = id; settings = .load()
        let microphone: Bool
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: microphone = true
        case .notDetermined: microphone = await AVCaptureDevice.requestAccess(for: .audio)
        default: microphone = false
        }
        guard session == id, phase == .preparing, !Task.isCancelled else { return }
        guard microphone else { message = "请允许麦克风权限。"; needsAttention = true; phase = .idle; return }
        do {
            guard AXIsProcessTrusted() else { throw Failure("请先授予辅助功能权限。") }
            guard !IsSecureEventInputEnabled(), let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw Failure("请先点击目标文字框，再按 F13。") }
            let engine = AVAudioEngine()
            engineObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.session == id, self.phase == .recording else { return }
                    self.failRecording(Failure("音频设备已切换，请重新按 F13。"))
                }
            }
            let input = engine.inputNode; let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure("没有可用的麦克风。") }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceInput-" + id.uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let capture: RecordingCapture
            do {
                capture = try RecordingCapture(format: format, url: directory.appendingPathComponent("recording.wav")) { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, self.session == id, self.phase == .recording else { return }
                        self.failRecording(error)
                    }
                }
            } catch { try? FileManager.default.removeItem(at: directory); throw error }
            self.capture = capture
            let timing = CaptureStartTiming(requestedAt: requestedAt)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                capture.append(buffer)
                if let seconds = timing.receiveFirstBuffer() {
                    Task { @MainActor [weak self] in
                        guard let self, self.session == id, self.phase == .recording else { return }
                        self.timingSummary = String(format: "开录 %.0f 毫秒", seconds * 1000)
                        if self.stopCue?.isPlaying == true { self.stopCue?.stop() }; self.startCue?.volume = RecordingCue.playbackVolume; self.startCue?.play()
                        // Keep the system cue out of the recording; speech begins after the ready tone.
                        try? await Task.sleep(for: .seconds((self.startCue?.duration ?? 0) + 0.03))
                        guard self.session == id, self.phase == .recording else { return }
                        capture.begin()
                    }
                }
                if let samples = buffer.floatChannelData?[0] {
                    let count = Int(buffer.frameLength)
                    var energy: Float = 0
                    for i in 0..<count { energy += samples[i] * samples[i] }
                    let level = min(1, Double(sqrt(energy / Float(max(1, count)))) * 12)
                    Task { @MainActor [weak self] in if self?.session == id { self?.audioLevel = level } }
                }
            }
            self.engine = engine; engine.prepare(); try engine.start()
            phase = .recording; message = "正在录音 · 再按 F13 停止并输入"
        } catch { failRecording(error) }
    }
    func stop() async {
        guard phase == .recording, let capture else { return }
        phase = .processing
        engine?.stop(); engine?.inputNode.removeTap(onBus: 0); engine = nil
        capture.finish()
        if startCue?.isPlaying == true { startCue?.stop() }; stopCue?.volume = RecordingCue.playbackVolume; stopCue?.play(); audioLevel = 0
        let id = session; let started = Date(); let choice = settings
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(180)) } catch { return }
            guard let self, self.session == id, self.phase == .processing else { return }
            self.failRecording(Failure("识别超时，请检查模型或网络后重试。"))
        }
        defer {
            timeout.cancel()
            if session == id { recognitionTask = nil; operationTask = nil; cleanup(); delivery.end(); phase = .idle }
        }
        do {
            try delivery.capture()
            message = "正在识别…"
            let task = Task.detached {
                let samples = try AudioSamples.load(capture.url)
                let key = Keychain.read(account: choice.asrKeyAccount)
                return try await RecordingRecognition.transcribe(samples, settings: choice, key: key)
            }
            recognitionTask = task
            let raw = try await task.value
            guard session == id else { return }
            let asrText: String
            do { asrText = try await NumberNormalization.shared.normalize(raw).trimmingCharacters(in: .whitespacesAndNewlines) }
            catch is CancellationError { return }
            catch { asrText = raw.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard session == id else { return }
            guard !asrText.isEmpty else {
                needsAttention = true
                message = "未检测到有效语音，未输入文字。"
                return
            }
            text = asrText
            guard session == id else { return }
            guard !text.isEmpty else {
                needsAttention = true
                message = "未检测到有效语音，未输入文字。"
                return
            }
            try await delivery.deliver(text)
            guard session == id else { return }
            timingSummary += String(format: " · 处理 %.2f 秒", Date().timeIntervalSince(started))
            message = "已输入"
        } catch {
            guard session == id else { return }
            recognitionTask?.cancel(); needsAttention = true; message = error.localizedDescription
            preserveResult()
        }
    }
    private func preserveResult() {
        if !text.isEmpty { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string); message += " 识别文字已保留在剪贴板。" }
    }
    private func cleanup() {
        if let engineObserver {
            NotificationCenter.default.removeObserver(engineObserver)
            self.engineObserver = nil
        }
        capture?.finish()
        if let url = capture?.url { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        capture = nil
    }
    func prepareForSleep() {
        holdTask?.cancel()
        holdTask = nil
        hotKey.reset()
        if phase != .idle {
            failRecording(Failure("系统休眠，已重置录音状态。"), preserve: false)
        }
        text = ""
        timingSummary = ""
        wasCancelled = true
        needsAttention = false
        message = "已就绪 · 按 F13 开始"
        resetAudioPlayers()
    }
    func recoverAfterWake() {
        holdTask?.cancel()
        holdTask = nil
        hotKey.reset()
        if phase != .idle {
            failRecording(Failure("系统唤醒，已重置录音状态。"), preserve: false)
        }
        text = ""
        timingSummary = ""
        wasCancelled = true
        needsAttention = false
        message = "已就绪 · 按 F13 开始"
        resetAudioPlayers()
    }
    private func resetAudioPlayers() {
        startCue?.stop()
        stopCue?.stop()
        startCue = RecordingCue.start.sound
        stopCue = RecordingCue.stop.sound
    }
    private func failRecording(_ error: Error, preserve: Bool = true) {
        holdTask?.cancel(); holdTask = nil; hotKey.suppressRelease()
        operationTask?.cancel(); operationTask = nil
        session = UUID(); recognitionTask?.cancel(); recognitionTask = nil
        if let engine { engine.stop(); engine.inputNode.removeTap(onBus: 0) }; engine = nil
        startCue?.stop(); stopCue?.stop(); cleanup(); audioLevel = 0; needsAttention = true; message = error.localizedDescription
        delivery.end(); phase = .idle; if preserve { preserveResult() }
    }
    func shutdown() { failRecording(CancellationError(), preserve: false) }
    func requestAccessibility() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
}

struct ClipboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]
    init(_ pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
    }
    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let restored = items.map { values in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}

// A small non-activating audio indicator; it never takes the target editor focus.
final class SubtitlePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct AudioActivityView: View {
    static let size = NSSize(width: 104, height: 38)
    @ObservedObject var model: DictationModel
    var body: some View {
        Button { model.cancelRecording() } label: {
            TimelineView(.animation(minimumInterval: 1.0 / 24, paused: model.phase == .idle)) { context in
                HStack(spacing: 10) {
                    Image(systemName: "stop.circle").font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white)
                    HStack(spacing: 4) {
                        ForEach(0..<7) { index in
                            let pulse = (sin(context.date.timeIntervalSinceReferenceDate * 7 + Double(index)) + 1) / 2
                            Capsule().fill(model.recording ? Color.white : .orange)
                                .frame(width: 4, height: 4 + 21 * max(0.15, model.audioLevel) * pulse)
                        }
                    }
                }
                .frame(width: Self.size.width, height: Self.size.height)
                .background(.black.opacity(0.5), in: Capsule())
                .contentShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .disabled(model.phase == .idle)
        .help("取消本次录音，也可长按 F13")
        .accessibilityLabel("取消本次录音")
    }
}

/// Play the original macOS dictation cues without resampling or gain enhancement.
enum RecordingCue: String {
    case start = "recording-start"
    case stop = "recording-stop"
    static let playbackVolume: Float = 0.75
    var url: URL? {
        let native = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/AssistantServices.framework/Versions/A/Resources/" + (self == .start ? "dt-begin.caf" : "dt-confirm.caf"))
        if FileManager.default.fileExists(atPath: native.path) { return native }
        return Bundle.module.url(forResource: rawValue, withExtension: "wav", subdirectory: "Resources")
    }
    var sound: AVAudioPlayer? {
        guard let url, let player = try? AVAudioPlayer(contentsOf: url) else { return nil }
        player.volume = Self.playbackVolume
        player.prepareToPlay()
        return player
    }
}
