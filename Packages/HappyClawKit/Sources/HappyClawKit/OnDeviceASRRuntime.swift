import Foundation
#if canImport(SherpaOnnx)
import SherpaOnnx
#endif

public enum OnDeviceASRError: LocalizedError, Sendable {
    case runtimeUnavailable
    case modelNotDownloaded(String)
    case downloadFailed(String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable:
            return "当前构建未包含 SherpaOnnx 离线推理框架。"
        case let .modelNotDownloaded(name):
            return "离线模型「\(name)」尚未下载，请先在「语音输入设置」中按需下载。"
        case let .downloadFailed(detail):
            return "离线模型下载失败：\(detail)"
        case let .decodeFailed(detail):
            return "离线语音识别失败：\(detail)"
        }
    }
}

/// Manages on-demand downloading, storage sizing, and deletion of open-source offline ASR models
/// (SenseVoice-Small int8 / Paraformer-ZH-Small int8) under `Application Support/HappyClawASRModels`.
/// Zero model weights are bundled in the initial IPA.
public actor OnDeviceASRModelStore {
    public static let shared = OnDeviceASRModelStore()

    private let baseDirectory: URL
    private let session: URLSession

    public init(baseDirectory: URL? = nil, session: URLSession = .shared) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.baseDirectory = appSupport.appendingPathComponent("HappyClawASRModels", isDirectory: true)
        }
        self.session = session
    }

    public func modelDirectory(for modelId: String) -> URL {
        baseDirectory.appendingPathComponent(modelId, isDirectory: true)
    }

    public func isInstalled(modelId: String, requiredFiles: [String] = ["model.int8.onnx", "tokens.txt"]) -> Bool {
        let dir = modelDirectory(for: modelId)
        let fm = FileManager.default
        return requiredFiles.allSatisfy { file in
            let path = dir.appendingPathComponent(file).path
            guard fm.fileExists(atPath: path),
                  let attrs = try? fm.attributesOfItem(atPath: path),
                  let size = attrs[.size] as? Int64 else {
                return false
            }
            return size > 0
        }
    }

    public func installedBytes(for modelId: String) -> Int64 {
        let dir = modelDirectory(for: modelId)
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    public func deleteModel(modelId: String) throws {
        let dir = modelDirectory(for: modelId)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    /// Downloads all required files for a model atomically with progress reporting (0.0...1.0).
    public func downloadModel(
        modelId: String,
        files: [(name: String, url: URL)],
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        let dir = modelDirectory(for: modelId)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let totalCount = Double(max(1, files.count))
        for (index, item) in files.enumerated() {
            let destination = dir.appendingPathComponent(item.name)
            let tempDest = dir.appendingPathComponent(".\(item.name).downloading")
            try? fm.removeItem(at: tempDest)

            let baseFraction = Double(index) / totalCount
            let fileWeight = 1.0 / totalCount

            let delegate = FileDownloadProgressDelegate { fileProgress in
                onProgress(min(0.99, baseFraction + fileProgress * fileWeight))
            }

            var req = URLRequest(url: item.url)
            req.timeoutInterval = 300
            let (downloadedTempURL, response) = try await session.download(for: req, delegate: delegate)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw OnDeviceASRError.downloadFailed("下载 \(item.name) 失败 (HTTP \(code))")
            }

            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: downloadedTempURL, to: destination)
        }
        onProgress(1.0)
    }
}

private final class FileDownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

/// On-device offline ASR inference engine powered by `k2-fsa/sherpa-onnx` v2.0.3.
/// Loads models lazily on demand from `OnDeviceASRModelStore` and caches the active recognizer.
public actor OnDeviceASRRecognizer {
    public enum Architecture: String, Sendable {
        case senseVoice
        case paraformer
    }

    public static let shared = OnDeviceASRRecognizer()

    public static var isRuntimeAvailable: Bool {
        #if canImport(SherpaOnnx)
        return true
        #else
        return false
        #endif
    }

    private var loadedModelId: String?
    #if canImport(SherpaOnnx)
    private var recognizer: SherpaOnnxOfflineRecognizer?
    #endif

    public func unload() {
        loadedModelId = nil
        #if canImport(SherpaOnnx)
        recognizer = nil
        #endif
    }

    public func transcribe(
        samples16k: [Float],
        modelId: String,
        architecture: Architecture,
        language: String = "auto",
        store: OnDeviceASRModelStore = .shared
    ) async throws -> String {
        guard !samples16k.isEmpty else { return "" }
        #if canImport(SherpaOnnx)
        guard await store.isInstalled(modelId: modelId) else {
            throw OnDeviceASRError.modelNotDownloaded(modelId)
        }
        let dir = await store.modelDirectory(for: modelId)
        let modelPath = dir.appendingPathComponent("model.int8.onnx").path
        let tokensPath = dir.appendingPathComponent("tokens.txt").path

        if loadedModelId != modelId || recognizer == nil {
            let featConfig = sherpaOnnxFeatureConfig(sampleRate: 16_000, featureDim: 80)
            switch architecture {
            case .senseVoice:
                let sv = sherpaOnnxOfflineSenseVoiceModelConfig(
                    model: modelPath,
                    language: language == "zh" ? "zh" : "",
                    useInverseTextNormalization: true
                )
                let modelConfig = sherpaOnnxOfflineModelConfig(
                    tokens: tokensPath,
                    numThreads: 2,
                    provider: "cpu",
                    senseVoice: sv
                )
                var recConfig = sherpaOnnxOfflineRecognizerConfig(
                    featConfig: featConfig,
                    modelConfig: modelConfig
                )
                recognizer = SherpaOnnxOfflineRecognizer(config: &recConfig)
            case .paraformer:
                let pf = sherpaOnnxOfflineParaformerModelConfig(model: modelPath)
                let modelConfig = sherpaOnnxOfflineModelConfig(
                    tokens: tokensPath,
                    paraformer: pf,
                    numThreads: 2,
                    provider: "cpu"
                )
                var recConfig = sherpaOnnxOfflineRecognizerConfig(
                    featConfig: featConfig,
                    modelConfig: modelConfig
                )
                recognizer = SherpaOnnxOfflineRecognizer(config: &recConfig)
            }
            loadedModelId = modelId
        }

        guard let recognizer else {
            throw OnDeviceASRError.decodeFailed("无法初始化离线识别器")
        }
        let result = recognizer.decode(samples: samples16k, sampleRate: 16_000)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        throw OnDeviceASRError.runtimeUnavailable
        #endif
    }
}
