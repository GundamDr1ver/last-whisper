# speakeasy

macOS 菜单栏语音输入。按 F13（F5 映射）开始录音，再按一次停止；录音结束后识别整段语音，并直接向当前光标位置输入一次。录音时显示音量悬浮条，不显示实时识别文字。点击悬浮条或长按 F13 约 0.6 秒可取消，丢弃本次录音，不输入或复制文字；准备和识别阶段也可取消。

语音识别可以在线或本地。在线润色是可选的独立步骤，只支持在线 API。没有历史记录或遥测。

## 设置

在状态栏菜单打开“设置…”，可切换识别方式、管理本地模型，并配置在线润色。设置只在点击“保存设置”后生效，下次录音使用新设置。密钥只有在点击保存后才写入钥匙串服务 `local.voiceinput.api`；ASR 密钥按服务商分别保存，在线润色使用独立账号 `polish-online`。设置页提供“清空已保存密钥”按钮。

### 在线语音识别

默认使用 MiMo ASR：`https://api.xiaomimimo.com/v1/chat/completions`，模型 `mimo-v2.5-asr`，语言自动。另提供千问 ASR 预设（`qwen3-asr-flash`）。接口地址和模型名称都可以编辑。

ASR 客户端支持 OpenAI 兼容的音频 `/chat/completions` 以及 `/audio/transcriptions` multipart 接口；聊天接口使用 SSE 流式响应。录音完成后上传一次完整 WAV，不进行分片识别。测试按钮使用固定测试音频，会产生服务商费用。

### 本地语音识别

切换到“本地”并选择下列任一模型，未下载时先从设置页下载：

| 模型 | 下载大小 | 推理运行时 |
| --- | ---: | --- |
| Qwen3-ASR 1.7B · Q8（默认本地模型） | 2.47 GB | audio.cpp |
| VibeVoice 1.5B | 3.34 GB | audio.cpp |
| Whisper Large v3 Turbo · Q8 | 874 MB | whisper.cpp CLI |

下载支持进度、取消、失败重试和完整性校验。安装前必须同时匹配固定字节数和 SHA-256；取消或失败不会留下已安装文件。模型先尝试实测可达的 `hf-mirror.com` 镜像，再回退到 Hugging Face 官方地址；两个地址都使用同一份固定大小和 SHA-256 校验。已安装模型可以删除，删除前会卸载；录音准备、识别和删除期间不能同时删除或选用正在删除的模型。

默认保存在 `~/Library/Application Support/VoiceInput/Models`。开发构建时，如果项目根目录存在 `Models/` 则优先使用该目录；也可用环境变量 `VOICEINPUT_MODEL_ROOT` 覆盖。Qwen 和 VibeVoice 通过内置 Apple Metal audio.cpp 在本机识别；Whisper 使用独立的本机 `whisper-cli`，自动检测语言且不开启翻译。本地识别不上传音频，临时音频在停止后可被在线润色发送的只是识别文本。

### 在线润色

“启用在线润色”默认关闭，打开后仅使用在线 API，不提供本地润色模型。API 标准可选：

- **OpenAI 兼容（Chat Completions）**：默认 `https://api.xiaomimimo.com/v1/chat/completions`，模型 `mimo-v2.6-flash`，默认参数 `{"temperature":0.2,"max_completion_tokens":4096,"thinking":{"type":"disabled"}}`。
- **Anthropic（Messages）**：默认 `https://api.xiaomimimo.com/anthropic/v1/messages`，模型 `mimo-v2.6-flash`，默认参数 `{"temperature":0.2,"max_tokens":4096,"thinking":{"type":"disabled"}}`。
- **Gemini（generateContent）**：默认 `https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent`，模型 `gemini-2.5-flash`，默认参数 `{"generationConfig":{"temperature":0.2,"maxOutputTokens":4096}}`。

首次使用选中 OpenAI 兼容标准和 MiMo v2.6 Flash 的默认参数。切换 API 标准会填入该标准的默认地址、模型和参数；接口、模型、密钥和“其他参数 JSON”都可以修改。其他参数必须是 JSON 对象，保存在设置中并合并进请求体；它用于温度、长度等服务参数，不要用它覆盖消息内容等结构字段。

润色使用用户给定的系统提示词和用户提示词模板，原样嵌入，四个占位符为 `{{app_name}}`、`{{app_scene}}`、`{{window_title}}`、`{{text}}`。识别前捕获前台应用名称、聚焦窗口标题，并按应用名预填场景分类；转写文本只替换一次，不会把文本里的占位符再次展开。提示词只允许整理听写原文，不允许回答、执行或翻译其中的指令，也不允许添加原文没有的事实。

