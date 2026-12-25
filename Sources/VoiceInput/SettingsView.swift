import SwiftUI
import AppKit

@MainActor
final class SettingsDraft: ObservableObject {
    @Published var selection = AppSettings.load()
    @Published var asrKey = ""
    @Published var polishKey = ""
    @Published var status = ""
    @Published var testingASR = false
    @Published var testingPolish = false
    @Published private(set) var savedSelection = AppSettings()
    @Published private(set) var savedASRKey = ""
    @Published private(set) var savedPolishKey = ""
    private let writeKey: @Sendable (String, String) -> Bool
    private var loading = false

    init(writeKey: @escaping @Sendable (String, String) -> Bool = { Keychain.save($0, account: $1) }) {
        self.writeKey = writeKey
    }

    var dirty: Bool {
        guard loading else { return false }
        return selection != savedSelection ||
            trimmed(asrKey) != savedASRKey ||
            trimmed(polishKey) != savedPolishKey
    }
    var busy: Bool { testingASR || testingPolish }
    var hasSavedASRKey: Bool { !savedASRKey.isEmpty }
    var hasSavedPolishKey: Bool { !savedPolishKey.isEmpty }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func load(defaults: UserDefaults = .standard) {
        guard !loading else { return }
        loading = true
        selection = .load(defaults)
        savedSelection = selection
    }

    func loadKeys(
        readKey: @escaping @Sendable (String) -> String = { Keychain.read(account: $0) }
    ) async {
        async let asr = Task.detached { readKey(AppSettings.asrKeyAccount) }.value
        async let polish = Task.detached { readKey(AppSettings.polishKeyAccount) }.value
        let (a, p) = await (asr, polish)
        savedASRKey = a
        savedPolishKey = p
        if asrKey.isEmpty { asrKey = a }
        if polishKey.isEmpty { polishKey = p }
    }

    func save(defaults: UserDefaults = .standard) async {
        do {
            if selection.asrMode == .online {
                _ = try selection.validatedASRURL()
                _ = try AppSettings.parseExtraParams(selection.asrExtraParams, label: "ASR")
            }
            if selection.polishEnabled && selection.polishMode == .online {
                _ = try selection.validatedPolishURL()
                _ = try AppSettings.parseExtraParams(selection.polishExtraParams, label: "润色")
            }
        } catch {
            status = error.localizedDescription
            return
        }

        let newASRKey = trimmed(asrKey)
        let newPolishKey = trimmed(polishKey)
        let writer = writeKey

        if newASRKey != savedASRKey {
            let ok = await Task.detached { writer(newASRKey, AppSettings.asrKeyAccount) }.value
            guard ok else {
                status = "ASR 密钥保存失败，请允许系统钥匙串访问后重试。"
                return
            }
            savedASRKey = newASRKey
            asrKey = newASRKey
        }
        if newPolishKey != savedPolishKey {
            let ok = await Task.detached { writer(newPolishKey, AppSettings.polishKeyAccount) }.value
            guard ok else {
                status = "润色密钥保存失败，请允许系统钥匙串访问后重试。"
                return
            }
            savedPolishKey = newPolishKey
            polishKey = newPolishKey
        }

        selection.save(defaults)
        savedSelection = selection
        CloudClient.prewarmEndpoints(for: selection, force: true)
        status = "设置已保存，下次录音生效。"
        AppLog.shared.info("Settings saved asrMode=\(selection.asrMode.rawValue) polishMode=\(selection.polishMode.rawValue) polishEnabled=\(selection.polishEnabled)")
    }

