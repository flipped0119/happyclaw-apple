import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawCore
import HappyClawFeatureSupport

#if os(iOS)
import VisionKit
import UIKit
#endif

/// Persona-modeled confirmation model shown BEFORE any scanned QR code or external
/// `happyclaw://pair` deep link connects to a server.
///
/// It carries the two facts the user must see before agreeing (RFC-0001 R0-5.5): whether the
/// target is plaintext HTTP to a public host — judged by the same `ServerURLPolicy.evaluate`
/// the login form uses — and whether connecting replaces the account that is signed in now.
public struct HCPairConfirmation: Identifiable, Equatable, Sendable {
    public let link: HCPairingLink
    public let alreadyPaired: Bool
    /// Plaintext `http://` to a public host; such a link cannot be redeemed.
    public let isPlaintextPublic: Bool
    /// The display of the account that is signed in now, when pairing would replace it.
    public let replacesAccount: String?

    public var id: String { link.id }
    public var hostDisplay: String { link.hostDisplay }

    public var title: String { "连接到 \(hostDisplay)？" }

    /// Connecting is refused outright for public plaintext targets.
    public var canConnect: Bool { !isPlaintextPublic }
    /// Pairing signs out the current account, so the confirm button is destructive.
    public var isDestructive: Bool { replacesAccount != nil }
    public var confirmTitle: String { replacesAccount != nil ? "退出并连接" : "连接" }

    public var message: String {
        if isPlaintextPublic {
            return ServerURLPolicy.publicPlaintextBlockedMessage
        }
        var text = alreadyPaired
            ? "该 HappyClaw 服务器已配对过。点击连接将刷新当前设备的登录会话。"
            : "请确认这是你本人部署或信任的 HappyClaw 服务器。连接后即可直接访问你的工作区与通知。"
        if let replacesAccount {
            text += "\n\n连接后将退出当前账号「\(replacesAccount)」，未发送的草稿和待发消息会被清除。"
        }
        return text
    }

    public init(link: HCPairingLink, existingServerURLs: [String], currentAccount: String? = nil) {
        self.link = link
        let normalizedTarget = link.serverURL.absoluteString.lowercased()
        self.alreadyPaired = existingServerURLs.contains { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) == normalizedTarget }
        self.isPlaintextPublic = ServerURLPolicy.evaluate(link.serverURL.absoluteString)?.isBlockedByATS ?? false
        self.replacesAccount = currentAccount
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
                        VisionQRScannerRepresentable(
                            onCode: { rawPayload in
                                handleScannedString(rawPayload)
                            },
                            onError: { message in
                                parseError = message
                            }
                        )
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
                        Text("在 HappyClaw 网页端「设置 → 安全 → Apple 客户端扫码配对」验证密码（开启 2FA 需验证码）后生成 120 秒一次性二维码或配对链接。")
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
            onDetectedLink(link)
            dismiss()
        } else {
            HCHaptics.error()
            parseError = "未识别到有效的 HappyClaw 配对链接（需包含 happyclaw://pair?...）"
        }
    }
}

#if os(iOS)
private struct VisionQRScannerRepresentable: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode)
    }

    func makeUIViewController(context: Context) -> VisionQRScannerContainerViewController {
        VisionQRScannerContainerViewController(
            delegate: context.coordinator,
            onError: onError
        )
    }

    func updateUIViewController(_ uiViewController: VisionQRScannerContainerViewController, context: Context) {
        context.coordinator.onCode = onCode
        uiViewController.onError = onError
    }

    static func dismantleUIViewController(_ uiViewController: VisionQRScannerContainerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    final class VisionQRScannerContainerViewController: UIViewController {
        private let scanner: DataScannerViewController
        var onError: (String) -> Void

        init(delegate: any DataScannerViewControllerDelegate, onError: @escaping (String) -> Void) {
            self.onError = onError
            self.scanner = DataScannerViewController(
                recognizedDataTypes: [.barcode(symbologies: [.qr])],
                qualityLevel: .balanced,
                recognizesMultipleItems: false,
                isHighFrameRateTrackingEnabled: false,
                isHighlightingEnabled: true
            )
            super.init(nibName: nil, bundle: nil)
            self.scanner.delegate = delegate
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            return nil
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(scanner)
            scanner.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(scanner.view)
            NSLayoutConstraint.activate([
                scanner.view.topAnchor.constraint(equalTo: view.topAnchor),
                scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
            scanner.didMove(toParent: self)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            startScanningIfNeeded()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            stopScanning()
        }

        func startScanningIfNeeded() {
            guard !scanner.isScanning else { return }
            do {
                try scanner.startScanning()
            } catch {
                onError("无法启动相机扫码：\(error.localizedDescription)")
            }
        }

        func stopScanning() {
            if scanner.isScanning {
                scanner.stopScanning()
            }
        }
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onCode: (String) -> Void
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
