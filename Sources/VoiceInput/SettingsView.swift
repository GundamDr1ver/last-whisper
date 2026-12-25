import SwiftUI
import AppKit

@MainActor
final class SettingsDraft: ObservableObject {
    @Published var selection = AppSettings.load()
    @Published var keys: [String: String] = [:]
    @Published var status = ""
    @Published var testingASR = false
    @Published var testingPolish = false
    @Published private(set) var savedFingerprint: [String] = []
    @Published private(set) var savedKeys: [String: String] = [:]
    private let writeKey: @Sendable (String, String) -> Bool
    private var loading = false

    init(writeKey: @escaping @Sendable (String, String) -> Bool = { Keychain.save($0, account: $1) }) {
        self.writeKey = writeKey
    }

    var fingerprint: [String] {
        [
            selection.recognitionMode.rawValue,
            selection.localModel.rawValue,
            selection.asrProviderID,
            selection.asrEndpoint,
            selection.asrModel,
            selection.polishEnabled ? "1" : "0",
            selection.polishAPIFormat.rawValue,
            selection.polishEndpoint,
            selection.polishModel,
            selection.polishExtraParams
        ]
    }

    var dirty: Bool {
        guard loading else { return false }
        if fingerprint != savedFingerprint { return true }
        if selection.recognitionMode == .online,
           currentKey(selection.asrKeyAccount) != (savedKeys[selection.asrKeyAccount] ?? "") {
            return true
        }
        if selection.polishEnabled,
           currentKey(AppSettings.polishKeyAccount) != (savedKeys[AppSettings.polishKeyAccount] ?? "") {
            return true
        }
        return false
    }

    var busy: Bool { testingASR || testingPolish }
    var hasSavedASRKey: Bool { !(savedKeys[selection.asrKeyAccount] ?? "").isEmpty }
    var hasSavedPolishKey: Bool { !(savedKeys[AppSettings.polishKeyAccount] ?? "").isEmpty }
    var hasSavedKey: Bool { hasSavedASRKey }

    private var keyAccounts: [String] {
        var accounts = [selection.asrKeyAccount]
        if !accounts.contains(AppSettings.polishKeyAccount) { accounts.append(AppSettings.polishKeyAccount) }
        return accounts
    }

