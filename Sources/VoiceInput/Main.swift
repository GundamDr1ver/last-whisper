import SwiftUI
import AppKit
import AVFoundation
import Carbon
import Combine

@main
struct VoiceInputApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Settings { SettingsView(model: delegate.model).frame(width: 620, height: 760).padding(24) }.defaultLaunchBehavior(.suppressed)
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
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var statusObservation: AnyCancellable?
    private var settingsWindow: NSWindow?
    private var lastPresentedAttentionMessage: String?
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.shared.startMaintenance()
        AppLog.shared.info(
            "Launch version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown") log=\(AppLog.shared.fileURL.path)"
        )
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
                    let key = settings.recognitionMode == .online ? Keychain.read(account: settings.asrKeyAccount) : ""
                    let text = try await RecordingRecognition.transcribe(
                        AudioSamples.load(file),
                        settings: settings,
                        key: key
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
        if ProcessInfo.processInfo.arguments.contains("--local-smoke") {
            Task { @MainActor in
                await model.runLocalRecognitionSmoke()
                NSApp.terminate(nil)
            }
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--settings-window-smoke") {
            Task { @MainActor in
                await runSettingsWindowSmoke()
                NSApp.terminate(nil)
            }
            return
        }
        registerHotKey()
        configureStatusItem()
        let initialSettings = AppSettings.load()
        Keychain.preload(accounts: [initialSettings.asrKeyAccount, AppSettings.polishKeyAccount])
        observation = model.$phase.receive(on: RunLoop.main).sink { [weak self] phase in
            self?.updatePanel(phase)
            self?.updateStatusItem()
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
    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }
        button.image = SpeakeasyBrand.menuIcon
        button.imagePosition = .imageOnly
        button.toolTip = "speakeasy"
        button.setAccessibilityLabel("speakeasy")
        let menu = NSMenu()
        item.menu = menu
        statusItem = item
        statusMenu = menu
        statusObservation = Publishers.MergeMany(
            model.$phase.map { _ in () }.eraseToAnyPublisher(),
            model.$message.map { _ in () }.eraseToAnyPublisher(),
            model.$needsAttention.map { _ in () }.eraseToAnyPublisher(),
            model.$timingSummary.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.updateStatusItem()
        }
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button, let menu = statusMenu else { return }
        button.contentTintColor = model.recording ? .systemRed : model.needsAttention ? .systemOrange : nil
        button.alphaValue = model.busy ? 0.55 : 1
        let accessibility = model.recording ? "speakeasy：正在录音" : "speakeasy"
        button.setAccessibilityLabel(accessibility)
        button.toolTip = accessibility

        menu.removeAllItems()
        let status = NSMenuItem(title: model.message, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        if !model.timingSummary.isEmpty {
            let timing = NSMenuItem(title: model.timingSummary, action: nil, keyEquivalent: "")
            timing.isEnabled = false
            menu.addItem(timing)
        }
        menu.addItem(.separator())
        let toggleTitle = model.recording ? "停止录音 · F13" : "开始录音 · F13"
        let toggle = NSMenuItem(title: toggleTitle, action: #selector(toggleDictation), keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = !model.busy
        menu.addItem(toggle)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let accessibilityTitle = AccessibilityPermission.requiresManualApproval ? "打开权限设置…" : "授权辅助功能…"
        let accessibilityItem = NSMenuItem(title: accessibilityTitle, action: #selector(requestAccessibility), keyEquivalent: "")
        accessibilityItem.target = self
        menu.addItem(accessibilityItem)
        let logs = NSMenuItem(title: "打开日志文件夹", action: #selector(openLogs), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 speakeasy", action: #selector(quitApplication), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        if model.needsAttention, model.message.localizedCaseInsensitiveContains("麦克风") {
            if lastPresentedAttentionMessage != model.message {
                lastPresentedAttentionMessage = model.message
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.statusItem?.button?.performClick(nil)
                }
            }
        } else if !model.needsAttention {
            lastPresentedAttentionMessage = nil
        }
    }

    @objc private func toggleDictation() { model.toggle() }
    @objc private func openSettings() {
        AppLog.shared.info("Open settings requested")
        NSApp.setActivationPolicy(.regular)
        if let settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        let content = SettingsView(model: model)
            .frame(width: 620, height: 760)
            .padding(24)
            .background(Color(nsColor: .windowBackgroundColor))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 668, height: 808),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "speakeasy 设置"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.center()
        window.delegate = self
        settingsWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    @objc private func requestAccessibility() { model.requestAccessibility() }
    @objc private func openLogs() {
        NSWorkspace.shared.open(AppLog.shared.fileURL.deletingLastPathComponent())
    }
    @objc private func quitApplication() { NSApp.terminate(nil) }
    private func renderSettingsPreview() {
        let directory = ProcessInfo.processInfo.environment["VOICEINPUT_UI_REPORT"] ?? "/private/tmp"
        for mode in RecognitionMode.allCases {
            let draft = SettingsDraft()
            draft.selection.recognitionMode = mode
            let view = NSHostingView(rootView: SettingsView(model: model, draft: draft, preview: true).frame(width: 620, height: 760).padding(24).background(Color(nsColor: .windowBackgroundColor)))
            let settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 668, height: 808), styleMask: [.titled], backing: .buffered, defer: false)
            settingsWindow.contentView = view
            settingsWindow.orderFront(nil)
            view.layoutSubtreeIfNeeded()
            settingsWindow.displayIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                if let data = bitmap.representation(using: .png, properties: [:]) {
                    let suffix = mode == .online ? "settings-online.png" : "settings-local.png"
                    try? data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(suffix))
                }
            }
        }
        model.phase = .recording; model.audioLevel = 0.8
        let indicator = AudioActivityView(model: model)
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
        let shouldShow = phase != .idle
        guard shouldShow else {
            guard panel?.isVisible == true else { return }
            if model.wasCancelled { panel?.orderOut(nil); return }
            dismissTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard self?.model.phase != .recording, self?.model.phase != .preparing else { return }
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
            window.contentView = AudioActivityView(model: model)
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
                MainActor.assumeIsolated {
                    if kind == UInt32(kEventHotKeyPressed) { delegate.model.hotKeyPressed() }
                    else if kind == UInt32(kEventHotKeyReleased) { delegate.model.hotKeyReleased() }
                }
                return noErr
            }, events.count, events.baseAddress, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let result = RegisterEventHotKey(UInt32(kVK_F13), 0, EventHotKeyID(signature: 0x564F4943, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if result != noErr {
            model.message = "F13 已被占用，请通过菜单栏开始录音。"
            AppLog.shared.error("RegisterEventHotKey failed status=\(result)")
        } else {
            AppLog.shared.info("RegisterEventHotKey succeeded key=F13")
        }
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        // Drop the running indicator while keeping the app ready for its global hotkey.
        NSApp.setActivationPolicy(.accessory)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }
    private func runSettingsWindowSmoke() async {
        func policyName(_ policy: NSApplication.ActivationPolicy) -> String {
            switch policy {
            case .regular: return "regular"
            case .accessory: return "accessory"
            case .prohibited: return "prohibited"
            @unknown default: return "unknown"
            }
        }
        NSApp.setActivationPolicy(.accessory)
        try? await Task.sleep(for: .milliseconds(150))
        let initialPolicy = NSApp.activationPolicy()
        openSettings()
        try? await Task.sleep(for: .milliseconds(350))
        let openPolicy = NSApp.activationPolicy()
        let opened = settingsWindow?.isVisible == true
        settingsWindow?.close()
        try? await Task.sleep(for: .milliseconds(350))
        let closedPolicy = NSApp.activationPolicy()
        let closed = settingsWindow?.isVisible == false
        let handledReopen = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        try? await Task.sleep(for: .milliseconds(350))
        let reopenedPolicy = NSApp.activationPolicy()
        let reopened = settingsWindow?.isVisible == true
        let success = initialPolicy == .accessory
            && openPolicy == .regular && opened
            && closedPolicy == .accessory && closed
            && handledReopen && reopenedPolicy == .regular && reopened
        let report: [String: Any] = [
            "success": success,
            "initialPolicy": policyName(initialPolicy),
            "openPolicy": policyName(openPolicy),
            "opened": opened,
            "closedPolicy": policyName(closedPolicy),
            "closed": closed,
            "handledReopen": handledReopen,
            "reopenedPolicy": policyName(reopenedPolicy),
            "reopened": reopened
        ]
        let path = ProcessInfo.processInfo.environment["VOICEINPUT_SETTINGS_REPORT"]
            ?? "/private/tmp/speakeasy-settings-window-smoke.json"
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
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
        statusObservation?.cancel()
        statusItem = nil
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
    private struct PipelineOutcome: Sendable {
        let text: String
        let warning: String?
        let asrMs: Double
        let polishMs: Double?
    }

    private final class PolishContextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var context: PolishPrompt.Context

        init(_ initial: PolishPrompt.Context) {
            self.context = initial
        }

        func update(_ newContext: PolishPrompt.Context) {
            lock.lock()
            context = newContext
            lock.unlock()
        }

        var value: PolishPrompt.Context {
            lock.lock()
            defer { lock.unlock() }
            return context
        }
    }

    private var startCue: AVAudioPlayer?
    private var stopCue: AVAudioPlayer?
    private let delivery = DictationDelivery()
    private var engine: AVAudioEngine?
    private var capture: RecordingCapture?
    private var pipelineTask: Task<PipelineOutcome, Error>?
    private var operationTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var engineObserver: NSObjectProtocol?
    private var tapInstalled = false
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
        AppLog.shared.info("F13 pressed phase=\(phase)")
        if phase == .preparing || phase == .processing {
            AppLog.shared.info("F13 pressed during \(phase); cancelling active operation")
            hotKey.reset()
            cancelRecording()
            return
        }
        guard hotKey.pressedAt == nil else { return }
        if phase == .recording {
            // Refresh keep-alive sockets during the 70-130ms keyDown->keyUp window before stop().
            CloudRecognition.prewarmEndpoints(for: settings)
        }
        perform(hotKey.press(idle: phase == .idle, recording: recording, now: ProcessInfo.processInfo.systemUptime))
        holdTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(DictationHotKey.holdDuration)); try Task.checkCancellation() } catch { return }
            guard let self else { return }
            self.perform(self.hotKey.held(now: ProcessInfo.processInfo.systemUptime))
        }
    }
    func hotKeyReleased() {
        AppLog.shared.info("F13 released phase=\(phase)")
        holdTask?.cancel(); holdTask = nil
        perform(hotKey.release(now: ProcessInfo.processInfo.systemUptime))
    }
    private func perform(_ action: DictationHotKey.Action) {
        switch action {
        case .none: break
        case .start: operationTask = Task(priority: .userInitiated) { await start() }
        case .stop: operationTask = beginStop()
        case .cancel: cancelRecording()
        }
    }
    func cancelRecording() {
        guard phase != .idle else { return }
        AppLog.shared.info("Cancel requested phase=\(phase)")
        text = ""; timingSummary = ""; wasCancelled = true
        failRecording(CancellationError(), preserve: false)
        needsAttention = false; message = "已取消，本次录音已丢弃。"
    }
    func start() async {
        guard phase == .idle else { return }
        wasCancelled = false
        needsAttention = false; text = ""; timingSummary = ""
        ensureAudioPlayers()
        message = "正在检查麦克风…"; phase = .preparing
        AppLog.shared.info("Start requested")
        let requestedAt = ProcessInfo.processInfo.systemUptime
        let id = UUID(); session = id; settings = .load()
        // Pre-warm DNS/TCP/TLS/HTTP2 sockets & Keychain cache while user is preparing and speaking.
        CloudRecognition.prewarmEndpoints(for: settings)
        Keychain.preload(accounts: [settings.asrKeyAccount, AppSettings.polishKeyAccount])
        let microphone: Bool
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: microphone = true
        case .notDetermined: microphone = await AVCaptureDevice.requestAccess(for: .audio)
        default: microphone = false
        }
        guard session == id, phase == .preparing, !Task.isCancelled else { return }
        guard microphone else { message = "请允许麦克风权限。"; needsAttention = true; phase = .idle; return }
        AppLog.shared.info("Microphone permission granted")
        do {
            guard !IsSecureEventInputEnabled(), let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw Failure("请先点击目标文字框，再按 F13。") }
            guard AccessibilityPermission.canControl(front) else {
                throw Failure(AccessibilityPermission.deniedMessage(for: front))
            }
            if settings.recognitionMode == .local {
                if ModelDownloads.shared.removing.contains(settings.localModel) {
                    throw Failure("模型正在删除，请稍后重试。")
                }
                guard settings.localModel.installed else {
                    throw Failure("请先在设置中下载 \(settings.localModel.title)。")
                }
                let localChoice = settings.localModel
                Task.detached(priority: .utility) {
                    try? await LocalRecognition.shared.prepare(localChoice)
                }
            }
            let prepared = try await AudioEnginePreparer.prepare()
            guard session == id, phase == .preparing, !Task.isCancelled else { return }
            let engine = prepared.engine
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
            let input = engine.inputNode
            let format = prepared.format
            AppLog.shared.info(
                "Audio format sampleRate=\(format.sampleRate) channels=\(format.channelCount) commonFormat=\(format.commonFormat.rawValue)"
            )
            guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure("没有可用的麦克风。") }
            let capture = try RecordingCapture(format: format) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.session == id, self.phase == .recording else { return }
                    self.failRecording(error)
                }
            }
            self.capture = capture
            let timing = CaptureStartTiming(requestedAt: requestedAt)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                capture.append(buffer)
                if let seconds = timing.receiveFirstBuffer() {
                    Task.detached {
                        AppLog.shared.info(String(format: "First audio buffer %.0f ms", seconds * 1000))
                    }
                    Task { @MainActor [weak self] in
                        guard let self, self.session == id, self.phase == .recording else { return }
                        self.timingSummary = String(format: "开录 %.0f 毫秒", seconds * 1000)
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
            tapInstalled = true
            self.engine = engine
            message = "正在启动麦克风…"
            AppLog.shared.info("Starting audio engine")
            try await AudioEnginePreparer.start(engine)
            guard session == id, phase == .preparing, !Task.isCancelled else { return }
            phase = .recording; message = "正在录音 · 再按 F13 停止并输入"
            AppLog.shared.info("Audio engine started")
            if stopCue?.isPlaying == true { stopCue?.stop() }
            startCue?.volume = RecordingCue.playbackVolume
            if startCue?.play() != true { AppLog.shared.error("Start cue failed to play") }
            let cueDuration = startCue?.duration ?? 0
            AppLog.shared.info("Start cue played duration=\(cueDuration)")
            Task { @MainActor [weak self, weak capture] in
                try? await Task.sleep(for: .seconds(cueDuration + 0.03))
                guard let self, let capture, self.session == id, self.phase == .recording else { return }
                capture.begin()
                AppLog.shared.info("Recording capture enabled")
            }
        } catch {
            AppLog.shared.error("Start failed: \(error.localizedDescription)")
            self.engine = nil
            tapInstalled = false
            failRecording(error)
        }
    }
    func stop() async {
        await beginStop()?.value
    }

    /// Synchronously freezes audio and launches the ASR -> Polish / Normalization pipeline
    /// before tearing down the audio engine or running Accessibility IPC.
    @discardableResult
    private func beginStop() -> Task<Void, Never>? {
        guard phase == .recording, let capture else { return nil }
        let stopStartedAt = ProcessInfo.processInfo.systemUptime
        phase = .processing
        AppLog.shared.info("Stop requested")

        // 1. Freeze in-memory 16 kHz audio immediately (O(1), zero disk I/O).
        let samples = capture.finishAndTakeSamples()
        self.capture = nil
        let id = session
        let choice = settings
        let fallbackAppName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let contextBox = PolishContextBox(PolishPrompt.makeContext(appName: fallbackAppName, windowTitle: ""))

        // 2. Launch ASR -> Online Polish / NumberNormalization immediately on a high-priority
        // background task with zero MainActor round-trip between ASR completion and Polish launch.
        let task = Task.detached(priority: .userInitiated) { [weak self] () throws -> PipelineOutcome in
            if choice.polishEnabled {
                // Keep the Polish endpoint socket hot in parallel while ASR runs.
                CloudRecognition.prewarmEndpoints(for: choice, includeASR: false, includePolish: true)
            }

            let asrStart = ProcessInfo.processInfo.systemUptime
            let asrKey = choice.recognitionMode == .online ? Keychain.read(account: choice.asrKeyAccount) : ""
            let raw = try await RecordingRecognition.transcribe(samples, settings: choice, key: asrKey)
            let asrMs = (ProcessInfo.processInfo.systemUptime - asrStart) * 1000
            try Task.checkCancellation()

            let rawText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else {
                return PipelineOutcome(text: "", warning: nil, asrMs: asrMs, polishMs: nil)
            }

            let finalText: String
            var warning: String?
            var polishMs: Double?
            if choice.polishEnabled {
                Task { @MainActor [weak self] in
                    guard let self, self.session == id, self.phase == .processing else { return }
                    self.message = "正在润色…"
                }
                let polishStart = ProcessInfo.processInfo.systemUptime
                do {
                    finalText = try await PolishClient.polish(
                        rawText,
                        settings: choice,
                        key: Keychain.read(account: AppSettings.polishKeyAccount),
                        context: contextBox.value
                    )
                    polishMs = (ProcessInfo.processInfo.systemUptime - polishStart) * 1000
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    AppLog.shared.error("Polish failed: \(error.localizedDescription)")
                    warning = "润色失败，已使用识别结果：" + error.localizedDescription
                    finalText = await Self.normalizeASRText(rawText)
                    polishMs = (ProcessInfo.processInfo.systemUptime - polishStart) * 1000
                }
            } else {
                finalText = await Self.normalizeASRText(rawText)
            }

            return PipelineOutcome(
                text: finalText,
                warning: warning,
                asrMs: asrMs,
                polishMs: polishMs
            )
        }
        pipelineTask = task

        // 3. While ASR is already in flight, capture focus + window title + clipboard snapshot,
        // then stop AVAudioEngine asynchronously and play stop cue off the critical path.
        audioLevel = 0
        message = "正在识别…"
        var captureError: Error?
        do {
            try delivery.capture()
            contextBox.update(delivery.polishingContext)
            delivery.prepareClipboardSnapshot()
        } catch {
            captureError = error
        }
        stopEngineAsync()
        if startCue?.isPlaying == true { startCue?.stop() }
        stopCue?.volume = RecordingCue.playbackVolume
        stopCue?.play()

        return Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self else { return }
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(180)) } catch { return }
                guard let self, self.session == id, self.phase == .processing else { return }
                AppLog.shared.error("Recognition timeout")
                self.failRecording(Failure("识别超时，请检查模型或网络后重试。"))
            }
            defer {
                timeout.cancel()
                if self.session == id {
                    self.pipelineTask = nil
                    self.operationTask = nil
                    self.cleanup()
                    self.delivery.end()
                    self.phase = .idle
                }
                AppLog.shared.info("Processing finished phase=\(self.phase)")
            }
            do {
                if let captureError {
                    task.cancel()
                    throw captureError
                }
                let outcome = try await task.value
                guard self.session == id else { return }
                guard !outcome.text.isEmpty else {
                    self.needsAttention = true
                    self.message = "未检测到有效语音，未输入文字。"
                    return
                }
                let deliverStart = ProcessInfo.processInfo.systemUptime
                do {
                    try await self.delivery.deliver(outcome.text)
                } catch {
                    self.text = outcome.text
                    throw error
                }
                guard self.session == id else { return }
                let deliverMs = (ProcessInfo.processInfo.systemUptime - deliverStart) * 1000
                let totalSeconds = ProcessInfo.processInfo.systemUptime - stopStartedAt
                self.text = outcome.text
                var breakdown = String(format: "识别 %.0fms", outcome.asrMs)
                if let polishMs = outcome.polishMs {
                    breakdown += String(format: " · 润色 %.0fms", polishMs)
                }
                breakdown += String(format: " · 输入 %.0fms · 共 %.2fs", deliverMs, totalSeconds)
                self.timingSummary = breakdown
                self.message = outcome.warning ?? "已输入"
                AppLog.shared.info("Recognition delivered \(breakdown)")
            } catch is CancellationError {
                return
            } catch {
                guard self.session == id else { return }
                self.pipelineTask?.cancel()
                self.needsAttention = true
                self.message = error.localizedDescription
                AppLog.shared.error("Recognition failed: \(error.localizedDescription)")
                self.preserveResult()
            }
        }
    }
    private static func normalizeASRText(_ raw: String) async -> String {
        do {
            return try await NumberNormalization.shared.normalize(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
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
    private func stopEngine() {
        guard let engine else {
            tapInstalled = false
            return
        }
        AppLog.shared.info("Stopping audio engine tapInstalled=\(tapInstalled)")
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        self.engine = nil
    }
    private func stopEngineAsync() {
        guard let engine else {
            tapInstalled = false
            return
        }
        let hadTap = tapInstalled
        tapInstalled = false
        self.engine = nil
        AppLog.shared.info("Stopping audio engine async tapInstalled=\(hadTap)")
        DispatchQueue.global(qos: .userInitiated).async {
            engine.stop()
            if hadTap {
                engine.inputNode.removeTap(onBus: 0)
            }
        }
    }
    private func ensureAudioPlayers() {
        if startCue == nil { startCue = RecordingCue.start.sound }
        if stopCue == nil { stopCue = RecordingCue.stop.sound }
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
        if error is CancellationError {
            AppLog.shared.info("Reset recording phase=\(phase): cancelled")
        } else {
            AppLog.shared.error("Reset recording phase=\(phase): \(error.localizedDescription)")
        }
        holdTask?.cancel(); holdTask = nil; hotKey.suppressRelease()
        operationTask?.cancel(); operationTask = nil
        session = UUID(); pipelineTask?.cancel(); pipelineTask = nil
        stopEngine()
        startCue?.stop(); stopCue?.stop(); cleanup(); audioLevel = 0; needsAttention = true; message = error.localizedDescription
        delivery.end(); phase = .idle; if preserve { preserveResult() }
    }
    func shutdown() {
        guard phase != .idle else {
            stopEngine()
            cleanup()
            delivery.end()
            return
        }
        failRecording(CancellationError(), preserve: false)
    }
    func requestAccessibility() { AccessibilityPermission.request() }
    func runLocalRecognitionSmoke() async {
        var report: [String: Any] = [
            "noAPIRequests": true,
            "noMicrophone": true,
            "noTextInjection": true
        ]
        do {
            guard let file = Bundle.module.url(
                forResource: "api-test",
                withExtension: "wav",
                subdirectory: "Resources"
            ) else { throw Failure("测试音频缺失。") }
            let samples = try AudioSamples.load(file)
            var results: [[String: Any]] = []
            for localModel in LocalModel.allCases where localModel.installed {
                var settings = AppSettings()
                settings.recognitionMode = .local
                settings.localModel = localModel
                let tick = Date()
                let text = try await RecordingRecognition.transcribe(samples, settings: settings)
                results.append([
                    "model": localModel.title,
                    "text": text,
                    "seconds": Date().timeIntervalSince(tick)
                ])
            }
            report["models"] = results
            report["success"] = !results.isEmpty && results.allSatisfy {
                !($0["text"] as? String ?? "").isEmpty
            }
        } catch {
            report["success"] = false
            report["error"] = error.localizedDescription
        }
        let url = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["VOICEINPUT_SMOKE_REPORT"]
                ?? "/private/tmp/speakeasy-recognition-smoke.json"
        )
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
        }
    }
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

@MainActor
final class AudioActivityView: NSView {
    static let size = NSSize(width: 104, height: 38)
    private let model: DictationModel
    private var timer: Timer?
    private var phaseObservation: AnyCancellable?

    init(model: DictationModel) {
        self.model = model
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("取消本次录音")
        toolTip = "取消本次录音，也可长按 F13"
        phaseObservation = model.$phase.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.updateAnimation()
        }
    }

    required init?(coder: NSCoder) {
        self.model = DictationModel()
        super.init(coder: coder)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAnimation()
    }

    private func updateAnimation() {
        timer?.invalidate()
        timer = nil
        guard window != nil, model.phase != .idle else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.model.phase != .idle else { return }
                self.needsDisplay = true
            }
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        cancelFromOverlay()
    }

    func cancelFromOverlay() {
        AppLog.shared.info("Overlay cancel clicked phase=\(model.phase)")
        model.cancelRecording()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.5).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()

        let centerY = bounds.midY
        NSColor.white.setStroke()
        let circle = NSBezierPath(ovalIn: NSRect(x: 10, y: centerY - 9.5, width: 19, height: 19))
        circle.lineWidth = 1.8
        circle.stroke()

        NSColor.white.setFill()
        NSBezierPath(
            roundedRect: NSRect(x: 16, y: centerY - 3.5, width: 7, height: 7),
            xRadius: 1.2,
            yRadius: 1.2
        ).fill()

        let waveColor = model.recording ? NSColor.white : NSColor.systemOrange
        waveColor.setFill()
        for index in 0..<7 {
            let pulse = (sin(Date.timeIntervalSinceReferenceDate * 7 + Double(index)) + 1) / 2
            let height = 4 + 21 * max(0.15, model.audioLevel) * pulse
            let bar = NSRect(x: 37 + CGFloat(index) * 8, y: centerY - height / 2, width: 4, height: height)
            NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
        }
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