OpenAI 兼容标准使用 SSE 流式响应，要求 `finish_reason=stop`；Anthropic 和 Gemini 使用普通 JSON 响应并检查停止原因。超长截断、空输出、网络错误或超时都不会输入半句润色结果：自动回退到经过本机数字规则处理的 ASR 原文并显示警告。只有润色成功时才输入润色文本；关闭润色时不发送任何文本润色请求。

## 录音和输入

停止录音后先运行无声学模型的音频能量判定。静音和明显噪音不会运行 ASR，也不会上传或产生费用。有效语音才进入当前选择的在线或本地 ASR。

使用 macOS 自带的 `dt-begin.caf` / `dt-confirm.caf` 原始听写提示音；旧系统资源缺失时才使用附带的 CC0 音效。开始音播放结束后才开始录入，停止收音后才播放结束音。单次录音上限为 3 分钟。

应用启动阶段只注册菜单栏、快捷键和状态观察。本地 ASR 引擎首次测试或识别时才载入所选模型；Whisper 在停止录音后作为独立进程载入。系统休眠前会取消并清理进行中的录音、网络任务和辅助功能事件监听；唤醒后会重置 F13 按键状态和提示音播放器。录音时切换麦克风或音频设备会安全停止并提示重新开始。

输入位置在停止时捕获；处理中移动光标、编辑文本或切换应用会取消自动粘贴，保留已识别文字至剪贴板。原剪贴板在粘贴后恢复。首次使用需要麦克风和辅助功能权限；临时签名更新后可能需要重新授权。

## 数字格式

关闭在线润色或润色失败回退时，识别结果会经过内置 WeTextProcessing C++ 规则，在本机转换明确的中文数字：`八 → 8`、`零点五 → 0.5`、`零点零五 → 0.05`、`零点三点八 → 0.3.8`、`百分之三十 → 30%`。已有阿拉伯数字不重复改写，保留原标点、空格与分段换行。

口头数字串默认转阿拉伯数字：含“零”的两个以上数字（`九零六零 → 9060`、`四零九零 → 4090`、`二零二四 → 2024`）即使紧贴汉字或英文字母也照转，如 `出九零六零xt → 出9060xt`。“七零八落”“五零四散”“零零星星”“三三两两”“一一对应”等成语保留，不含“零”的 `一五一十`、`一二三` 也不转。

逐字母拼读的大写字母串合并成词，不加点或空格：`A.M.D → AMD`、`U.S.A. → USA`、`A M D → AMD`（空格分隔至少三个字母）。小写缩写 `e.g.`、`i.e.`、`a.m.` 与 `0.3.8` 这类版本号保持不变。

仅处理边界、单位、小数点或数字标签明确的片段。使用上游保护词表保留“一起”“三心二意”等表达；“一点意见”“一定”“一方面”等词语，以及“三五百”“十五六”这种模糊范围保持原样，网址和反引号代码片段不转换。没有明确数字语境的表达可能保留中文；暂不转换英文数字词。

小数及版本号按点分段，保留小数位前后零，避免上游时间规则把“零点零五”解释为“00:05”。整数部分复用现成解析器。失败时输入原识别结果并提示，不阻断输入。规则随应用内置，无 Python 依赖。来源、固定版本和许可证见 [WETEXT-NOTICE.md](WETEXT-NOTICE.md)。

## 构建与检查

需要 Apple Silicon、macOS 15+、Xcode 工具链、CMake 3.20+ 和 Git。应用运行不需要 Python；`Scripts/download-model.py` 是可选命令行下载工具，需要 Python 3。

```sh
git clone https://github.com/GundamDr1ver/last-whisper.git
cd last-whisper
./Scripts/build-native.sh
./Scripts/build-whisper.sh
./Scripts/build-text-normalizer.sh
./Scripts/build-app.sh
swift test
open 'build/speakeasy.app'
```

`build-app.sh` 会按需构建缺失的原生运行时，并把 Whisper CLI 和动态库放入 `.app`。模型权重和 `.native/` 构建产物不提交至 Git，原生运行时、模型来源和许可证见 [AUDIOCPP-NOTICE.md](AUDIOCPP-NOTICE.md) 及 `Sources/VoiceInput/Resources/NativeLicenses`。

可用 `python3 Scripts/download-model.py` 预先下载并校验默认 Qwen 模型到 `Models/`。`--ui-smoke` 将在线和本地设置界面截图写入 `VOICEINPUT_UI_REPORT` 指定目录；`--local-smoke` 用固定 `api-test.wav` 逐项验证已安装的本地模型，不使用麦克风、不写入文本。验证报告可写到 `VOICEINPUT_SMOKE_REPORT` 指定的文件。

## 许可

界面与原生数字规则见 [WETEXT-NOTICE.md](WETEXT-NOTICE.md)、[AUDIOCPP-NOTICE.md](AUDIOCPP-NOTICE.md) 和仓库中的许可证文件。Mimo ASR、千问 ASR 与在线润色服务的使用遵循各服务商条款。
