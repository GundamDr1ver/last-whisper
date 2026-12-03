import SwiftUI
import AppKit

@MainActor
final class SettingsDraft: ObservableObject {
    @Published var selection = OnlineSettings.load()
    @Published var keys: [String: String] = [:]
    @Published var status = ""
    @Published var testingASR = false
    @Published private(set) var savedFingerprint: [String] = []
    @Published private(set) var savedKeys: [String: String] = [:]
    private let writeKey: @Sendable (String, String) -> Bool
    private var loading = false

    init(writeKey: @escaping @Sendable (String, String) -> Bool = { Keychain.save($0, account: $1) }) {
        self.writeKey = writeKey
    }

    var fingerprint: [String] {
        [
            selection.asrProviderID,
            selection.asrEndpoint,
            selection.asrModel
        ]
    }
    var dirty: Bool {
        guard loading else { return false }
        return fingerprint != savedFingerprint ||
            currentKey != (savedKeys[selection.asrKeyAccount] ?? "")
    }
    var busy: Bool { testingASR }
    var hasSavedKey: Bool { !(savedKeys[selection.asrKeyAccount] ?? "").isEmpty }
    private var currentKey: String {
        (keys[selection.asrKeyAccount] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
        let account = selection.asrKeyAccount
        guard savedKeys[account] == nil else { return }
        let value = await Task.detached { readKey(account) }.value
        savedKeys[account] = value
        if keys[account] == nil { keys[account] = value }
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

    func keyBinding(_ account: String) -> Binding<String> {
        Binding(get: { self.keys[account] ?? "" }, set: { self.editKey($0, account: account) })
    }

    func editKey(_ value: String, account: String) {
        keys[account] = value
        AppLog.shared.info("Key edited account=\(account) empty=\(value.isEmpty)")
        status = "密钥尚未保存，请点击“保存设置”。"
    }

    func save(defaults: UserDefaults = .standard) async {
        let account = selection.asrKeyAccount
        let key = currentKey
        guard !key.isEmpty else {
            status = "请填写 ASR API 密钥。"
            return
        }
        do {
            _ = try selection.validatedASRURL()
        } catch {
            status = error.localizedDescription
            return
        }
        let writer = writeKey
        let saved = await Task.detached { writer(key, account) }.value
        guard saved else {
            status = "密钥保存失败，请允许系统钥匙串访问后重试。"
            AppLog.shared.error("Keychain save failed for account=\(account)")
            return
        }
        guard selection.asrKeyAccount == account, currentKey == key else {
            savedKeys[account] = key
            status = "密钥在保存期间发生变化，请再次保存。"
            return
        }
        selection.save(defaults)
        keys[account] = key
        savedKeys[account] = key
        savedFingerprint = fingerprint
        status = "设置已保存，下次录音生效。"
        AppLog.shared.info("Settings saved provider=\(selection.asrProviderID)")
    }

    func clearSavedKey(readKey _: @escaping @Sendable (String) -> String = { Keychain.read(account: $0) }) async {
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
        status = "已清空当前服务的密钥。"
        AppLog.shared.info("Keychain key cleared account=\(account)")
    }

    func testASR() async {
        guard !testingASR else { return }
        testingASR = true
        status = "正在测试 ASR…"
        defer { testingASR = false }
        do {
            guard let file = Bundle.module.url(forResource: "api-test", withExtension: "wav", subdirectory: "Resources") else {
                throw Failure("测试音频缺失。")
            }
            let output = try await CloudRecognition.transcribe(
                AudioSamples.load(file),
                settings: selection,
                key: keys[selection.asrKeyAccount] ?? ""
            )
            status = "ASR 通过：" + String(output.prefix(110))
        } catch {
            status = "ASR 测试失败：" + error.localizedDescription
        }
    }

}

struct SettingsView: View {
    @ObservedObject var model: DictationModel
    @StateObject private var draft = SettingsDraft()
    @State private var trusted = AXIsProcessTrusted()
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
                Label(
                    trusted ? "自动输入权限已授权" : "请授予自动输入权限",
                    systemImage: trusted ? "checkmark.shield" : "exclamationmark.shield"
                )
                Spacer()
                Button("请求权限") {
                    trusted = AXIsProcessTrustedWithOptions(
                        [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    )
                }
                .disabled(trusted)
                Button("系统设置") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }
            }
            .font(.caption)
            .frame(height: 30)

            GroupBox("语音识别 API") {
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
                            Task { await draft.clearSavedKey() }
                        }
                        .disabled(!draft.hasSavedKey || draft.busy)
                    }
                    HStack {
                        if draft.testingASR { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("测试 ASR API") { Task { await draft.testASR() } }
                            .disabled(draft.busy || model.busy)
                    }
                }
                .padding(8)
            }

            Text("密钥保存在系统钥匙串；修改后需手动保存")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
            Button("保存设置") { Task { await draft.save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.dirty || draft.busy)
                    .keyboardShortcut(.defaultAction)
            }

            Text(draft.status)
                .font(.caption)
                .foregroundStyle(draft.status.contains("失败") ? Color.orange : Color.secondary)
                .lineLimit(3)
                .frame(height: 44, alignment: .topLeading)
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
            trusted = AXIsProcessTrusted()
        }
    }
}
