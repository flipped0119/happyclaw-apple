import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if os(iOS)
import VisionKit
import UIKit
#endif

/// Persona-modeled confirmation model shown BEFORE any scanned QR code or external
/// `happyclaw://pair` deep link connects to a server.
public struct HCPairConfirmation: Identifiable, Equatable, Sendable {
    public let link: HCPairingLink
    public let alreadyPaired: Bool

    public var id: String { link.id }
    public var hostDisplay: String { link.hostDisplay }

    public var title: String { "连接到 \(hostDisplay)？" }

    public var message: String {
        alreadyPaired
            ? "该 HappyClaw 服务器已配对过。点击连接将刷新当前设备的登录会话。"
            : "请确认这是你本人部署或信任的 HappyClaw 服务器。连接后即可直接访问你的工作区与通知。"
    }

    public init(link: HCPairingLink, existingServerURLs: [String]) {
        self.link = link
        let normalizedTarget = link.serverURL.absoluteString.lowercased()
        self.alreadyPaired = existingServerURLs.contains { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) == normalizedTarget }
    }
}

/// Native QR scanner & pairing-link entry sheet using iOS VisionKit `DataScannerViewController`
/// (zero third-party dependencies) with clipboard/manual link fallback for simulators and macOS.
struct QRPairingScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hcPalette) private var palette

    let onDetectedLink: (HCPairingLink) -> Void

    @State private var manualLinkText = ""
    @State private var parseError: String?

    private var canUseLiveCameraScanner: Bool {
        #if os(iOS)
        return DataScannerViewController.isSupported && DataScannerViewController.isAvailable
        #else
        return false
        #endif
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                #if os(iOS)
                if canUseLiveCameraScanner {
                    ZStack(alignment: .bottom) {
                        VisionQRScannerRepresentable { rawPayload in
                            handleScannedString(rawPayload)
                        }
                        .ignoresSafeArea(edges: .horizontal)

                        VStack(spacing: 8) {
                            Text("对准 HappyClaw 网页端「设置 → 安全」中的配对二维码")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.black.opacity(0.62)))
                        }
                        .padding(.bottom, 20)
                    }
                    .frame(maxHeight: 340)
                }
                #endif

                Form {
                    Section {
                        TextField("粘贴 happyclaw://pair?... 配对链接", text: $manualLinkText)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .autocorrectionDisabled()

                        if let parseError {
                            Label(parseError, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(palette.danger)
                        }

                        HStack(spacing: 10) {
                            Button {
                                if let pasted = HCClipboard.text {
                                    manualLinkText = pasted
                                    handleScannedString(pasted)
                                }
                            } label: {
                                Label("粘贴剪贴板链接", systemImage: "doc.on.clipboard")
                            }
                            .buttonStyle(.bordered)

                            Button {
                                handleScannedString(manualLinkText)
                            } label: {
                                Text("解析并配对")
                                    .fontWeight(.semibold)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(manualLinkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    } header: {
                        Text(canUseLiveCameraScanner ? "或手动粘贴配对链接" : "粘贴配对链接")
                    } footer: {
                        Text("在 HappyClaw 网页端「设置 → 安全 → Apple 客户端扫码配对」生成 120 秒一次性二维码或配对链接。")
                    }
                }
            }
            .navigationTitle("扫码配对")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
            }
        }
    }

    private func handleScannedString(_ raw: String) {
        if let link = HCPairingLink.parse(raw) {
            parseError = nil
            HCHaptics.success()
            dismiss()
            onDetectedLink(link)
        } else {
            HCHaptics.error()
            parseError = "未识别到有效的 HappyClaw 配对链接（需包含 happyclaw://pair?...）"
        }
    }
}

#if os(iOS)
private struct VisionQRScannerRepresentable: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        try? controller.startScanning()
        return controller
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        private var didEmit = false

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !didEmit else { return }
            for item in addedItems {
                if case let .barcode(barcode) = item,
                   let payload = barcode.payloadStringValue,
                   !payload.isEmpty {
                    if HCPairingLink.parse(payload) != nil {
                        didEmit = true
                        dataScanner.stopScanning()
                    }
                    onCode(payload)
                    return
                }
            }
        }
    }
}
#endif
