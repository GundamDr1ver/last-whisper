# speakeasy

macOS 菜单栏语音输入。按 F13（F5 映射）开始录音，再按一次停止；录音结束后调用在线 ASR，并直接向当前光标位置输入一次。录音时显示音量悬浮条，前端是圆圈内实心方块的停止图标，不显示实时识别文字。点击整条悬浮窗或长按 F13 约 0.6 秒可取消，丢弃本次录音，不输入或复制文字。短按 F13 在松开时停止并输入。

本项目不再包含本地 ASR 模型、模型下载、Whisper、audio.cpp、本地推理运行时或在线润色。

## 设置

默认语音识别为 MiMo ASR：

- 接口：`https://api.xiaomimimo.com/v1/chat/completions`
- 模型：`mimo-v2.5-asr`
- 语言：自动

ASR 的接口地址、模型名均可编辑，也提供千问 ASR 预设。ASR 支持 OpenAI 兼容的音频 `/chat/completions` 以及 `/audio/transcriptions` multipart 接口；聊天接口使用 SSE 流式响应。录音完成后上传一次完整 WAV，不进行分片识别，避免独立分段丢失上下文。

ASR 密钥按服务商分别保存。密钥输入后自动写入系统钥匙串服务 `local.voiceinput.api`，账号为 `asr-mimo` 和 `asr-qwen`。清空输入框不会删除已有密钥。旧 `polish-key` 不再读取。

“保存设置”仅在配置修改时可用，成功后恢复不可用，下次录音生效。ASR API 可使用固定音频测试，测试会产生服务商费用。

## 在线识别

停止录音后先运行无模型的音频能量判定。静音和明显噪音不会上传，也不会产生 ASR 费用。检测到可能的人声后，私有临时 WAV 会上传至配置的 ASR 服务。ASR 返回文字后只执行中文数字规则转换，然后直接输入；不再发送第二段 LLM 请求，也不进行 AI 改写。没有历史记录、遥测或模型下载。

ASR 后会在本机用内置 WeTextProcessing C++ 规则转换明确的中文数字，例如 `八 → 8`、`零点五 → 0.5`、`零点三点八 → 0.3.8`、`百分之三十 → 30%`。`一起`、`一点意见`、`三心二意`、网址和反引号代码片段受到保护；模糊范围保留中文。该组件是规则解析器，不是生成式模型。来源见 [WETEXT-NOTICE.md](WETEXT-NOTICE.md)。

## 录音和输入

使用 macOS 自带的 `dt-begin.caf` / `dt-confirm.caf` 原始听写提示音；旧系统资源缺失时才使用附带的 CC0 音效。提示音进入录音前会等待开始音结束，停止收音后才播放结束音。

应用启动阶段只注册菜单栏、快捷键和状态观察。麦克风与数字规则均延迟到第一次实际需要时创建；首次启动不再加载 CoreML、本地 ASR 权重或执行模型下载。这消除了旧版最重的启动路径。

系统休眠前会取消并清理进行中的录音、网络任务和辅助功能事件监听；唤醒后会重置 F13 按键状态和提示音播放器，避免休眠期间丢失松开事件导致后续按键失效。录音时切换麦克风或音频设备也会安全停止并提示重新开始。单次录音上限为 3 分钟，达到上限时立即停止增长，避免长时间未停止造成内存或上传体积失控。

输入位置在停止时捕获；处理中移动光标、编辑文本或切换应用会取消自动粘贴，保留已识别文字至剪贴板。原剪贴板在粘贴后恢复。首次使用需要麦克风和辅助功能权限；临时签名更新后可能需要重新授权。

## 构建与检查

需要 Apple Silicon、macOS 15+、Xcode 工具链、CMake 3.20+ 和 Git。应用运行不需要 Python。

```sh
git clone https://github.com/GundamDr1ver/last-whisper.git
cd last-whisper
./Scripts/build-text-normalizer.sh
./Scripts/build-app.sh
swift test
open 'build/speakeasy.app'
```

`build-text-normalizer.sh` 固定 WeTextProcessing 修订版本并构建小型 C++ 规则运行时；它不是本地 ASR，也不用于生成式推理。
