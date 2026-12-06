import Foundation

public struct AudioTranscribeStatus: Decodable, Sendable, Equatable {
    public let configured: Bool
    public let model: String?

    public init(configured: Bool, model: String? = nil) {
        self.configured = configured
        self.model = model
    }
}

public struct AudioTranscribeResponse: Decodable, Sendable, Equatable {
    public let text: String
    public let model: String?
    public let durationMs: Int?

    enum CodingKeys: String, CodingKey {
        case text
        case model
        case durationMs = "duration_ms"
    }
}

/// Encodes normalized 16kHz mono Float32 samples into 16-bit signed PCM and standard RIFF WAV.
public enum PCM16WAVEncoder {
    public static func encodePCM16(samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    public static func encodeWAV(samples: [Float], sampleRate: Int = 16_000, channels: UInt16 = 1) -> Data {
        let pcm = encodePCM16(samples: samples)
        return wrapPCM16AsWAV(pcmData: pcm, sampleRate: UInt32(sampleRate), channels: channels)
    }

    public static func wrapPCM16AsWAV(pcmData: Data, sampleRate: UInt32 = 16_000, channels: UInt16 = 1) -> Data {
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let riffSize = UInt32(36) + dataSize

        var wav = Data(capacity: 44 + pcmData.count)
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(&wav, riffSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(&wav, UInt32(16)) // PCM fmt chunk size
        appendLE(&wav, UInt16(1))  // PCM format
        appendLE(&wav, channels)
        appendLE(&wav, sampleRate)
        appendLE(&wav, byteRate)
        appendLE(&wav, blockAlign)
        appendLE(&wav, bitsPerSample)
        wav.append(contentsOf: "data".utf8)
        appendLE(&wav, dataSize)
        wav.append(pcmData)
        return wav
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

public extension HappyClawAPIClient {
    /// Checks whether the connected HappyClaw backend has server-side ASR enabled (`HAPPYCLAW_ASR_URL`).
    /// Stock servers without `/api/audio/transcribe/status` cleanly resolve to `configured == false`.
    func fetchAudioTranscribeStatus() async -> AudioTranscribeStatus {
        do {
            return try await request("GET", path: "/api/audio/transcribe/status")
        } catch {
            HCDiagnosticsLog.shared.record(
                category: .http,
                level: .info,
                title: "GET /api/audio/transcribe/status",
                detail: "服务端语音转写状态未启用或查询失败：\(error.localizedDescription)"
            )
            return AudioTranscribeStatus(configured: false, model: nil)
        }
    }

    /// Uploads a 16kHz WAV dictation to HappyClaw's authenticated `POST /api/audio/transcribe` proxy.
    func transcribeAudioOnServer(
        wavData: Data,
        filename: String = "dictation.wav",
        language: String? = nil,
        prompt: String? = nil
    ) async throws -> AudioTranscribeResponse {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HappyClawAPIError.invalidBaseURL
        }
        let rawBasePath = components.percentEncodedPath
        let basePath = rawBasePath.hasSuffix("/") ? String(rawBasePath.dropLast()) : rawBasePath
        components.percentEncodedPath = basePath + "/api/audio/transcribe"
        guard let url = components.url else {
            throw HappyClawAPIError.invalidBaseURL
        }

        let token = currentSessionToken()
        return try await Self.executeMultipartTranscription(
            url: url,
            authApplier: { req in
                if let token {
                    Self.applyAuthHeader(token: token, to: &req)
                }
            },
            wavData: wavData,
            filename: filename,
            model: nil,
            language: language,
            prompt: prompt,
            session: HappyClawAPIClient.defaultSession
        )
    }

    /// Uploads a 16kHz WAV dictation directly to any OpenAI-compatible `/v1/audio/transcriptions` endpoint
    /// (SiliconFlow SenseVoiceSmall, Groq Whisper, OpenAI, or self-hosted Qwen3-ASR / FunASR).
    static func transcribeViaOpenAICompatible(
        endpointURL: URL,
        apiKey: String?,
        model: String,
        wavData: Data,
        filename: String = "dictation.wav",
        language: String? = nil,
        prompt: String? = nil,
        session: URLSession = HappyClawAPIClient.defaultSession
    ) async throws -> AudioTranscribeResponse {
        try await executeMultipartTranscription(
            url: endpointURL,
            authApplier: { req in
                if let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                }
            },
            wavData: wavData,
            filename: filename,
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            language: language,
            prompt: prompt,
            session: session
        )
    }

    private static func executeMultipartTranscription(
        url: URL,
        authApplier: (inout URLRequest) -> Void,
        wavData: Data,
        filename: String,
        model: String?,
        language: String?,
        prompt: String?,
        session: URLSession
    ) async throws -> AudioTranscribeResponse {
        let boundary = "HappyClawASR-\(UUID().uuidString)"
        var body = Data()

        func appendField(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\r\n".utf8)
            body.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8)
            body.append(contentsOf: "\(value)\r\n".utf8)
        }

        if let model, !model.isEmpty {
            appendField("model", model)
        }
        appendField("response_format", "json")
        if let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendField("language", language.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendField("prompt", prompt.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(wavData)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.httpShouldHandleCookies = false
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("HappyClaw-iOS/0.4", forHTTPHeaderField: "User-Agent")
        authApplier(&req)
        req.httpBody = body

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw HappyClawAPIError.serverError(status: -1, message: "语音转写返回无效响应", code: nil)
        }
        if http.statusCode == 401 {
            throw HappyClawAPIError.unauthorized
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw HappyClawAPIError.serverError(
                status: http.statusCode,
                message: text.isEmpty ? "语音转写失败 (\(http.statusCode))" : String(text.prefix(180)),
                code: nil
            )
        }

        if let decoded = try? JSONDecoder().decode(AudioTranscribeResponse.self, from: data) {
            return AudioTranscribeResponse(
                text: decoded.text.trimmingCharacters(in: .whitespacesAndNewlines),
                model: decoded.model,
                durationMs: decoded.durationMs
            )
        }
        let plain = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return AudioTranscribeResponse(text: plain, model: model, durationMs: nil)
    }
}
