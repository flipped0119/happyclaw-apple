import CryptoKit
import Foundation
#if canImport(SherpaOnnx)
import SherpaOnnx
#endif

public enum OnDeviceASRError: LocalizedError, Sendable {
    case runtimeUnavailable
    case modelNotDownloaded(String)
    case downloadFailed(String)
    case checksumMismatch(file: String, expected: String, actual: String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable:
            return "当前构建未包含 SherpaOnnx 离线推理框架。"
        case let .modelNotDownloaded(name):
            return "离线模型「\(name)」尚未下载，请先在「语音输入设置」中按需下载。"
        case let .downloadFailed(detail):
            return "离线模型下载失败：\(detail)"
        case let .checksumMismatch(file, expected, actual):
            return "模型文件 \(file) 完整性校验失败（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…），已自动丢弃以防损坏或篡改。"
        case let .decodeFailed(detail):
            return "离线语音识别失败：\(detail)"
        }
    }
}

public struct OnDeviceASRDownloadFile: Sendable, Equatable {
    public let name: String
    public let url: URL
    public let expectedBytes: Int64?
    public let expectedSHA256: String?

    public init(name: String, url: URL, expectedBytes: Int64? = nil, expectedSHA256: String? = nil) {
        self.name = name
        self.url = url
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256
    }
}

/// Manages on-demand downloading, SHA-256 supply-chain verification, atomic directory staging,
/// storage sizing, and deletion of open-source offline ASR models under
/// `Application Support/HappyClawASRModels`. Zero model weights are bundled in the initial IPA.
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

    /// Streams a file through CryptoKit SHA-256 in 1 MiB chunks so large ONNX weights never spike RAM.
    public static func sha256Hex(of fileURL: URL) throws -> (sha256: String, bytes: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 1_048_576)) ?? Data()
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            totalBytes += Int64(chunk.count)
            return true
        }) {}
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, totalBytes)
    }

    /// Downloads all files into an isolated staging directory, verifies exact byte length and SHA-256
    /// for every file, and atomically swaps the verified directory into place. Any failure cleans up
    /// the staging directory completely so partial/corrupted files can never be marked installed.
    public func downloadModel(
        modelId: String,
        files: [OnDeviceASRDownloadFile],
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)

        let stagingDir = baseDirectory.appendingPathComponent(".\(modelId).staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer {
            // Always clean up staging dir if an error occurs before atomic promotion.
            if fm.fileExists(atPath: stagingDir.path) {
                try? fm.removeItem(at: stagingDir)
            }
        }

        let totalCount = Double(max(1, files.count))
        for (index, item) in files.enumerated() {
            let stagedFile = stagingDir.appendingPathComponent(item.name)
            let baseFraction = Double(index) / totalCount
            let fileWeight = 1.0 / totalCount

            let delegate = FileDownloadProgressDelegate { fileProgress in
                onProgress(min(0.98, baseFraction + fileProgress * fileWeight))
            }

            var req = URLRequest(url: item.url)
            req.timeoutInterval = 300
            let (downloadedTempURL, response) = try await session.download(for: req, delegate: delegate)
            guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                try? fm.removeItem(at: downloadedTempURL)
                throw OnDeviceASRError.downloadFailed("下载 \(item.name) 失败 (HTTP \(code))")
            }

            if fm.fileExists(atPath: stagedFile.path) {
                try fm.removeItem(at: stagedFile)
            }
            try fm.moveItem(at: downloadedTempURL, to: stagedFile)

            let (actualSHA256, actualBytes) = try Self.sha256Hex(of: stagedFile)
            if let expectedBytes = item.expectedBytes, actualBytes != expectedBytes {
                throw OnDeviceASRError.downloadFailed(
                    "\(item.name) 文件大小不匹配（期望 \(expectedBytes) 字节，实际 \(actualBytes) 字节）"
                )
            }
            guard let expectedSHA = item.expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  expectedSHA.count == 64 else {
                throw OnDeviceASRError.downloadFailed("模型清单缺少有效的 SHA-256 校验值（\(item.name)），已拒绝加载未校验文件。")
            }
            if actualSHA256.lowercased() != expectedSHA {
                throw OnDeviceASRError.checksumMismatch(
                    file: item.name,
                    expected: expectedSHA,
                    actual: actualSHA256
                )
            }
        }

        let destinationDir = modelDirectory(for: modelId)
        if fm.fileExists(atPath: destinationDir.path) {
            _ = try fm.replaceItemAt(destinationDir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: destinationDir)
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
/// Loads verified models lazily on demand from `OnDeviceASRModelStore` and caches the active recognizer.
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

    /// Everything the cached recognizer was built from. Any difference rebuilds it, so a
    /// language change in Settings takes effect on the next dictation without an app restart.
    struct RecognizerConfigKey: Hashable, Sendable {
        let modelId: String
        let architecture: Architecture
        /// SenseVoice language hint (`""` = automatic); `nil` for models without one.
        let senseVoiceLanguage: String?

        init(modelId: String, architecture: Architecture, language: String) {
            self.modelId = modelId
            self.architecture = architecture
            switch architecture {
            case .senseVoice:
                senseVoiceLanguage = OnDeviceASRRecognizer.senseVoiceLanguage(for: language)
            case .paraformer:
                senseVoiceLanguage = nil
            }
        }
    }

    /// Languages SenseVoice-Small accepts as a hint (`auto` lets the model detect).
    static let senseVoiceLanguages: Set<String> = ["auto", "zh", "en", "ja", "ko", "yue"]

    /// Maps the dictation language preference to SenseVoice's `language` hint. Supported
    /// codes pass through (`zh-CN` → `zh`, `en-US` → `en`); anything else falls back to
    /// `""`, which SenseVoice treats as automatic detection.
    static func senseVoiceLanguage(for preference: String) -> String {
        let normalized = preference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if senseVoiceLanguages.contains(normalized) { return normalized }
        let primary = normalized.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return senseVoiceLanguages.contains(primary) ? primary : ""
    }

    private var loadedKey: RecognizerConfigKey?
    #if canImport(SherpaOnnx)
    private var recognizer: SherpaOnnxOfflineRecognizer?
    #endif

    public func unload() {
        loadedKey = nil
        #if canImport(SherpaOnnx)
        recognizer = nil
        #endif
    }

    public func transcribe(
        samples16k: [Float],
        modelId: String,
        requiredFiles: [String],
        architecture: Architecture,
        language: String = "auto",
        store: OnDeviceASRModelStore = .shared
    ) async throws -> String {
        guard !samples16k.isEmpty else { return "" }
        #if canImport(SherpaOnnx)
        guard await store.isInstalled(modelId: modelId, requiredFiles: requiredFiles) else {
            throw OnDeviceASRError.modelNotDownloaded(modelId)
        }
        let dir = await store.modelDirectory(for: modelId)
        let modelPath = dir.appendingPathComponent("model.int8.onnx").path
        let tokensPath = dir.appendingPathComponent("tokens.txt").path

        let key = RecognizerConfigKey(modelId: modelId, architecture: architecture, language: language)
        if loadedKey != key || recognizer == nil {
            let featConfig = sherpaOnnxFeatureConfig(sampleRate: 16_000, featureDim: 80)
            switch architecture {
            case .senseVoice:
                let sv = sherpaOnnxOfflineSenseVoiceModelConfig(
                    model: modelPath,
                    language: key.senseVoiceLanguage ?? "",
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
            loadedKey = key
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
