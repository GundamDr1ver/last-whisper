import SwiftUI
import AppKit

private actor KeychainWrites {
    static let shared = KeychainWrites()
    func save(_ value: String, account: String, writer: @Sendable (String, String) -> Bool) -> Bool {
        writer(value, account)
    }
}

@MainActor
final class SettingsDraft: ObservableObject {
    @Published var selection = OnlineSettings.load()
    @Published var keys: [String: String] = [:]
    @Published var status = ""
    @Published var testingASR = false
    @Published private(set) var savingKeys: Set<String> = []
    @Published private(set) var savedFingerprint: [String] = []
    private let writeKey: @Sendable (String, String) -> Bool
    private var keyTasks: [String: Task<Void, Never>] = [:]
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
    var dirty: Bool { loading && fingerprint != savedFingerprint }
    var busy: Bool { testingASR }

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
        if keys[account] == nil {
            let value = await Task.detached { readKey(account) }.value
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

    func keyBinding(_ account: String) -> Binding<String> {
        Binding(get: { self.keys[account] ?? "" }, set: { self.editKey($0, account: account) })
    }

    func editKey(_ value: String, account: String) {
        keys[account] = value
        keyTasks[account]?.cancel()
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            savingKeys.remove(account)
            status = "密钥尚未填写；已存密钥不会因清空输入框而删除。"
            return
        }
        savingKeys.insert(account)
        keyTasks[account] = Task {
            do {
                try await Task.sleep(for: .milliseconds(650))
                try Task.checkCancellation()
            } catch {
                return
            }
            let ok = await KeychainWrites.shared.save(value, account: account, writer: writeKey)
            guard self.keys[account]?.trimmingCharacters(in: .whitespacesAndNewlines) == value else { return }
            self.savingKeys.remove(account)
            self.status = ok ? "密钥已自动保存。" : "密钥保存失败，请允许系统钥匙串访问后重新输入。"
        }
    }

    func save(defaults: UserDefaults = .standard) {
        guard !(keys[selection.asrKeyAccount] ?? "").isEmpty else {
            status = "请填写 ASR API 密钥。"
            return
        }
        do {
            _ = try selection.validatedASRURL()
        } catch {
            status = error.localizedDescription
            return
        }
        selection.save(defaults)
        savedFingerprint = fingerprint
        status = "设置已保存，下次录音生效。"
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
                        if draft.testingASR { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("测试 ASR API") { Task { await draft.testASR() } }
                            .disabled(draft.busy || model.busy)
                    }
                }
                .padding(8)
            }

            Text("密钥输入后会自动保存/更新至系统钥匙串")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("保存设置") { draft.save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.dirty || draft.busy || !draft.savingKeys.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }

            Text(draft.status)
                .font(.caption)
                .foregroundStyle(draft.status.contains("失败") ? Color.orange : Color.secondary)
                .lineLimit(3)
                .frame(height: 44, alignment: .topLeading)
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