    private func currentKey(_ account: String) -> String {
        (keys[account] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func load(defaults: UserDefaults = .standard) {
        guard !loading else { return }
        loading = true
        selection = .load(defaults)
        savedFingerprint = fingerprint
    }

    func loadKeys(
        readKey: @escaping @Sendable (String) -> String = { Keychain.read(account: $0) }
    ) async {
        for account in keyAccounts where savedKeys[account] == nil {
            let value = await Task.detached { readKey(account) }.value
            savedKeys[account] = value
            if keys[account] == nil { keys[account] = value }
        }
    }

    var asrProviderBinding: Binding<String> {
        Binding(
            get: { self.selection.asrProviderID },
            set: { id in
                guard let provider = ASRProvider.presets.first(where: { $0.id == id }) else { return }
                self.selection.selectASR(provider)
            }
        )
    }

    var polishFormatBinding: Binding<PolishAPIFormat> {
        Binding(
            get: { self.selection.polishAPIFormat },
            set: { format in self.selection.selectPolishAPIFormat(format) }
        )
    }

    func keyBinding(_ account: String) -> Binding<String> {
        Binding(get: { self.keys[account] ?? "" }, set: { self.editKey($0, account: account) })
    }

    func editKey(_ value: String, account: String) {
        keys[account] = value
        AppLog.shared.info("Key edited account=\(account) empty=\(value.isEmpty)")
        status = "密钥尚未保存，请点击“保存设置”。"
    }

    func save(defaults: UserDefaults = .standard) async {
        let snapshot = selection
        let asrAccount = snapshot.asrKeyAccount
        let polishAccount = AppSettings.polishKeyAccount
        let asrKey = currentKey(asrAccount)
        let polishKey = currentKey(polishAccount)

        if snapshot.recognitionMode == .online {
            guard !asrKey.isEmpty else {
                status = "请填写 ASR API 密钥。"
                return
            }
            do {
                _ = try snapshot.validatedASRURL()
            } catch {
                status = error.localizedDescription
                return
            }
        }
        if snapshot.polishEnabled {
            guard !polishKey.isEmpty else {
                status = "请填写润色 API 密钥。"
                return
            }
            do {
                _ = try snapshot.validatedPolishURL()
                _ = try snapshot.validatedPolishExtraParams()
            } catch {
                status = error.localizedDescription
                return
            }
        }

        let writer = writeKey
        if snapshot.recognitionMode == .online {
            let saved = await Task.detached { writer(asrKey, asrAccount) }.value
            guard saved else {
                status = "ASR 密钥保存失败，请允许系统钥匙串访问后重试。"
                AppLog.shared.error("Keychain save failed for account=\(asrAccount)")
                return
            }
        }
        if snapshot.polishEnabled {
            let saved = await Task.detached { writer(polishKey, polishAccount) }.value
            guard saved else {
                status = "润色密钥保存失败，请允许系统钥匙串访问后重试。"
                AppLog.shared.error("Keychain save failed for account=\(polishAccount)")
                return
            }
        }
        guard selection == snapshot else {
            status = "设置在保存期间发生变化，请再次保存。"
            return
        }

        selection.save(defaults)
        CloudRecognition.prewarmEndpoints(for: snapshot, force: true)
        if snapshot.recognitionMode == .online {
            keys[asrAccount] = asrKey
            savedKeys[asrAccount] = asrKey
        }
        if snapshot.polishEnabled {
            keys[polishAccount] = polishKey
            savedKeys[polishAccount] = polishKey
        }
        savedFingerprint = fingerprint
        if snapshot.recognitionMode == .local, !snapshot.localModel.installed {
            status = "设置已保存；请先下载所选本地模型再开始录音。"
        } else {
            status = "设置已保存，下次录音生效。"
        }
        AppLog.shared.info(
            "Settings saved ASR=\(snapshot.recognitionMode.rawValue) provider=\(snapshot.asrProviderID) polish=\(snapshot.polishEnabled)"
        )
        if snapshot.recognitionMode == .online {
            Task { await LocalRecognition.shared.unload() }
        }
    }

    func clearSavedASRKey(readKey _: @escaping @Sendable (String) -> String = { Keychain.read(account: $0) }) async {
        let account = selection.asrKeyAccount
        let writer = writeKey
        let cleared = await Task.detached { writer("", account) }.value
        guard cleared else {
            status = "清空密钥失败，请允许系统钥匙串访问后重试。"
            AppLog.shared.error("Keychain delete failed for account=\(account)")
            return
        }
        guard selection.asrKeyAccount == account else {
            savedKeys[account] = ""
            status = "已清空原服务的密钥。"
            return
        }
        keys[account] = ""
        savedKeys[account] = ""
        status = "已清空当前 ASR 服务的密钥。"
        AppLog.shared.info("Keychain key cleared account=\(account)")
    }

    /// Compatibility name for the old ASR-only settings screen.
    func clearSavedKey(readKey: @escaping @Sendable (String) -> String = { Keychain.read(account: $0) }) async {
        await clearSavedASRKey(readKey: readKey)
    }

    func clearSavedPolishKey() async {
        let account = AppSettings.polishKeyAccount
        let writer = writeKey
        let cleared = await Task.detached { writer("", account) }.value
        guard cleared else {
            status = "清空润色密钥失败，请允许系统钥匙串访问后重试。"
            AppLog.shared.error("Keychain delete failed for account=\(account)")
            return
        }
        keys[account] = ""
        savedKeys[account] = ""
        status = "已清空在线润色密钥。"
        AppLog.shared.info("Keychain key cleared account=\(account)")
    }

    func testASR() async {
        guard !testingASR else { return }
        testingASR = true
        status = selection.recognitionMode == .local ? "正在测试本地 ASR…" : "正在测试 ASR…"
        defer { testingASR = false }
        do {
            guard let file = Bundle.module.url(forResource: "api-test", withExtension: "wav", subdirectory: "Resources") else {
                throw Failure("测试音频缺失。")
            }
            let samples = try AudioSamples.load(file)
            let output: String
            if selection.recognitionMode == .local {
                guard selection.localModel.installed else {
                    throw Failure("请先下载所选本地模型。")
                }
                output = try await RecordingRecognition.transcribe(samples, settings: selection)
                status = "本地 ASR 通过：" + String(output.prefix(110))
            } else {
                output = try await CloudRecognition.transcribe(
                    samples,
                    settings: selection,
                    key: keys[selection.asrKeyAccount] ?? ""
                )
                status = "ASR 通过：" + String(output.prefix(110))
            }
        } catch {
            status = "ASR 测试失败：" + error.localizedDescription
        }
    }

    func testPolish() async {
        guard !testingPolish else { return }
        testingPolish = true
        status = "正在测试在线润色…"
        defer { testingPolish = false }
        do {
            let context = PolishPrompt.makeContext(appName: "Xcode", windowTitle: "speakeasy 测试")
            let output = try await PolishClient.polish(
                PolishClient.testText,
                settings: selection,
                key: keys[AppSettings.polishKeyAccount] ?? "",
                context: context
            )
            status = "润色通过：" + String(output.prefix(110))
        } catch {
            status = "润色测试失败：" + error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: DictationModel
    @StateObject private var draft = SettingsDraft()
    @ObservedObject private var downloads = ModelDownloads.shared
    @State private var permission = AccessibilityPermission.status()
    private let preview: Bool

    @MainActor
    init(model: DictationModel, draft: SettingsDraft? = nil, preview: Bool = false) {
        self.model = model
        _draft = StateObject(wrappedValue: draft ?? SettingsDraft())
        self.preview = preview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("speakeasy 设置").font(.title2.bold())
            Text("短按 F13 开始／停止输入，长按取消；点击悬浮条也可取消。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Label(permissionTitle, systemImage: permission == .allApplications ? "checkmark.shield" : "exclamationmark.shield")
                Spacer()
                if AccessibilityPermission.requiresManualApproval {
                    Button(permission == .limited ? "管理权限" : "打开权限列表") {
                        AccessibilityPermission.openSettings()
                    }
                    .disabled(permission == .allApplications)
                } else {
                    Button("请求权限") {
                        AccessibilityPermission.request()
                        permission = AccessibilityPermission.status()
                    }
                    .disabled(permission == .allApplications)
                    Button("系统设置") {
                        AccessibilityPermission.openSettings()
                    }
                }
            }
            .font(.caption)
            .frame(height: 30)
            if AccessibilityPermission.requiresManualApproval, permission != .allApplications {
                Text("请在系统设置中手动添加 speakeasy 并开启访问权限；若按 App 授权，请逐一允许需要使用听写的 App。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    asrSection
                    polishSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }

            HStack {
                Text(draft.status)
                    .font(.caption)
                    .foregroundStyle(draft.status.contains("失败") ? Color.orange : Color.secondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .topLeading)
                Spacer(minLength: 8)
                Button("保存设置") { Task { await draft.save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.dirty || draft.busy)
                    .keyboardShortcut(.defaultAction)
            }

            HStack {
                Text("诊断日志：~/.speakeasy/logs/speakeasy.log")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("打开日志文件夹") {
                    NSWorkspace.shared.open(AppLog.shared.fileURL.deletingLastPathComponent())
                }
                .font(.caption)
            }
        }
        .textFieldStyle(.roundedBorder)
        .task {
            guard !preview else { return }
            draft.load()
            await draft.loadKeys()
        }
        .task(id: draft.selection.asrKeyAccount) {
            guard !preview else { return }
            await draft.loadKeys()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permission = AccessibilityPermission.status()
        }
    }

    private var permissionTitle: String {
        switch permission {
        case .denied: return "请授予辅助功能权限"
        case .limited: return "已授权部分 App"
        case .allApplications: return "辅助功能权限已授权"
        }
    }

    private var asrSection: some View {
        GroupBox("语音识别") {
            VStack(alignment: .leading, spacing: 9) {
                Picker("识别方式", selection: $draft.selection.recognitionMode) {
                    ForEach(RecognitionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                if draft.selection.recognitionMode == .online {
                    onlineASROptions
                } else {
                    localASROptions
                }
            }
            .padding(8)
        }
    }

    private var onlineASROptions: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("预设", selection: draft.asrProviderBinding) {
                ForEach(ASRProvider.presets) { provider in
                    Text(provider.title).tag(provider.id)
                }
            }
            TextField("接口地址", text: $draft.selection.asrEndpoint)
            HStack {
                TextField("模型名称", text: $draft.selection.asrModel)
                SecureField("API 密钥", text: draft.keyBinding(draft.selection.asrKeyAccount))
            }
            HStack {
                Text("密钥仅在点击“保存设置”后写入")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("清空已保存密钥", role: .destructive) {
                    Task { await draft.clearSavedASRKey() }
                }
                .disabled(!draft.hasSavedASRKey || draft.busy)
            }
            HStack {
                if draft.testingASR { ProgressView().controlSize(.small) }
                Spacer()
                Button("测试 ASR API") { Task { await draft.testASR() } }
                    .disabled(draft.busy || model.busy)
            }
        }
    }

    private var localASROptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(LocalModel.allCases, id: \.self) { localModel in
                HStack(spacing: 10) {
                    Button {
                        draft.selection.localModel = localModel
                    } label: {
                        Image(systemName: draft.selection.localModel == localModel ? "largecircle.fill.circle" : "circle")
                    }
                    .buttonStyle(.plain)
                    .disabled(downloads.removing.contains(localModel))
                    .accessibilityLabel("选择 " + localModel.title)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(localModel.title).font(.callout)
                        Text(downloads.messages[localModel] ?? (localModel.installed ? "已安装 · \(localModel.detail)" : localModel.detail))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    if downloads.removing.contains(localModel) {
                        ProgressView().controlSize(.small)
                    } else if let progress = downloads.progress[localModel] {
                        CircularDownloadProgress(value: progress)
                        Button("取消") { downloads.cancel(localModel) }.font(.caption)
                    } else if localModel.installed {
                        Button("删除", role: .destructive) {
                            Task {
                                guard self.model.phase == .idle else { return }
                                await downloads.remove(localModel)
                            }
                        }
                        .disabled(self.model.phase != .idle)
                        .accessibilityLabel("删除 " + localModel.title)
                    } else {
                        Button(downloads.messages[localModel]?.hasPrefix("下载失败") == true ? "重试" : "下载") {
                            downloads.download(localModel)
                        }
                    }
                }
                .frame(minHeight: 42)
            }
            HStack {
                if draft.testingASR { ProgressView().controlSize(.small) }
                Text("本地识别仅在本机处理，不上传音频。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("测试本地 ASR") { Task { await draft.testASR() } }
                    .disabled(draft.busy || model.busy)
            }
        }
    }

    private var polishSection: some View {
        GroupBox("在线润色") {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Toggle("启用在线润色", isOn: $draft.selection.polishEnabled)
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text("仅支持在线 API，识别后追加一次文本请求")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker("API 标准", selection: draft.polishFormatBinding) {
                    ForEach(PolishAPIFormat.allCases) { format in
                        Text(format.title).tag(format)
                    }
                }
                TextField("接口地址", text: $draft.selection.polishEndpoint)
                HStack {
                    TextField("模型名称", text: $draft.selection.polishModel)
                    SecureField("API 密钥", text: draft.keyBinding(AppSettings.polishKeyAccount))
                }
                Text("其他参数 JSON（会合并进请求体）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $draft.selection.polishExtraParams)
                    .frame(minHeight: 54, maxHeight: 76)
                    .font(.system(.callout, design: .monospaced))
                HStack {
                    Text("密钥仅在点击“保存设置”后写入")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清空已保存密钥", role: .destructive) {
                        Task { await draft.clearSavedPolishKey() }
                    }
                    .disabled(!draft.hasSavedPolishKey || draft.busy)
                }
                HStack {
                    if draft.testingPolish { ProgressView().controlSize(.small) }
                    Text("失败时回退到识别结果，不会输入半句话。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("测试润色 API") { Task { await draft.testPolish() } }
                        .disabled(draft.busy || model.busy)
                }
            }
            .padding(8)
        }
    }
}

struct CircularDownloadProgress: View {
    let value: Double
    var body: some View {
        ZStack {
            Circle().stroke(.secondary.opacity(0.2), lineWidth: 3)
            Circle()
                .trim(from: 0, to: value)
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 20, height: 20)
        .accessibilityLabel("下载 \(Int(value * 100))%")
    }
}
