import Testing
@testable import HappyClawKit

@Suite("OnDeviceASRRecognizer configuration")
struct OnDeviceASRConfigTests {
    @Test("SenseVoice language hint passes supported languages through and falls back to automatic")
    func senseVoiceLanguageMapping() {
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "zh") == "zh")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "en") == "en")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "ja") == "ja")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "ko") == "ko")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "yue") == "yue")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "auto") == "auto")
        // Locale-style identifiers keep their primary language.
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "zh-CN") == "zh")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "en_US") == "en")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: " EN ") == "en")
        // Languages SenseVoice cannot hint fall back to automatic detection.
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "fr") == "")
        #expect(OnDeviceASRRecognizer.senseVoiceLanguage(for: "") == "")
    }

    @Test("Changing the language rebuilds a SenseVoice recognizer but not a Paraformer one")
    func recognizerCacheKeyIncludesLanguage() {
        typealias Key = OnDeviceASRRecognizer.RecognizerConfigKey
        let zh = Key(modelId: "sensevoice", architecture: .senseVoice, language: "zh")
        let en = Key(modelId: "sensevoice", architecture: .senseVoice, language: "en")
        let zhCN = Key(modelId: "sensevoice", architecture: .senseVoice, language: "zh-CN")
        #expect(zh != en)
        #expect(zh == zhCN)
        #expect(en.senseVoiceLanguage == "en")

        let paraformerZh = Key(modelId: "paraformer", architecture: .paraformer, language: "zh")
        let paraformerEn = Key(modelId: "paraformer", architecture: .paraformer, language: "en")
        #expect(paraformerZh == paraformerEn)
        #expect(paraformerZh.senseVoiceLanguage == nil)

        // Same model id with a different architecture never reuses the cached recognizer.
        #expect(Key(modelId: "m", architecture: .senseVoice, language: "zh")
            != Key(modelId: "m", architecture: .paraformer, language: "zh"))
    }
}
