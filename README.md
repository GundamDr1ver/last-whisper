# speakeasy

macOS 菜单栏语音输入工具。当前版本：**0.4.9**。

按 F13（或 F5）开始录音，再次按下停止。识别完成后，文本将直接输入到当前应用的光标位置。应用支持在线与本地语音识别，以及可选的在线润色；不保存听写记录，不收集遥测。

## 使用

从菜单栏打开“设置…”，选择识别方式并保存，然后返回目标应用开始听写。

- 录音期间显示音量悬浮条；长按 F13 或点击悬浮条可取消录音。
- 设置窗口打开时显示 Dock 图标。关闭设置后应用继续驻留菜单栏；再次点击 Dock 图标可重新打开设置。
- 首次使用需授予麦克风和辅助功能权限。macOS 27.3 起，需在“系统设置 → 隐私与安全性 → 系统与 App 保护覆盖”中手动添加 speakeasy 并授权；使用临时签名升级后可能需要重新授权。

## 语音识别

### 在线识别

默认使用 MiMo ASR：`https://api.xiaomimimo.com/v1/chat/completions`，模型 `mimo-v2.5-asr`。也可选择千问 ASR 预设；接口地址和模型名称均可修改。

支持 OpenAI 兼容的 Chat Completions（SSE）及 Audio Transcriptions 接口，每次听写上传一段完整音频。

### 本地识别

在设置中切换为“本地”并下载所需模型：

| 模型 | 大小 | 推理运行时 |
| --- | ---: | --- |
| Qwen3-ASR 1.7B Q8（默认） | 2.47 GB | audio.cpp |
| VibeVoice 1.5B | 3.34 GB | audio.cpp |
| Whisper Large v3 Turbo Q8 | 874 MB | whisper.cpp |

模型默认保存在 `~/Library/Application Support/VoiceInput/Models`。下载及安装前会校验大小与 SHA-256，支持取消、重试和删除。

### 在线润色

在线润色默认关闭，仅使用在线 API。支持 OpenAI 兼容 Chat Completions、Anthropic Messages 和 Gemini generateContent 三种标准；默认选中 OpenAI 兼容标准，并填入小米 `mimo-v2.6-flash` 的地址、模型和参数。接口地址、模型及附加 JSON 参数均可修改，切换标准会填入对应默认值。

润色使用随附的提示词，填入应用名称、场景分类、窗口标题和识别文本。应用名称与场景来自前台应用；窗口标题通过 macOS 辅助功能读取当前聚焦窗口。润色失败、超时或输出不完整时，回退到经过本地数字规则处理的 ASR 原文。

API 密钥仅在保存设置后写入系统钥匙串（服务名 `local.voiceinput.api`）。在线识别与在线润色的密钥分别保存。

## 构建

需要 Apple Silicon、macOS 15+、Xcode 工具链、CMake 和 Git。

```sh
git clone https://github.com/GundamDr1ver/last-whisper.git
cd last-whisper
./Scripts/build-native.sh
./Scripts/build-whisper.sh
./Scripts/build-text-normalizer.sh
./Scripts/build-app.sh
swift test
open build/speakeasy.app
```

原生运行时的来源与许可见 [AUDIOCPP-NOTICE.md](AUDIOCPP-NOTICE.md)、[WETEXT-NOTICE.md](WETEXT-NOTICE.md) 及 `Sources/VoiceInput/Resources/NativeLicenses`。版本变更见 [Release-notes-0.4.9.md](Release-notes-0.4.9.md)。

## 许可

本项目及所依赖的第三方组件遵循仓库中的相应许可证。在线识别与在线润色服务的使用受各服务商条款约束。
