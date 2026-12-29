import HappyClawCore
import HappyClawDesignSystem
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

extension EnvironmentValues {
    /// Current workspace host root (`customCwd`), used by link long-press menus to recognize
    /// workspace file links as previewable rather than unsafe URLs.
    @Entry public var hcWorkspaceLinkRoot: String? = nil
}

// A long press on a web link in a reply lifts that link's own menu (after nwverse/persona,
// MIT; behaviour only, no code copied): its real address as the title, a caution line when
// the link's words name another site, then Open / Open in Safari / Copy Link / Share.
// Where the finger is comes from the Text's own layout (`Text.LayoutKey`). The recognizer
// fails at once anywhere but on a link, so the message's own long press is not delayed.

/// The links of one attributed block, as UTF-16 ranges of its characters.
public struct HCTextLinks: Equatable {
    public struct Link: Equatable { let range: NSRange; let url: URL; let words: String }
    public let links: [Link]

    public init?(_ text: AttributedString) {
        var out: [Link] = []
        for (link, range) in text.runs[\.link] {
            guard let url = link else { continue }
            let ns = NSRange(range, in: text)
            out.append(Link(range: ns, url: url, words: String(text[range].characters)))
        }
        guard !out.isEmpty else { return nil }
        links = out
    }

    public func link(at index: Int) -> Link? { links.first { NSLocationInRange(index, $0.range) } }
}

public enum HCLinkLookalike {
    /// The site the link's words name, when it is not the one it opens (`github.com` → `evil.example`).
    public static func mismatch(words: String, url: URL) -> (said: String, opens: String)? {
        let w = words.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !w.contains(" "), w.contains("."),
              let said = URL(string: w.contains("://") ? w : "https://" + w)?.host,
              let opens = url.host?.lowercased() else { return nil }
        func bare(_ h: String) -> String { h.hasPrefix("www.") ? String(h.dropFirst(4)) : h }
        let s = bare(said), o = bare(opens)
        guard s.contains("."), s != o, !o.hasSuffix("." + s) else { return nil }
        return (s, o)
    }
}

#if canImport(UIKit)
/// Glyph lookup over the layouts a block's `Text` produced.
public final class HCLinkGlyphs {
    public var placed: [(origin: CGPoint, layout: Text.Layout)] = []

    public func characterIndex(at point: CGPoint) -> Int? {
        for (origin, layout) in placed {
            for line in layout {
                let box = line.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                guard point.y >= box.minY, point.y <= box.maxY else { continue }
                for run in line {
                    for i in run.indices {
                        let glyph = run[i]
                        let r = glyph.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                        if point.x >= r.minX - 2, point.x <= r.maxX + 2, let c = glyph.characterIndices.first {
                            // `CharacterIndex` wraps one Int offset; there is no public accessor.
                            return unsafeBitCast(c, to: Int.self)
                        }
                    }
                }
            }
        }
        return nil
    }
}

public struct HCLinkPressModifier: ViewModifier {
    public let links: HCTextLinks
    @Environment(\.openURL) private var openURL
    @Environment(\.hcWorkspaceLinkRoot) private var workspaceRoot
    @State private var glyphs = HCLinkGlyphs()

    public func body(content: Content) -> some View {
        content
            .backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { geo in
                    // A class, so recording the layout re-renders nothing; read on a press only.
                    let _ = (glyphs.placed = layouts.map { (geo[$0.origin], $0.layout) })
                    Color.clear
                }
            }
            .overlay {
                HCLinkPressAnchor(links: links, glyphs: glyphs, workspaceRoot: workspaceRoot) { url in openURL(url) }
                    .allowsHitTesting(false)
            }
    }
}

