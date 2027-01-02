#if canImport(UIKit)
import HappyClawDesignSystem
import SwiftUI
import UIKit

/// One menu row for `HCComposerLazyAttachMenuButton` (modeled after Alma `AttachMenuButton`).
@MainActor
struct HCComposerLazyMenuItem {
    var title: String
    var systemImage: String?
    var subtitle: String? = nil
    var disabled = false
    var destructive = false
    var startsGroup = false
    var groupTitle: String? = nil
    var checked = false
    var children: [HCComposerLazyMenuItem]? = nil
    var action: () -> Void = {}
}

/// UIKit-backed composer `+` button whose menu items are constructed lazily via
/// `UIDeferredMenuElement.uncached` only when the user actually taps to open the menu.
///
/// This eliminates eager `UIPasteboard.general.hasImages` XPC polling on session switch and app
/// activation, preventing main-thread XPC stalls and spurious iOS paste permission banners while
/// keeping "粘贴图片" up-to-date whenever the user opens the `+` menu.
struct HCComposerLazyAttachMenuButton<LabelView: View>: View {
    let accessibilityLabel: String
    let items: () -> [HCComposerLazyMenuItem]
    @ViewBuilder let label: () -> LabelView

    var body: some View {
        Button(action: {}) {
            label()
        }
        .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .overlay {
            HCComposerLazyAttachMenuOverlay(
                accessibilityLabel: accessibilityLabel,
                items: items
            )
        }
    }
}

private struct HCComposerLazyAttachMenuOverlay: UIViewRepresentable {
    let accessibilityLabel: String
    let items: () -> [HCComposerLazyMenuItem]

    func makeUIView(context: Context) -> HCComposerLazyMenuButtonHost {
        HCComposerLazyMenuButtonHost()
    }

    func updateUIView(_ host: HCComposerLazyMenuButtonHost, context: Context) {
        host.accessibilityLabel = accessibilityLabel
        host.itemsProvider = items
    }
}

final class HCComposerLazyMenuButtonHost: UIButton {
    var itemsProvider: () -> [HCComposerLazyMenuItem] = { [] }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isAccessibilityElement = true
        accessibilityTraits = .button
        showsMenuAsPrimaryAction = true
        menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                MainActor.assumeIsolated {
                    guard let self else {
                        completion([])
                        return
                    }
                    completion(self.resolveDeferredMenuElements())
                }
            },
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    @MainActor
    func resolveDeferredMenuElements() -> [UIMenuElement] {
        Self.buildElements(itemsProvider())
    }

    static func buildElements(_ items: [HCComposerLazyMenuItem]) -> [UIMenuElement] {
        var groups: [(title: String, elements: [UIMenuElement])] = [("", [])]
        for item in items {
            if item.startsGroup, !(groups.last?.elements.isEmpty ?? true) {
                groups.append(("", []))
            }
            if let title = item.groupTitle {
                groups[groups.count - 1].title = title
            }
            groups[groups.count - 1].elements.append(buildElement(item))
        }
        let nonEmpty = groups.filter { !$0.elements.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        if nonEmpty.count == 1, nonEmpty[0].title.isEmpty {
            return nonEmpty[0].elements
        }
        return nonEmpty.map { UIMenu(title: $0.title, options: .displayInline, children: $0.elements) }
    }

    private static func buildElement(_ item: HCComposerLazyMenuItem) -> UIMenuElement {
        let image = item.systemImage.flatMap { UIImage(systemName: $0) }
        if var children = item.children {
            if item.disabled {
                children = children.map { child in
                    var copy = child
                    copy.disabled = true
                    return copy
                }
            }
            let options: UIMenu.Options = children.contains(where: \.checked) ? .singleSelection : []
            let submenu = UIMenu(title: item.title, image: image, options: options, children: buildElements(children))
            submenu.subtitle = item.subtitle
            return submenu
        }
        var attributes: UIMenuElement.Attributes = item.disabled ? .disabled : []
        if item.destructive {
            attributes.insert(.destructive)
        }
        let action = UIAction(
            title: item.title,
            image: image,
            attributes: attributes,
            state: item.checked ? .on : .off
        ) { _ in
            MainActor.assumeIsolated {
                item.action()
            }
        }
        action.subtitle = item.subtitle
        return action
    }
}
#endif
