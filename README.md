# speakeasy

极致精简的 macOS 菜单栏语音输入工具。按 F13（F5 映射）开始录音，再按一次停止；录音结束后执行语音识别与润色，并直接向当前光标位置输入一次。

内部文本清理规则、场景识别、整理程度、提示词模板及本地模型清单均移植自 [say-it](https://github.com/henjicc/say-it)，仅保留**语音识别（ASR）**和**润色（Polish）**核心功能。

## 主要功能

- **语音识别模型（独立切换本地 / 在线）**
  - **本地**：直接使用 `say-it` 官方模型清单，支持按需选择下载、断点续传、SHA256 校验与删除：
    - `SenseVoice Small 多语种 INT8`（sherpa-onnx）
    - `Paraformer Online 中英双语 INT8`（sherpa-onnx）
    - `Fun-ASR-Nano CTC INT8（无标点）`（sherpa-onnx）
    - `Qwen3-ASR-0.6B` / `Qwen3-ASR-1.7B`（Q5_K_M，transcribe.cpp）
    - `Cohere Transcribe 2 Nano`（Q8_0）/ `Cohere Transcribe 2`（Q5_K_M，transcribe.cpp）
  - **在线**：不预设厂商，手动填写接口地址、模型名称、API 密钥及可选 JSON 其他参数，按模型类型区分调用：
    - `OpenAI 兼容 (Chat Completions)`（`input_audio` + SSE 流式）
    - `OpenAI Audio (Transcriptions)`（`multipart/form-data`）
    - `Anthropic / A社 (Messages)`（`x-api-key` + `anthropic-version`）
    - `Gemini (generateContent)`（`x-goog-api-key` + `inlineData`）

- **润色模型（独立切换本地 / 在线，可开关）**
  - 支持 `say-it` 的**整理程度**（`轻` / `中` / `高`）、**场景感知**（`AI 对话` / `代码编辑器` / `终端` / `聊天` / `写作` / `浏览器` / `通用`）与 4 套内置模板（`场景感知润色` / `通用润色` / `精简表达` / `正式表达`）。
  - **本地**：直接使用 `say-it` 的 `SayIt-Polish v2.2` 模型清单，可按需选择下载：
    - `SayIt-Polish 1.7B（轻量）`（Q5_K_M）
    - `SayIt-Polish 4B（均衡）`（Q4_K_M）
    - `SayIt-Polish 9B（旗舰）`（Q4_K_M）
  - **在线**：不预设厂商，支持 `OpenAI 兼容`、`Anthropic / A社`、`Gemini` 三种请求格式及可选 JSON 其他参数。
  - 润色失败或超时时自动回退至清理后的 ASR 原文，避免丢失语音内容。

- **本地后处理规则**
  - 严格对齐 `say-it` `localRulesEngine.ts` 与 `shared/builtin-punctuation-rule.json`：去除中英文语气词、口吃重复、句首口头禅、多余空格与句首标点，合并连续标点，中英文之间自动加空格。
  - 不再依赖 WeTextProcessing / C++ / CMake。

- **录音、权限与交互**
  - 保留原有辅助功能与麦克风权限申请流程、F13 短按开始/停止、长按或点击悬浮条取消。
  - 停止后检测输入位置是否变化，变化时取消自动粘贴并保留文字到剪贴板；粘贴后自动恢复原剪贴板。
  - 所有 API 密钥均保存在系统钥匙串（服务名 `local.voiceinput.api`），诊断日志仅记录错误行：`~/.speakeasy/logs/speakeasy.log`。

## 本地推理引擎说明

本地模型下载目录为 `~/Library/Application Support/speakeasy/models/`。运行本地模型时，应用会在 `Contents/Helpers/` 或 `PATH`（`/opt/homebrew/bin`、`/usr/local/bin`、`/usr/bin`）中查找对应二进制：

- `sherpa-onnx-offline` / `sherpa-onnx`（ONNX 语音模型）
- `transcribe-cli` / `transcribe-cpp`（Qwen3-ASR / Cohere Transcribe 2）
- `llama-cli` / `sayit-llm`（SayIt-Polish GGUF）

未检测到对应本地引擎时，界面会提示具体缺失的程序，也可随时切换为在线模式。

## 构建与测试

需要 Apple Silicon、macOS 15+、Swift 6 / Xcode 工具链（不再需要 Python 或 CMake）。

```sh
git clone https://github.com/GundamDr1ver/last-whisper.git
cd last-whisper
swift test
./Scripts/build-app.sh
open 'build/speakeasy.app'
```
