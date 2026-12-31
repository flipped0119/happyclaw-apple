import Foundation
import HappyClawDesignSystem
#if os(iOS) && canImport(Photos)
import Photos

private enum PhotoLibraryBackend {
    static let isSupported = true

    static func save(_ data: Data, isIdentityValid: (@MainActor @Sendable () -> Bool)? = nil) async -> HCPhotoLibrarySaver.Outcome {
        guard !data.isEmpty else { return .failed }
        if let isIdentityValid, await isIdentityValid() == false { return .failed }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        // Add-only access never reports `.limited`.
        guard status == .authorized else { return .denied }
        if let isIdentityValid, await isIdentityValid() == false { return .failed }
        do {
            try await PHPhotoLibrary.shared().performChanges { @Sendable in
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            return .saved
        } catch {
            return .failed
        }
    }
}
#else
private enum PhotoLibraryBackend {
    static let isSupported = false
    static func save(_ data: Data, isIdentityValid: (@MainActor @Sendable () -> Bool)? = nil) async -> HCPhotoLibrarySaver.Outcome { .unsupported }
}
#endif

/// Writes image bytes into the user's photo library (add-only access).
public enum HCPhotoLibrarySaver {
    public enum Outcome: Equatable, Sendable {
        case saved
        case denied
        case failed
        case unsupported
    }

    /// Whether this platform offers "save to Photos" at all.
    public static var isSupported: Bool { PhotoLibraryBackend.isSupported }

    public static func save(_ data: Data, isIdentityValid: (@MainActor @Sendable () -> Bool)? = nil) async -> Outcome {
        await PhotoLibraryBackend.save(data, isIdentityValid: isIdentityValid)
    }

    /// Toast copy for each outcome.
    public static func message(for outcome: Outcome) -> String {
        switch outcome {
        case .saved: "已保存到相册"
        case .denied: "没有相册写入权限，请在「设置 › HappyClaw › 照片」中允许添加照片"
        case .failed: "保存到相册失败"
        case .unsupported: "当前设备不支持保存到相册"
        }
    }

    @MainActor private static var inFlight: Set<String> = []

    /// Single-flight key for a message attachment, shared by the context menu and the viewer.
    public static func attachmentKey(_ messageId: String, _ index: Int) -> String { "\(messageId)#\(index)" }

    /// Single-flight entry for save buttons, per image `key`: repeated taps on the same image while
    /// its original is loading or the save is running are ignored (with a toast), so the library
    /// never gets duplicates; other images stay independent.
    @MainActor
    public static func saveOnce(key: String, toast: (String) -> Void,
                         isIdentityValid: (@MainActor @Sendable () -> Bool)? = nil,
                         _ produce: @MainActor () async -> (data: Data?, previewOnly: Bool)) async {
        await saveOnce(key: key, toast: toast, produce) { data, previewOnly, toast in
            await saveAndReport(data, previewOnly: previewOnly, isIdentityValid: isIdentityValid, toast: toast)
        }
    }

    /// `saveOnce` with the save step injected (tests pass a stub so no Photos request is made).
    @MainActor
    public static func saveOnce(key: String, toast: (String) -> Void,
                         _ produce: @MainActor () async -> (data: Data?, previewOnly: Bool),
                         save: @MainActor (Data?, Bool, (String) -> Void) async -> Void) async {
        guard inFlight.insert(key).inserted else { toast("正在保存…"); return }
        defer { inFlight.remove(key) }
        let result = await produce()
        await withoutActuallyEscaping(toast) { toast in await save(result.data, result.previewOnly, toast) }
    }

    /// Saves image bytes to Photos and reports the result with a toast and haptic.
    /// `previewOnly` marks a fallback to the low-resolution thumbnail so the user knows.
    @MainActor
    public static func saveAndReport(_ data: Data?, previewOnly: Bool = false,
                                     isIdentityValid: (@MainActor @Sendable () -> Bool)? = nil,
                                     toast: (String) -> Void) async {
        if let isIdentityValid, !isIdentityValid() { return }
        guard let data else {
            HCHaptics.error()
            toast(message(for: .failed))
            return
        }
        let outcome = await save(data, isIdentityValid: isIdentityValid)
        if let isIdentityValid, !isIdentityValid() { return }
        if outcome == .saved { HCHaptics.success() } else { HCHaptics.warning() }
        toast(outcome == .saved && previewOnly ? "原图不可用，已保存预览图到相册" : message(for: outcome))
    }
}
