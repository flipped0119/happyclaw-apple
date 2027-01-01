#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import HappyClawCore
import HappyClawDesignSystem
import SwiftUI

/// The Mac chat list: an `NSScrollView` + single-column `NSTableView` whose cells host the same
/// SwiftUI rows the `LazyVStack` list shows.
///
/// Rows are identified by id and updated by diff (insert, delete, reload only what changed).
/// Heights are measured per row and cached by width; a row whose content grows (the streaming
/// reply, an expanded disclosure) reports its own height and only that row is re-tiled. Every
/// change keeps the content the reader sees in place: following readers stay at the bottom,
/// everyone else stays on the first visible row.
public struct MacChatTableView: NSViewRepresentable {
    public var rows: [ChatTableRow]
    public var adapter: TableChatViewportAdapter
    /// Keep the end of the content in view while rows grow (the SwiftUI list's
    /// `.defaultScrollAnchor(.bottom, for: .sizeChanges)`).
    public var followsBottom: Bool
    /// Rows that ease in when inserted (fresh tail rows).
    public var freshIds: Set<String>
    public var reduceMotion: Bool
    public var rowContent: (ChatTableRow) -> AnyView
    public var onScrollPhase: (HCChatScrollPolicy.ScrollPhaseKind, HCChatScrollPolicy.ScrollPhaseKind) -> Void
    public var onScrollSample: (ScrollSample, ScrollSample) -> Void
    public var onStreamingGlanceThresholdCrossed: (() -> Void)? = nil

    public init(
        rows: [ChatTableRow],
        adapter: TableChatViewportAdapter,
        followsBottom: Bool,
        freshIds: Set<String>,
        reduceMotion: Bool,
        rowContent: @escaping (ChatTableRow) -> AnyView,
        onScrollPhase: @escaping (HCChatScrollPolicy.ScrollPhaseKind, HCChatScrollPolicy.ScrollPhaseKind) -> Void,
        onScrollSample: @escaping (ScrollSample, ScrollSample) -> Void,
        onStreamingGlanceThresholdCrossed: (() -> Void)? = nil
    ) {
        self.rows = rows
        self.adapter = adapter
        self.followsBottom = followsBottom
        self.freshIds = freshIds
        self.reduceMotion = reduceMotion
        self.rowContent = rowContent
        self.onScrollPhase = onScrollPhase
        self.onScrollSample = onScrollSample
        self.onStreamingGlanceThresholdCrossed = onStreamingGlanceThresholdCrossed
    }

    public func makeCoordinator() -> MacChatTableCoordinator {
        MacChatTableCoordinator()
    }

    public func makeNSView(context: Context) -> ChatTableScrollView {
        context.coordinator.makeScrollView()
    }

    public func updateNSView(_ scrollView: ChatTableScrollView, context: Context) {
        context.coordinator.update(from: self, environment: context.environment)
    }

    public static func dismantleNSView(_ scrollView: ChatTableScrollView, coordinator: MacChatTableCoordinator) {
        coordinator.dismantle()
    }
}

/// Reports wheel events before the scroll view handles them, so finger and momentum phases
/// reach the scroll controller.
public final class ChatTableScrollView: NSScrollView {
    public var onWheel: (@MainActor (ChatTableScrollPhaseTracker.WheelPhase, ChatTableScrollPhaseTracker.WheelPhase) -> Void)?
    public var onEndLiveResize: (@MainActor () -> Void)?

    public override func scrollWheel(with event: NSEvent) {
        onWheel?(Self.phase(event.phase), Self.phase(event.momentumPhase))
        super.scrollWheel(with: event)
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize?()
    }

    public static func phase(_ phase: NSEvent.Phase) -> ChatTableScrollPhaseTracker.WheelPhase {
        if phase.contains(.began) { return .began }
        if phase.contains(.changed) { return .changed }
        if phase.contains(.stationary) { return .stationary }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.cancelled) { return .cancelled }
        if phase.contains(.mayBegin) { return .mayBegin }
        return .none
    }
}

/// The table itself never takes focus or draws selection: the composer keeps the keyboard.
public final class ChatTableView: NSTableView {
    public override var acceptsFirstResponder: Bool { false }
    public override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

/// Plain row background: no selection, no separators, no hover highlight.
public final class ChatTableRowView: NSTableRowView {
    public override func drawBackground(in dirtyRect: NSRect) {}
    public override func drawSelection(in dirtyRect: NSRect) {}
    public override func drawSeparator(in dirtyRect: NSRect) {}
    public override var isEmphasized: Bool { get { false } set {} }
}

/// A reusable cell hosting one SwiftUI row.
public final class ChatTableCellView: NSView {
    public static let reuseIdentifier = NSUserInterfaceItemIdentifier("chat-table-cell")

    public let host: NSHostingView<AnyView>
    /// The row the cell shows; a cell reused for the same unchanged row keeps its SwiftUI state.
    public private(set) var row: ChatTableRow?
    public private(set) var environmentGeneration = -1

    public override init(frame: NSRect) {
        host = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: frame)
        identifier = Self.reuseIdentifier
        wantsLayer = true
        // The cell is sized by the table; the hosting view only fills it.
        host.sizingOptions = []
        // Cells under the toolbar must not inset their content by the window's safe area.
        host.safeAreaRegions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    public override var isFlipped: Bool { true }

    /// Replaces the hosted row unless the cell already shows this exact row.
    public func show(_ row: ChatTableRow, generation: Int, makeRoot: (ChatTableRow) -> AnyView) {
        guard self.row != row || environmentGeneration != generation else { return }
        self.row = row
        environmentGeneration = generation
        host.rootView = makeRoot(row)
    }
}

/// Root of a hosted row: the row content at its ideal height, reporting that height whenever
/// it changes, pinned to the top of the cell.
public struct ChatTableCellRoot: View {
    public let rowId: String
    public let content: AnyView
    public let spacingBelow: CGFloat
    public let environment: EnvironmentValues
    public let onHeight: @MainActor (String, CGFloat) -> Void

    public var body: some View {
        content
            // Whole-message rows: a code block's fold lands on its header (`MacChatTableCoordinator`).
            .environment(\.chatRowReportsCodeHeader, true)
            .coordinateSpace(.named(ChatRowCoordinateSpace.name))
            .padding(.bottom, spacingBelow)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                onHeight(rowId, height)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // One SwiftUI identity per row: a recycled cell never carries another row's state.
            .id(rowId)
            .environment(\.self, environment)
    }
}

/// Measures rows that have no cell (offscreen, or about to be shown) at the column width.
@MainActor
public final class ChatTableRowMeasurer {
    private let controller = NSHostingController(rootView: AnyView(EmptyView()))

    public init() {
        controller.sizingOptions = []
        controller.safeAreaRegions = []
    }

    public func height(of content: AnyView, spacingBelow: CGFloat, width: CGFloat, environment: EnvironmentValues) -> CGFloat {
        guard width > 0 else { return 0 }
        controller.rootView = AnyView(
            content
                .padding(.bottom, spacingBelow)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: width, alignment: .top)
                .environment(\.self, environment)
        )
        let size = controller.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        // Release the content: a parked row must not keep observing the store.
        controller.rootView = AnyView(EmptyView())
        return size.height.isFinite ? size.height : 0
    }
}
#endif
