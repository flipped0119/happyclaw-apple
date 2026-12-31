import SwiftUI
import HappyClawCore

// MARK: - Non-List Swipe Actions (iOS 27 / macOS 27)

public extension View {
    /// Coordinates row `.swipeActions` / `.hcSwipeActions` inside non-`List` scrollable containers
    /// (`ScrollView` with `LazyVStack`, `LazyVGrid`, or stacks) on iOS 27.0+ / macOS 27.0+.
    /// Passes through unchanged on earlier OS versions.
    @ViewBuilder
    func hcSwipeActionsContainer() -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            self.swipeActionsContainer()
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Attaches swipe actions with optional presentation-change callbacks on iOS 27.0+ / macOS 27.0+.
    /// Falls back to standard `.swipeActions(edge:allowsFullSwipe:content:)` on earlier OS versions
    /// or when `onPresentationChanged` is `nil`.
    @ViewBuilder
    func hcSwipeActions<Actions: View>(
        edge: HorizontalEdge = .trailing,
        allowsFullSwipe: Bool = true,
        @ViewBuilder content: () -> Actions,
        onPresentationChanged: ((Bool) -> Void)? = nil
    ) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *), let onPresentationChanged {
            self.swipeActions(
                edge: edge,
                allowsFullSwipe: allowsFullSwipe,
                content: content,
                onPresentationChanged: onPresentationChanged
            )
        } else {
            self.swipeActions(
                edge: edge,
                allowsFullSwipe: allowsFullSwipe,
                content: content
            )
        }
        #else
        self.swipeActions(
            edge: edge,
            allowsFullSwipe: allowsFullSwipe,
            content: content
        )
        #endif
    }
}

// MARK: - Reorderable Containers (iOS 27 / macOS 27)

public extension DynamicViewContent {
    /// Enables drag-to-reorder on this dynamic content (`ForEach`) inside an enclosing
    /// `.hcReorderContainer` on iOS 27.0+ / macOS 27.0+.
    /// Returns `some View` via `@ViewBuilder` so `#available` branches type-check cleanly
    /// without conflicting opaque `DynamicViewContent` concrete types.
    @ViewBuilder
    func hcReorderable(isEnabled: Bool = true) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *), isEnabled {
            self.reorderable()
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Sectioned / multi-collection variant tagging this `ForEach` with `collectionID`
    /// for use inside `.hcReorderContainer(for:in:isEnabled:onMove:)` on iOS 27.0+ / macOS 27.0+.
    @ViewBuilder
    func hcReorderable<CollectionID: Hashable & Sendable>(
        collectionID: CollectionID,
        isEnabled: Bool = true
    ) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *), isEnabled {
            self.reorderable(collectionID: collectionID)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// Top-level `ForEach` wrapper applying `.reorderable()` on iOS 27.0+ / macOS 27.0+ when enabled
/// and rendering a plain `ForEach` on earlier OS versions or while disabled (e.g. during search).
public struct HCReorderableForEach<
    Data: RandomAccessCollection,
    ID: Hashable,
    Content: View
>: View {
    private let data: Data
    private let id: KeyPath<Data.Element, ID>
    private let isEnabled: Bool
    private let content: (Data.Element) -> Content

    public init(
        _ data: Data,
        id: KeyPath<Data.Element, ID>,
        isEnabled: Bool = true,
        @ViewBuilder content: @escaping (Data.Element) -> Content
    ) {
        self.data = data
        self.id = id
        self.isEnabled = isEnabled
        self.content = content
    }

    public init(
        _ data: Data,
        isEnabled: Bool = true,
        @ViewBuilder content: @escaping (Data.Element) -> Content
    ) where Data.Element: Identifiable, Data.Element.ID == ID {
        self.data = data
        self.id = \.id
        self.isEnabled = isEnabled
        self.content = content
    }

    public var body: some View {
        ForEach(data, id: id, content: content)
            .hcReorderable(isEnabled: isEnabled)
    }
}

public extension View {
    /// Attaches a single-collection drag-to-reorder container on iOS 27.0+ / macOS 27.0+
    /// and bridges `ReorderDifference` to platform-independent `HCReorderDestination`.
    /// Passes through unchanged on earlier OS versions.
    @ViewBuilder
    func hcReorderContainer<Item: Identifiable>(
        for type: Item.Type,
        isEnabled: Bool = true,
        onMove: @escaping ([Item.ID], HCReorderDestination<Item.ID>) -> Void
    ) -> some View where Item.ID: Sendable {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            self.reorderContainer(for: type, isEnabled: isEnabled) { difference in
                let destination: HCReorderDestination<Item.ID>
                switch difference.destination.position {
                case .before(let targetID):
                    destination = .before(targetID)
                case .end:
                    destination = .end
                }
                onMove(difference.sources, destination)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Attaches a sectioned / multi-collection drag-to-reorder container on iOS 27.0+ / macOS 27.0+
    /// and bridges `ReorderDifference` to `(sources, destination, collectionID)`.
    /// Passes through unchanged on earlier OS versions.
    @ViewBuilder
    func hcReorderContainer<Item: Identifiable, CollectionID: Hashable & Sendable>(
        for type: Item.Type,
        in collectionID: CollectionID.Type,
        isEnabled: Bool = true,
        onMove: @escaping ([Item.ID], HCReorderDestination<Item.ID>, CollectionID) -> Void
    ) -> some View where Item.ID: Sendable {
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            self.reorderContainer(for: type, in: collectionID, isEnabled: isEnabled) { difference in
                let destination: HCReorderDestination<Item.ID>
                switch difference.destination.position {
                case .before(let targetID):
                    destination = .before(targetID)
                case .end:
                    destination = .end
                }
                onMove(difference.sources, destination, difference.destination.collectionID)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}
