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
struct MacChatTableView: NSViewRepresentable {
    var rows: [ChatTableRow]
    var adapter: TableChatViewportAdapter
    /// Keep the end of the content in view while rows grow (the SwiftUI list's
    /// `.defaultScrollAnchor(.bottom, for: .sizeChanges)`).
    var followsBottom: Bool
    /// Rows that ease in when inserted (fresh tail rows).
    var freshIds: Set<String>
    var reduceMotion: Bool
    var rowContent: (ChatTableRow) -> AnyView
    var onScrollPhase: (HCChatScrollPolicy.ScrollPhaseKind, HCChatScrollPolicy.ScrollPhaseKind) -> Void
    var onScrollSample: (ScrollSample, ScrollSample) -> Void

    func makeCoordinator() -> MacChatTableCoordinator {
        MacChatTableCoordinator()
    }

    func makeNSView(context: Context) -> ChatTableScrollView {
        context.coordinator.makeScrollView()
    }

    func updateNSView(_ scrollView: ChatTableScrollView, context: Context) {
        context.coordinator.update(from: self, environment: context.environment)
    }

    static func dismantleNSView(_ scrollView: ChatTableScrollView, coordinator: MacChatTableCoordinator) {
        coordinator.dismantle()
    }
}

/// Reports wheel events before the scroll view handles them, so finger and momentum phases
/// reach the scroll controller.
final class ChatTableScrollView: NSScrollView {
    var onWheel: (@MainActor (ChatTableScrollPhaseTracker.WheelPhase, ChatTableScrollPhaseTracker.WheelPhase) -> Void)?
    var onEndLiveResize: (@MainActor () -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onWheel?(Self.phase(event.phase), Self.phase(event.momentumPhase))
        super.scrollWheel(with: event)
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize?()
    }

    static func phase(_ phase: NSEvent.Phase) -> ChatTableScrollPhaseTracker.WheelPhase {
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
final class ChatTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }
}

/// Plain row background: no selection, no separators, no hover highlight.
final class ChatTableRowView: NSTableRowView {
    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawSeparator(in dirtyRect: NSRect) {}
    override var isEmphasized: Bool { get { false } set {} }
}

/// A reusable cell hosting one SwiftUI row.
final class ChatTableCellView: NSView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("chat-table-cell")

    let host: NSHostingView<AnyView>
    /// The row the cell shows; a cell reused for the same unchanged row keeps its SwiftUI state.
    private(set) var row: ChatTableRow?
    private(set) var environmentGeneration = -1

    override init(frame: NSRect) {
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
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// Replaces the hosted row unless the cell already shows this exact row.
    func show(_ row: ChatTableRow, generation: Int, makeRoot: (ChatTableRow) -> AnyView) {
        guard self.row != row || environmentGeneration != generation else { return }
        self.row = row
        environmentGeneration = generation
        host.rootView = makeRoot(row)
    }
}

/// Root of a hosted row: the row content at its ideal height, reporting that height whenever
/// it changes, pinned to the top of the cell.
struct ChatTableCellRoot: View {
    let rowId: String
    let content: AnyView
    let spacingBelow: CGFloat
    let environment: EnvironmentValues
    let onHeight: @MainActor (String, CGFloat) -> Void

    var body: some View {
        content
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
final class ChatTableRowMeasurer {
    private let controller = NSHostingController(rootView: AnyView(EmptyView()))

    init() {
        controller.sizingOptions = []
        controller.safeAreaRegions = []
    }

    func height(of content: AnyView, spacingBelow: CGFloat, width: CGFloat, environment: EnvironmentValues) -> CGFloat {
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

/// The environment values that change how rows look. When any of them changes every row is
/// re-rendered and re-measured; other environment changes reach only rows that change anyway.
struct ChatTableEnvironmentFingerprint: Equatable {
    var palette: HappyClawPalette
    var colorScheme: ColorScheme
    var colorSchemeContrast: ColorSchemeContrast
    var dynamicTypeSize: DynamicTypeSize
    var reduceMotion: Bool
    var legibilityWeight: LegibilityWeight?
    var layoutDirection: LayoutDirection

    init(_ environment: EnvironmentValues) {
        palette = environment.hcPalette
        colorScheme = environment.colorScheme
        colorSchemeContrast = environment.colorSchemeContrast
        dynamicTypeSize = environment.dynamicTypeSize
        reduceMotion = environment.accessibilityReduceMotion
        legibilityWeight = environment.legibilityWeight
        layoutDirection = environment.layoutDirection
    }
}
#endif
