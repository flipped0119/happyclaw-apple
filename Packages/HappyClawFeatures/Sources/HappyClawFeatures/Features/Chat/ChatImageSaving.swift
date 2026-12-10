import Foundation
import HappyClawDesignSystem
#if os(iOS) && canImport(Photos)
import Photos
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
    static var isSupported: Bool {
        #if os(iOS) && canImport(Photos)
        return true
        #else
        return false
        #endif
    }

    static func save(_ data: Data) async -> Outcome {
        #if os(iOS) && canImport(Photos)
        guard !data.isEmpty else { return .failed }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return .denied }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
            }
            return .saved
        } catch {
            return .failed
        }
        #else
        return .unsupported
        #endif
    }

    /// Toast copy for each outcome; `nil` for success-free silent cases.
    static func message(for outcome: Outcome) -> String {
        switch outcome {
        case .saved: "已保存到相册"
        case .denied: "没有相册写入权限，请在「设置 › HappyClaw › 照片」中允许添加照片"
        case .failed: "保存到相册失败"
        case .unsupported: "当前设备不支持保存到相册"
        }
    }
}

extension AppStore {
    /// Saves image bytes to Photos and reports the result with a toast and haptic.
    func saveImageToPhotoLibrary(_ data: Data?) async {
        guard let data else {
            HCHaptics.error()
            showToast(HCPhotoLibrarySaver.message(for: .failed))
            return
        }
        let outcome = await HCPhotoLibrarySaver.save(data)
        if outcome == .saved { HCHaptics.success() } else { HCHaptics.warning() }
        showToast(HCPhotoLibrarySaver.message(for: outcome))
    }
}