/// A zero-interaction view the size of the text; it hangs a long-press recognizer on its
/// superview and reads touches in its own coordinates.
struct HCLinkPressAnchor: UIViewRepresentable {
    let links: HCTextLinks
    let glyphs: HCLinkGlyphs
    let workspaceRoot: String?
    let open: (URL) -> Void

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        view.links = links
        view.glyphs = glyphs
        view.workspaceRoot = workspaceRoot
        view.open = open
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: ()) {
        view.uninstallRecognizer()
    }

    final class AnchorView: UIView, UIGestureRecognizerDelegate {
        var links: HCTextLinks?
        var glyphs: HCLinkGlyphs?
        var workspaceRoot: String?
        var open: ((URL) -> Void)?
        /// Optional test hook so unit tests can exercise link-hit gating without SwiftUI `Text.Layout`.
        var linkHitOverrideForTesting: ((CGPoint) -> HCTextLinks.Link?)?
        private(set) var recognizer: UILongPressGestureRecognizer?

        override func willMove(toSuperview newSuperview: UIView?) {
            if newSuperview == nil {
                uninstallRecognizer()
            }
            super.willMove(toSuperview: newSuperview)
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            syncRecognizerAttachment()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncRecognizerAttachment()
        }

        func uninstallRecognizer() {
            if let recognizer {
                recognizer.delegate = nil
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
        }

        private func syncRecognizerAttachment() {
            guard window != nil, let host = superview else {
                uninstallRecognizer()
                return
            }
            if let existing = recognizer, existing.view === host {
                return
            }
            uninstallRecognizer()
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0.35
            press.delaysTouchesEnded = false
            press.delegate = self
            host.addGestureRecognizer(press)
            recognizer = press
        }

        private func link(at point: CGPoint) -> HCTextLinks.Link? {
            if let linkHitOverrideForTesting {
                return linkHitOverrideForTesting(point)
            }
            guard bounds.contains(point), let index = glyphs?.characterIndex(at: point) else { return nil }
            return links?.link(at: index)
        }

        func shouldReceiveTouch(at point: CGPoint) -> Bool {
            guard window != nil else { return false }
            guard !HCScrollGestureHierarchy.hasActiveAncestorScroll(from: self) else { return false }
            return link(at: point) != nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard gestureRecognizer === recognizer else { return true }
            return shouldReceiveTouch(at: touch.location(in: self))
        }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard gesture === recognizer else { return super.gestureRecognizerShouldBegin(gesture) }
            return shouldReceiveTouch(at: gesture.location(in: self))
        }

        @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let link = link(at: gesture.location(in: self)) else { return }
            HCLinkPressMenu.present(
                url: link.url,
                words: link.words,
                workspaceRoot: workspaceRoot,
                from: self,
                at: gesture.location(in: self),
                open: open
            )
        }
    }
}

/// The long-press menu of a link in a reply (SwiftUI `Text` rows, natively drawn prose, and
/// `UITextView` selectable text sheets alike).
@MainActor
public enum HCLinkPressMenu {
    public static func workspacePath(for url: URL, workspaceRoot: String? = nil) -> String? {
        if case let .workspace(path) = WorkspacePath.linkTarget(url, root: workspaceRoot) {
            return path
        }
        return nil
    }

    public static func allowsOpen(url: URL, workspaceRoot: String? = nil) -> Bool {
        workspacePath(for: url, workspaceRoot: workspaceRoot) != nil || HCLinkPolicy.action(for: url) != .refuse
    }

    public static func menuTitle(url: URL, words: String, workspaceRoot: String? = nil) -> String {
        if let path = workspacePath(for: url, workspaceRoot: workspaceRoot) {
            return path
        }
        if HCLinkPolicy.action(for: url) == .refuse {
            return "出于安全考虑，不打开这种链接"
        }
        if let mismatch = HCLinkLookalike.mismatch(words: words, url: url) {
            return "⚠️ 文字写的是 \(mismatch.said)，实际打开 \(mismatch.opens)"
        }
        return url.host ?? HCLinkPolicy.shortTitle(url)
    }

    private static func openIconName(for url: URL) -> String {
        switch url.scheme?.lowercased() {
        case "mailto": "envelope"
        case "tel": "phone"
        case "sms": "message"
        default: "safari"
        }
    }

    private static func openExternally(_ webURL: URL, from view: UIView?) {
        if let windowScene = view?.window?.windowScene {
            windowScene.open(webURL, options: nil, completionHandler: nil)
        } else {
            UIApplication.shared.open(webURL)
        }
    }

