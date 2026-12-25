import Foundation

enum ModelKind: String, Codable, Sendable {
    case asr
    case polish
}

enum ModelEngine: String, Codable, Sendable {
    case sherpaOnnxOffline = "sherpa-onnx-offline"
    case sherpaOnnxOnline = "sherpa-onnx-online"
    case transcribeCpp = "transcribe-cpp"
    case llamaCpp = "llama-cpp"

    var label: String {
        switch self {
        case .sherpaOnnxOffline, .sherpaOnnxOnline: return "sherpa-onnx"
        case .transcribeCpp: return "transcribe.cpp"
        case .llamaCpp: return "llama.cpp"
        }
    }
}

struct ModelPackFile: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let sha256: String
    let sizeBytes: Int64
    let url: String
}

struct ModelPackSpec: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let kind: ModelKind
    let engine: ModelEngine
    let version: String
    let quantization: String
    let primaryModelFile: String
    let files: [ModelPackFile]

    var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.sizeBytes }
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

/// Exact official local model catalog ported from henjicc/say-it model-packs/*.json.
enum ModelCatalog {
    static let asrModels: [ModelPackSpec] = [
        ModelPackSpec(
            id: "official.sherpa-sensevoice-small",
            name: "SenseVoice Small 多语种 INT8",
            kind: .asr,
            engine: .sherpaOnnxOffline,
            version: "1.0.2",
            quantization: "INT8",
            primaryModelFile: "model.int8.onnx",
            files: [
                ModelPackFile(
                    path: "model.int8.onnx",
                    sha256: "12ca1a2ae7ecf3e0019ef2822307ee0b5cadc9196569e379b4c4026f8205276d",
                    sizeBytes: 237_115_547,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-sensevoice-small/model.int8.onnx"
                ),
                ModelPackFile(
                    path: "tokens.txt",
                    sha256: "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc",
                    sizeBytes: 315_894,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-sensevoice-small/tokens.txt"
                ),
                ModelPackFile(
                    path: "silero_vad.onnx",
                    sha256: "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6",
                    sizeBytes: 643_854,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-sensevoice-small/silero_vad.onnx"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.sherpa-paraformer-online",
            name: "Paraformer Online 中英双语 INT8",
            kind: .asr,
            engine: .sherpaOnnxOnline,
            version: "1.0.1",
            quantization: "INT8",
            primaryModelFile: "encoder.int8.onnx",
            files: [
                ModelPackFile(
                    path: "encoder.int8.onnx",
                    sha256: "81a70226a8934e6ed92aa1d4fc486b428b5398e2f2619ed4897b7294cab90e9a",
                    sizeBytes: 165_462_184,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-paraformer-online/encoder.int8.onnx"
                ),
                ModelPackFile(
                    path: "decoder.int8.onnx",
                    sha256: "f3cca9f77bb9d93c8fcbfb63ae617b6b1ee96818df3aa3b151c40658fe38594f",
                    sizeBytes: 71_664_561,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-paraformer-online/decoder.int8.onnx"
                ),
                ModelPackFile(
                    path: "tokens.txt",
                    sha256: "59aba8873a2ed1e122c25fee421e25f283b63290efbde85c1f01a853d83cb6e6",
                    sizeBytes: 75_756,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-paraformer-online/tokens.txt"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.sherpa-funasr-nano-ctc",
            name: "Fun-ASR-Nano CTC INT8（无标点）",
            kind: .asr,
            engine: .sherpaOnnxOffline,
            version: "1.0.2",
            quantization: "INT8",
            primaryModelFile: "model.int8.onnx",
            files: [
                ModelPackFile(
                    path: "model.int8.onnx",
                    sha256: "9dc6e72aa8bc6f5966cf2857a0ce3a425b1d72e91500e147d66329f407c017a1",
                    sizeBytes: 263_531_902,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-funasr-nano-ctc/model.int8.onnx"
                ),
                ModelPackFile(
                    path: "tokens.txt",
                    sha256: "2db4bb25d046e8849e336c9465e248e1694914d996c58c71bdeca18cfb722992",
                    sizeBytes: 939_815,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-funasr-nano-ctc/tokens.txt"
                ),
                ModelPackFile(
                    path: "silero_vad.onnx",
                    sha256: "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6",
                    sizeBytes: 643_854,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.sherpa-funasr-nano-ctc/silero_vad.onnx"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.transcribe-qwen3-asr-0.6b",
            name: "Qwen3-ASR-0.6B",
            kind: .asr,
            engine: .transcribeCpp,
            version: "1.0.0",
            quantization: "Q5_K_M",
            primaryModelFile: "Qwen3-ASR-0.6B-Q5_K_M.gguf",
            files: [
                ModelPackFile(
                    path: "Qwen3-ASR-0.6B-Q5_K_M.gguf",
                    sha256: "062a7bcb18675c2fe5ffd0e8b354eac6a1ceada9b2af9ef7168746ae16b54358",
                    sizeBytes: 645_356_192,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-qwen3-asr-0.6b/Qwen3-ASR-0.6B-Q5_K_M.gguf"
                ),
                ModelPackFile(
                    path: "silero_vad.onnx",
                    sha256: "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6",
                    sizeBytes: 643_854,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-qwen3-asr-0.6b/silero_vad.onnx"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.transcribe-qwen3-asr-1.7b",
            name: "Qwen3-ASR-1.7B",
            kind: .asr,
            engine: .transcribeCpp,
            version: "1.0.0",
            quantization: "Q5_K_M",
            primaryModelFile: "Qwen3-ASR-1.7B-Q5_K_M.gguf",
            files: [
                ModelPackFile(
                    path: "Qwen3-ASR-1.7B-Q5_K_M.gguf",
                    sha256: "034c557fe92ff8fcd9a9c041cbdaad347be0a86a58d3a348f63cf3f0180879d0",
                    sizeBytes: 1_517_290_464,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-qwen3-asr-1.7b/Qwen3-ASR-1.7B-Q5_K_M.gguf"
                ),
                ModelPackFile(
                    path: "silero_vad.onnx",
                    sha256: "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6",
                    sizeBytes: 643_854,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-qwen3-asr-1.7b/silero_vad.onnx"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.transcribe-cohere-2.0-nano",
            name: "Cohere Transcribe 2 Nano",
            kind: .asr,
            engine: .transcribeCpp,
            version: "1.0.0",
            quantization: "Q8_0",
            primaryModelFile: "cohere-transcribe-2.0-nano-Q8_0.gguf",
            files: [
                ModelPackFile(
                    path: "cohere-transcribe-2.0-nano-Q8_0.gguf",
                    sha256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89",
                    sizeBytes: 527_797_280,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-cohere-2.0-nano/cohere-transcribe-2.0-nano-Q8_0.gguf"
                ),
                ModelPackFile(
                    path: "silero_vad.onnx",
                    sha256: "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6",
                    sizeBytes: 643_854,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-cohere-2.0-nano/silero_vad.onnx"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.transcribe-cohere-2.0",
            name: "Cohere Transcribe 2",
            kind: .asr,
            engine: .transcribeCpp,
            version: "1.0.0",
            quantization: "Q5_K_M",
            primaryModelFile: "cohere-transcribe-2.0-Q5_K_M.gguf",
            files: [
                ModelPackFile(
                    path: "cohere-transcribe-2.0-Q5_K_M.gguf",
                    sha256: "dc4636fdfaee6f073eedc9f596277571b0d8ae978d5cb350aea1b68f9b1d6c72",
                    sizeBytes: 1_660_023_168,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-cohere-2.0/cohere-transcribe-2.0-Q5_K_M.gguf"
                ),
                ModelPackFile(
                    path: "silero_vad.onnx",
                    sha256: "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6",
                    sizeBytes: 643_854,
                    url: "https://modelscope.cn/models/henjicc/sayit-models/resolve/master/official.transcribe-cohere-2.0/silero_vad.onnx"
                )
            ]
        )
    ]

    static let polishModels: [ModelPackSpec] = [
        ModelPackSpec(
            id: "official.llama-polish-1.7b",
            name: "SayIt-Polish 1.7B（轻量）",
            kind: .polish,
            engine: .llamaCpp,
            version: "2.2.0",
            quantization: "Q5_K_M",
            primaryModelFile: "SayIt-Polish-v2.2-1.7B-Q5_K_M.gguf",
            files: [
                ModelPackFile(
                    path: "SayIt-Polish-v2.2-1.7B-Q5_K_M.gguf",
                    sha256: "ecca85ae428abf7f386ecfbcb949b2991214b425e087822407a8f35e870c86bf",
                    sizeBytes: 1_257_880_064,
                    url: "https://modelscope.cn/models/henjicc/SayIt-Polish-v2.2/resolve/master/SayIt-Polish-v2.2-1.7B-Q5_K_M.gguf"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.llama-polish-4b",
            name: "SayIt-Polish 4B（均衡）",
            kind: .polish,
            engine: .llamaCpp,
            version: "2.2.0",
            quantization: "Q4_K_M",
            primaryModelFile: "SayIt-Polish-v2.2-4B-Q4_K_M.gguf",
            files: [
                ModelPackFile(
                    path: "SayIt-Polish-v2.2-4B-Q4_K_M.gguf",
                    sha256: "7aff8fb0e89ffd8bfa3797d868bc2cda3e840f839e298cfadb98ed8d1a47292b",
                    sizeBytes: 2_708_804_096,
                    url: "https://modelscope.cn/models/henjicc/SayIt-Polish-v2.2/resolve/master/SayIt-Polish-v2.2-4B-Q4_K_M.gguf"
                )
            ]
        ),
        ModelPackSpec(
            id: "official.llama-polish-9b",
            name: "SayIt-Polish 9B（旗舰）",
            kind: .polish,
            engine: .llamaCpp,
            version: "2.2.0",
            quantization: "Q4_K_M",
            primaryModelFile: "SayIt-Polish-v2.2-9B-Q4_K_M.gguf",
            files: [
                ModelPackFile(
                    path: "SayIt-Polish-v2.2-9B-Q4_K_M.gguf",
                    sha256: "64b6c7372da687c4b7a465e95dcb11c4027ea774efd1a100daedbf80fc158346",
                    sizeBytes: 5_681_010_688,
                    url: "https://modelscope.cn/models/henjicc/SayIt-Polish-v2.2/resolve/master/SayIt-Polish-v2.2-9B-Q4_K_M.gguf"
                )
            ]
        )
    ]

    static let all: [ModelPackSpec] = asrModels + polishModels

    static func pack(id: String) -> ModelPackSpec? {
        all.first(where: { $0.id == id })
    }
}
