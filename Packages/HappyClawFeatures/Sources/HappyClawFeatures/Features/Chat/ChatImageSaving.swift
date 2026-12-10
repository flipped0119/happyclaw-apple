import Foundation
import HappyClawDesignSystem
#if os(iOS) && canImport(Photos)
import Photos

private enum PhotoLibraryBackend {
    static let isSupported = true

    static func save(_ data: Data) async -> HCPhotoLibrarySaver.Outcome {
        guard !data.isEmpty else { return .failed }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return .denied }
        do {
            try await PHPhotoLibrary.shared().performChanges {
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
    static func save(_ data: Data) async -> HCPhotoLibrarySaver.Outcome { .unsupported }
}
#endif

/// Writes image bytes into the user's photo library (add-only access).
enum HCPhotoLibrarySaver {
    enum Outcome: Equatable, Sendable {
        case saved
        case denied
        case failed
        case unsupported
    }

    /// Whether this platform offers "save to Photos" at all.
    static var isSupported: Bool { PhotoLibraryBackend.isSupported }

    static func save(_ data: Data) async -> Outcome { await PhotoLibraryBackend.save(data) }

    /// Toast copy for each outcome.
    static func message(for outcome: Outcome) -> String {
        switch outcome {
        case .saved: "已保存到相册"
        case .denied: "没有相册写入权限，请在「设置 › HappyClaw › 照片」中允许添加照片"
        case .failed: "保存到相册失败"
        case .unsupported: "当前设备不支持保存到相册"
        }
    }

    /// Saves image bytes to Photos and reports the result with a toast and haptic.
    @MainActor
    /// `previewOnly` marks a fallback to the low-resolution thumbnail so the user knows.
    static func saveAndReport(_ data: Data?, previewOnly: Bool = false, toast: (String) -> Void) async {
        guard let data else {
            HCHaptics.error()
            toast(message(for: .failed))
            return
        }
        let outcome = await save(data)
        if outcome == .saved { HCHaptics.success() } else { HCHaptics.warning() }
        toast(outcome == .saved && previewOnly ? "原图不可用，已保存预览图到相册" : message(for: outcome))
    }
}