    public static func buildMenu(
        url: URL,
        words: String,
        workspaceRoot: String? = nil,
        from view: UIView? = nil,
        open: ((URL) -> Void)?,
        onShare: @escaping @MainActor () -> Void
    ) -> UIMenu {
        if let path = workspacePath(for: url, workspaceRoot: workspaceRoot) {
            let actions: [UIAction] = [
                UIAction(title: "预览文件", image: UIImage(systemName: "doc.text.magnifyingglass")) { _ in
                    open?(url)
                },
                UIAction(title: "复制路径", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = path
                    HCHaptics.success()
                },
            ]
            return UIMenu(title: path, children: actions)
        }
        let actionKind = HCLinkPolicy.action(for: url)
        var actions: [UIAction] = []
        if actionKind != .refuse {
            actions.append(UIAction(
                title: "打开",
                image: UIImage(systemName: openIconName(for: url))
            ) { _ in
                open?(url)
            })
        }
        if case .inApp(let webURL) = actionKind {
            actions.append(UIAction(
                title: "在 Safari 中打开",
                image: UIImage(systemName: "arrow.up.forward.app")
            ) { [weak view] _ in
                openExternally(webURL, from: view)
            })
        }
        actions.append(UIAction(
            title: "复制链接",
            image: UIImage(systemName: "link")
        ) { _ in
            UIPasteboard.general.string = url.absoluteString
            HCHaptics.success()
        })
        if actionKind != .refuse {
            actions.append(UIAction(
                title: "分享",
                image: UIImage(systemName: "square.and.arrow.up")
            ) { _ in
                onShare()
            })
        }
        return UIMenu(title: menuTitle(url: url, words: words, workspaceRoot: workspaceRoot), children: actions)
    }

    public static func presentShareSheet(url: URL, from view: UIView, at point: CGPoint) {
        guard HCLinkPolicy.action(for: url) != .refuse,
              let presenter = view.window?.rootViewController?.topmostPresented else { return }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = view
        share.popoverPresentationController?.sourceRect = CGRect(origin: point, size: .zero)
        presenter.present(share, animated: true)
    }

    public static func contextMenuConfiguration(
        url: URL,
        words: String,
        workspaceRoot: String? = nil,
        from view: UIView? = nil,
        open: ((URL) -> Void)?,
        onShare: @escaping @MainActor () -> Void
    ) -> UIContextMenuConfiguration {
        let wsPath = workspacePath(for: url, workspaceRoot: workspaceRoot)
        let mismatch = wsPath == nil ? HCLinkLookalike.mismatch(words: words, url: url) : nil
        let isRefused = wsPath == nil && HCLinkPolicy.action(for: url) == .refuse

        return UIContextMenuConfiguration(
            identifier: url.absoluteString as NSString,
            previewProvider: {
                HCLinkPreviewViewController(url: url, workspacePath: wsPath, mismatch: mismatch, isRefused: isRefused)
            },
            actionProvider: { [weak view] _ in
                buildMenu(url: url, words: words, workspaceRoot: workspaceRoot, from: view, open: open, onShare: onShare)
            }
        )
    }

    public static func textItemMenuConfiguration(
        url: URL,
        words: String,
        from view: UIView,
        open: ((URL) -> Void)?
    ) -> UITextItem.MenuConfiguration {
        let menu = buildMenu(url: url, words: words, from: view, open: open) { [weak view] in
            // Defer presentation until the text-item context menu finishes dismissing to avoid transition collisions.
            Task { @MainActor [weak view] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let view else { return }
                let anchor = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
                presentShareSheet(url: url, from: view, at: anchor)
            }
        }
        return UITextItem.MenuConfiguration(menu: menu)
    }