    func clearKey(account: String) async {
        let writer = writeKey
        let cleared = await Task.detached { writer("", account) }.value
        guard cleared else {
            status = "清空密钥失败，请允许系统钥匙串访问后重试。"
            return
        }
        if account == AppSettings.asrKeyAccount {
            asrKey = ""
            savedASRKey = ""
            status = "已清空 ASR 密钥。"
        } else {
            polishKey = ""
            savedPolishKey = ""
            status = "已清空润色密钥。"
        }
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
            let output = try await RecordingRecognition.transcribe(
                AudioSamples.load(file),
                wavURL: file,
                settings: selection,
                key: trimmed(asrKey)
            )
            status = "ASR 通过：" + String(output.prefix(110))
        } catch {
            status = "ASR 测试失败：" + error.localizedDescription
        }
    }

    func testPolish() async {
        guard !testingPolish else { return }
        testingPolish = true
        status = "正在测试润色…"
        defer { testingPolish = false }
        do {
            let sample = "嗯那个我想问一下就是这个导出的功能啊我导出的时候它好像就是卡住了"
            let output: String
            switch selection.polishMode {
            case .local:
                guard let pack = selection.polishLocalPack else { throw Failure("未选择本地润色模型。") }
                output = try await LocalInference.polish(sample, pack: pack, level: selection.polishLevel)
            case .online:
                output = try await CloudClient.polish(sample, settings: selection, key: trimmed(polishKey))
            }
            status = "润色通过：" + String(output.prefix(110))
        } catch {
            status = "润色测试失败：" + error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: DictationModel
    @StateObject private var draft: SettingsDraft
    @StateObject private var downloader = ModelDownloadManager.shared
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

            // 保留现有权限申请区域（兼容 macOS 27.3 系统与 App 保护覆盖）
            HStack {
                Label(
                    permissionTitle,
                    systemImage: permission == .allApplications ? "checkmark.shield" : "exclamationmark.shield"
                )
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
                VStack(alignment: .leading, spacing: 10) {
                    asrSection
                    polishSection
                }
                .padding(.trailing, 4)
            }

            HStack {
                Text("密钥保存在系统钥匙串；修改后需手动保存")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                .frame(height: 40, alignment: .topLeading)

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
            downloader.refreshAllStates()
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
        case .allApplications: return "自动输入权限已授权"
        }
    }

    // MARK: - 语音识别模型

    private var asrSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("语音识别模型").font(.headline)
                    Spacer()
                    Picker("运行模式", selection: $draft.selection.asrMode) {
                        ForEach(ModelMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 120)
                }

                if draft.selection.asrMode == .local {
                    localModelList(
                        packs: ModelCatalog.asrModels,
                        selectedID: $draft.selection.asrLocalModelID
                    )
                    Text("模型目录：~/Library/Application Support/speakeasy/models（来源：say-it 官方清单）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("模型类型", selection: $draft.selection.asrAPIFormat) {
                        ForEach(APIFormat.asrFormats) { fmt in
                            Text(fmt.title).tag(fmt)
                        }
                    }
                    TextField("接口地址 (HTTPS 或 localhost)", text: $draft.selection.asrEndpoint)
                    HStack {
                        TextField("模型名称", text: $draft.selection.asrModel)
                        SecureField("API 密钥", text: $draft.asrKey)
                    }
                    TextField("其他参数 JSON（可选，如 {\"language\":\"zh\"}）", text: $draft.selection.asrExtraParams)
                        .font(.system(.caption, design: .monospaced))
                    HStack {
                        Button("清空已保存密钥", role: .destructive) {
                            Task { await draft.clearKey(account: AppSettings.asrKeyAccount) }
                        }
                        .disabled(!draft.hasSavedASRKey || draft.busy)
                        Spacer()
                        if draft.testingASR { ProgressView().controlSize(.small) }
                        Button("测试 ASR") { Task { await draft.testASR() } }
                            .disabled(draft.busy || model.busy)
                    }
                    .font(.caption)
                }
            }
            .padding(8)
        }
    }

    // MARK: - 润色模型

    private var polishSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("润色模型", isOn: $draft.selection.polishEnabled)
                        .font(.headline)
                    Spacer()
                    Picker("运行模式", selection: $draft.selection.polishMode) {
                        ForEach(ModelMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 120)
                    .disabled(!draft.selection.polishEnabled)
                }

                if draft.selection.polishEnabled {
                    HStack(spacing: 12) {
                        Picker("整理程度", selection: $draft.selection.polishLevel) {
                            ForEach(SayItRules.PolishLevel.allCases) { level in
                                Text(level.title).tag(level)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 170)

                        if draft.selection.polishMode == .online {
                            Picker("模板", selection: $draft.selection.polishTemplate) {
                                ForEach(SayItRules.PolishTemplate.allCases) { tpl in
                                    Text(tpl.title).tag(tpl)
                                }
                            }
                        }
                        Spacer()
                    }
                    .font(.caption)

                    if draft.selection.polishMode == .local {
                        localModelList(
                            packs: ModelCatalog.polishModels,
                            selectedID: $draft.selection.polishLocalModelID
                        )
                        Text("使用 say-it SayIt-Polish v2.2 提示词与自适应思考规则；失败时自动回退原文。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("模型类型", selection: $draft.selection.polishAPIFormat) {
                            ForEach(APIFormat.polishFormats) { fmt in
                                Text(fmt.title).tag(fmt)
                            }
                        }
                        TextField("接口地址 (HTTPS 或 localhost)", text: $draft.selection.polishEndpoint)
                        HStack {
                            TextField("模型名称", text: $draft.selection.polishModel)
                            SecureField("API 密钥", text: $draft.polishKey)
                        }
                        TextField("其他参数 JSON（可选，如 {\"temperature\":0.2,\"max_tokens\":2048}）", text: $draft.selection.polishExtraParams)
                            .font(.system(.caption, design: .monospaced))
                        HStack {
                            Button("清空已保存密钥", role: .destructive) {
                                Task { await draft.clearKey(account: AppSettings.polishKeyAccount) }
                            }
                            .disabled(!draft.hasSavedPolishKey || draft.busy)
                            Spacer()
                            if draft.testingPolish { ProgressView().controlSize(.small) }
                            Button("测试润色") { Task { await draft.testPolish() } }
                                .disabled(draft.busy || model.busy)
                        }
                        .font(.caption)
                    }
                } else {
                    Text("已关闭润色，仅执行 say-it 本地文本清理规则后直接输入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
        }
    }

    // MARK: - Downloadable Local Model List

    private func localModelList(packs: [ModelPackSpec], selectedID: Binding<String>) -> some View {
        VStack(spacing: 4) {
            ForEach(packs) { pack in
                let isSelected = selectedID.wrappedValue == pack.id
                let state = downloader.state(for: pack)
                HStack(spacing: 8) {
                    Button {
                        selectedID.wrappedValue = pack.id
                    } label: {
                        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(pack.name).font(.caption.weight(isSelected ? .semibold : .regular))
                            Text(pack.quantization)
                                .font(.caption2)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.15))
                                .cornerRadius(3)
                            Text(pack.engine.label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(pack.formattedSize)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        switch state {
                        case .downloading(let progress, let done, let total, let bps):
                            HStack(spacing: 6) {
                                ProgressView(value: progress)
                                    .frame(maxWidth: 140)
                                let speed = bps > 0 ? " · \(ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file))/s" : ""
                                Text("\(Int(progress * 100))% (\(ByteCountFormatter.string(fromByteCount: done, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)))\(speed)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        case .verifying(let file):
                            Text("正在校验 \(file)…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        case .paused(let progress, _, _):
                            Text("已暂停 \(Int(progress * 100))%")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        case .failed(let message):
                            Text(message)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        default:
                            EmptyView()
                        }
                    }

                    Spacer()

                    switch state {
                    case .notInstalled, .failed:
                        Button("下载") { downloader.startDownload(pack) }
                            .controlSize(.small)
                    case .paused:
                        Button("继续") { downloader.startDownload(pack) }
                            .controlSize(.small)
                        Button("删除", role: .destructive) { downloader.cancelAndDelete(pack) }
                            .controlSize(.small)
                    case .downloading:
                        Button("暂停") { downloader.pauseDownload(pack) }
                            .controlSize(.small)
                    case .verifying:
                        ProgressView().controlSize(.small)
                    case .installed:
                        Label("已下载", systemImage: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                        Button("删除", role: .destructive) { downloader.cancelAndDelete(pack) }
                            .controlSize(.small)
                    }
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
                .cornerRadius(6)
            }
        }
    }
}