    public static func present(url: URL, words: String, workspaceRoot: String? = nil, from view: UIView, at point: CGPoint, open: ((URL) -> Void)?) {
        guard let presenter = view.window?.rootViewController?.topmostPresented else { return }
        HCHaptics.medium()
        if let path = workspacePath(for: url, workspaceRoot: workspaceRoot) {
            let sheet = UIAlertController(title: (path as NSString).lastPathComponent, message: path, preferredStyle: .actionSheet)
            sheet.addAction(UIAlertAction(title: "预览文件", style: .default) { _ in open?(url) })
            sheet.addAction(UIAlertAction(title: "复制路径", style: .default) { _ in
                UIPasteboard.general.string = path
                HCHaptics.success()
            })
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
            sheet.popoverPresentationController?.sourceView = view
            sheet.popoverPresentationController?.sourceRect = CGRect(origin: point, size: .zero)
            presenter.present(sheet, animated: true)
            return
        }
        let actionKind = HCLinkPolicy.action(for: url)
        var message = url.absoluteString
        if actionKind == .refuse {
            message = "出于安全考虑，不打开这种链接\n\n" + message
        } else if let mismatch = HCLinkLookalike.mismatch(words: words, url: url) {
            message = "⚠️ 文字写的是 \(mismatch.said)，实际打开的是 \(mismatch.opens)\n\n" + message
        }
        let sheet = UIAlertController(
            title: url.host ?? HCLinkPolicy.shortTitle(url),
            message: message,
            preferredStyle: .actionSheet
        )
        if actionKind != .refuse {
            sheet.addAction(UIAlertAction(title: "打开", style: .default) { _ in open?(url) })
        }
        if case .inApp(let webURL) = actionKind {
            sheet.addAction(UIAlertAction(title: "在 Safari 中打开", style: .default) { [weak view] _ in
                openExternally(webURL, from: view)
            })
        }
        sheet.addAction(UIAlertAction(title: "复制链接", style: .default) { _ in
            UIPasteboard.general.string = url.absoluteString
            HCHaptics.success()
        })
        if actionKind != .refuse {
            sheet.addAction(UIAlertAction(title: "分享", style: .default) { [weak view] _ in
                guard let view else { return }
                presentShareSheet(url: url, from: view, at: point)
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(origin: point, size: .zero)
        presenter.present(sheet, animated: true)
    }
}

/// Compact native preview card lifted when long-pressing a link in `HCNativeProseUIView`.
private final class HCLinkPreviewViewController: UIViewController {
    private let url: URL
    private let workspacePath: String?
    private let mismatch: (said: String, opens: String)?
    private let isRefused: Bool

    init(url: URL, workspacePath: String?, mismatch: (said: String, opens: String)?, isRefused: Bool) {
        self.url = url
        self.workspacePath = workspacePath
        self.mismatch = mismatch
        self.isRefused = isRefused
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let hostLabel = UILabel()
        if let workspacePath {
            hostLabel.text = (workspacePath as NSString).lastPathComponent
            hostLabel.textColor = .label
        } else if isRefused {
            hostLabel.text = "不安全的链接"
            hostLabel.textColor = .systemOrange
        } else {
            hostLabel.text = url.host ?? HCLinkPolicy.shortTitle(url)
            hostLabel.textColor = .label
        }
        hostLabel.font = UIFont.preferredFont(forTextStyle: .headline)
        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.numberOfLines = 1
        stack.addArrangedSubview(hostLabel)

        if isRefused {
            let warn = UILabel()
            warn.text = "出于安全考虑，App 不会打开此协议链接"
            warn.font = UIFont.preferredFont(forTextStyle: .footnote)
            warn.adjustsFontForContentSizeCategory = true
            warn.textColor = .systemOrange
            warn.numberOfLines = 2
            stack.addArrangedSubview(warn)
        } else if let mismatch {
            let warn = UILabel()
            warn.text = "⚠️ 文字写的是 \(mismatch.said)，实际将打开 \(mismatch.opens)"
            warn.font = UIFont.preferredFont(forTextStyle: .footnote)
            warn.adjustsFontForContentSizeCategory = true
            warn.textColor = .systemOrange
            warn.numberOfLines = 2
            stack.addArrangedSubview(warn)
        }

        let urlLabel = UILabel()
        urlLabel.text = workspacePath ?? url.absoluteString
        urlLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
        urlLabel.adjustsFontForContentSizeCategory = true
        urlLabel.textColor = .secondaryLabel
        urlLabel.numberOfLines = 3
        urlLabel.lineBreakMode = .byTruncatingMiddle
        stack.addArrangedSubview(urlLabel)

        view.addSubview(stack)
        let safeArea = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: safeArea.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor, constant: -16),
        ])

        let targetWidth: CGFloat = 300
        let fitting = view.systemLayoutSizeFitting(
            CGSize(width: targetWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        preferredContentSize = CGSize(width: targetWidth, height: max(68, ceil(fitting.height)))
    }
}

private extension UIViewController {
    var topmostPresented: UIViewController {
        var top = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
#endif
