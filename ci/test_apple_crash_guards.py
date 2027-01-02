#!/usr/bin/env python3
"""End-to-end negative & positive regression self-test for ci/check_apple_crash_guards.py.

Constructs isolated temporary Swift repositories for all 5 L1 crash-safety and
Apple-platform guard rules, invokes `ci/check_apple_crash_guards.py --root <tmp>`
as a real subprocess, and verifies:
  - 5/5 violating fixtures are blocked with exit code != 0 and exact rule diagnostics;
  - 5/5 valid allowlisted fixtures pass with exit code == 0;
  - adversarial edge cases (comments, string literals, #if combinations, else-branch
    traps, protocol requirements) behave accurately.

Usage:
  python3 -I ci/test_apple_crash_guards.py
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import subprocess
import sys
import tempfile

SCRIPT = Path(__file__).resolve().with_name("check_apple_crash_guards.py")


@dataclass(frozen=True)
class Case:
    rule: str
    kind: str  # "negative" | "positive"
    title: str
    files: dict[str, str]
    expected_substrings: tuple[str, ...] = ()


CASES: tuple[Case, ...] = (
    # ------------------------------------------------------------------
    # Rule 1: no-uikit-split-view
    # ------------------------------------------------------------------
    Case(
        rule="no-uikit-split-view",
        kind="negative",
        title="Unguarded UISplitViewController & NavigationSplitView on UIKit paths",
        files={
            "Packages/DemoFeatures/Sources/DemoFeatures/BadSplit.swift": """\
import SwiftUI
#if canImport(UIKit)
import UIKit
let controller = UISplitViewController(style: .doubleColumn)
#endif

struct BadSplitView: View {
    var body: some View {
        NavigationSplitView {
            Text("Sidebar")
        } detail: {
            Text("Detail")
        }
    }
}

#if os(iOS) || os(macOS)
struct MixedPlatformSplit: View {
    var body: some View {
        NavigationSplitView { Text("A") } detail: { Text("B") }
    }
}
#endif
""",
            "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SidebarInteractiveSwipeCollapse.swift": """\
import UIKit
final class BadSubclass: UISplitViewController {}
let badAlloc = UISplitViewController(style: .doubleColumn)
let badMultilineInit = UISplitViewController
    .init(style: .doubleColumn)
final class BadMultilineSubclass:
    UISplitViewController {}
""",
        },
        expected_substrings=(
            "[no-uikit-split-view]",
            "BadSplit.swift:4:",
            "BadSplit.swift:9:",
            "BadSplit.swift:20:",
            "SidebarInteractiveSwipeCollapse.swift:2:",
            "SidebarInteractiveSwipeCollapse.swift:3:",
            "SidebarInteractiveSwipeCollapse.swift:4:",
            "SidebarInteractiveSwipeCollapse.swift:6:",
            "Fix:",
        ),
    ),
    Case(
        rule="no-uikit-split-view",
        kind="positive",
        title="macOS-gated NavigationSplitView, Apps/macOS, legacy bridge types, comments & strings",
        files={
            "Packages/DemoFeatures/Sources/DemoFeatures/MacOnlySplit.swift": """\
import SwiftUI

// UISplitViewController and NavigationSplitView in comments are ignored.
/* NavigationSplitView { Text("block comment") } detail: {} */
let doc = "Never mount UISplitViewController or NavigationSplitView on iOS"
var visibility: NavigationSplitViewVisibility = .automatic
var column: NavigationSplitViewColumn = .detail

#if os(macOS)
struct MacSplitA: View {
    var body: some View { NavigationSplitView { Text("A") } detail: { Text("B") } }
}
#endif

#if canImport(AppKit)
struct MacSplitB: View {
    var body: some View { NavigationSplitView { Text("A") } detail: { Text("B") } }
}
#endif

#if !canImport(UIKit)
struct MacSplitC: View {
    var body: some View { NavigationSplitView { Text("A") } detail: { Text("B") } }
}
#endif

#if canImport(UIKit)
struct AdaptiveSplit: View {
    var body: some View { NavigationStack { Text("iOS") } }
}
#else
struct AdaptiveSplit: View {
    var body: some View { NavigationSplitView { Text("macOS") } detail: { Text("Detail") } }
}
#endif
""",
            "Apps/macOS/Sources/MacWindowShell.swift": """\
import SwiftUI
struct MacWindowShell: View {
    var body: some View { NavigationSplitView { Text("Sidebar") } detail: { Text("Detail") } }
}
""",
            "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SidebarInteractiveSwipeCollapse.swift": """\
#if canImport(UIKit)
import UIKit
final class Bridge {
    weak var attachedSplit: UISplitViewController?
    func width(of split: UISplitViewController) -> CGFloat { split.primaryColumnWidth }
}
#endif
""",
        },
    ),
    # ------------------------------------------------------------------
    # Rule 2: transferable-filename-sanitization
    # ------------------------------------------------------------------
    Case(
        rule="transferable-filename-sanitization",
        kind="negative",
        title="Unsanitized .fileExporter(defaultFilename:) and Transferable missing .suggestedFileName",
        files={
            "Packages/DemoChatUI/Sources/DemoChatUI/BadExport.swift": """\
import SwiftUI

struct BadExportView: View {
    @State var exporting = false
    let rawTitle: String? = nil
    var body: some View {
        Text("Export")
            .fileExporter(
                isPresented: $exporting,
                item: BadTransfer(),
                contentTypes: [.png],
                defaultFilename: rawTitle
            ) { _ in }
            .fileExporter(
                isPresented: $exporting,
                item: BadTransfer(),
                contentTypes: [.png],
                defaultFilename: HCTransferableFilename.sanitize(rawTitle, fallback: "f") + "/bad"
            ) { _ in }
            .fileExporter(
                isPresented: $exporting,
                item: BadTransfer(),
                contentTypes: [.png],
                defaultFilename: ".."
            ) { _ in }
    }
}

struct BadTransfer: Transferable {
    let url = URL(fileURLWithPath: "/tmp/a")
    let fallback = "safe.png"
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { _ in Data() }
        FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url) }
        DataRepresentation(exportedContentType: .png) { _ in Data() }
            .suggestedFileName { _ in "../bad" }
        DataRepresentation(exportedContentType: .png) { _ in Data() }
            .suggestedFileName { _ in "" }
        DataRepresentation(exportedContentType: .png) { _ in Data() }
            .suggestedFileName { _ in ".." }
        FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url) }
            .suggestedFileName { item in
                if item.fallback.isEmpty { return "dir/escape.png" }
                return item.fallback
            }
    }
}
""",
        },
        expected_substrings=(
            "[transferable-filename-sanitization]",
            "BadExport.swift:12:",
            "BadExport.swift:18:",
            "BadExport.swift:24:",
            "BadExport.swift:33:",
            "BadExport.swift:34:",
            "BadExport.swift:36:",
            "BadExport.swift:38:",
            "BadExport.swift:40:",
            "BadExport.swift:42:",
            "Fix:",
        ),
    ),
    Case(
        rule="transferable-filename-sanitization",
        kind="positive",
        title="Sanitized .fileExporter, safe static literal, chained .suggestedFileName, import-only & NSItemProvider",
        files={
            "Packages/DemoChatUI/Sources/DemoChatUI/GoodExport.swift": """\
import SwiftUI

struct GoodExportView: View {
    @State var exporting = false
    let rawTitle: String? = "hello/world"
    var body: some View {
        Text("Export")
            // .fileExporter(isPresented: $exporting, item: x, contentTypes: [.png], defaultFilename: rawTitle)
            .fileExporter(
                isPresented: $exporting,
                item: GoodTransfer(),
                contentTypes: [.png],
                defaultFilename: HCTransferableFilename.sanitize(rawTitle, fallback: "HappyClaw-Export")
            ) { _ in }
            .fileExporter(
                isPresented: $exporting,
                item: GoodTransfer(),
                contentTypes: [.png],
                defaultFilename: "HappyClaw Reply"
            ) { _ in }
    }
}

struct GoodTransfer: Transferable {
    let url = URL(fileURLWithPath: "/tmp/a")
    let filename = "export.png"
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { _ in Data() }
            .exportingCondition { _ in true }
            .suggestedFileName { HCTransferableFilename.sanitizeBase($0.filename, fallback: "Image", extension: "png") }
        FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url) }
            .suggestedFileName { $0.filename }
        DataRepresentation(importedContentType: .png) { _ in GoodTransfer() }
    }
}

func loadFromProvider(_ provider: NSItemProvider) {
    _ = provider.loadFileRepresentation(forTypeIdentifier: "public.data") { @Sendable _, _ in }
    _ = provider.loadDataRepresentation(forTypeIdentifier: "public.png") { @Sendable _, _ in }
}
""",
        },
    ),
    # ------------------------------------------------------------------
    # Rule 3: no-available-in-toolbar-builder
    # ------------------------------------------------------------------
    Case(
        rule="no-available-in-toolbar-builder",
        kind="negative",
        title="#available(...) inside multi-line @ToolbarContentBuilder declaration body",
        files={
            "Packages/DemoFeatures/Sources/DemoFeatures/BadToolbar.swift": """\
import SwiftUI

struct BadToolbarView: View {
    @ToolbarContentBuilder
    private var mainToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Text("Always")
        }
        if #available(iOS 26.0, macOS 26.0, *) {
            ToolbarItem(placement: .secondaryAction) {
                Text("New")
            }
        }
    }

    @ToolbarContentBuilder
    private func dynamicToolbar<T: View>(label: () -> T) -> some ToolbarContent {
        if #unavailable(iOS 26) {
            ToolbarItem(placement: .cancellationAction) { label() }
        }
    }

    var body: some View { Text("Hi") }
}
""",
        },
        expected_substrings=(
            "[no-available-in-toolbar-builder]",
            "BadToolbar.swift:9:",
            "BadToolbar.swift:18:",
            "Fix:",
        ),
    ),
    Case(
        rule="no-available-in-toolbar-builder",
        kind="positive",
        title="Hoisted #available in @ViewBuilder/.hcToolbar, @available attribute, protocol requirement & comments",
        files={
            "Packages/DemoFeatures/Sources/DemoFeatures/GoodToolbar.swift": """\
import SwiftUI

protocol ToolbarProvider {
    @ToolbarContentBuilder
    func makeToolbar() -> some ToolbarContent
    var helperValue: Int { get }
}

extension View {
    @ViewBuilder
    func hcToolbar<Content: ToolbarContent>(
        @ToolbarContentBuilder content: () -> Content
    ) -> some View {
        if #available(iOS 26, macOS 26, *) {
            self.toolbar { content().sharedBackgroundVisibility(.hidden) }
        } else {
            self.toolbar(content: content)
        }
    }
}

struct GoodToolbarView: View {
    @available(iOS 26.0, macOS 26.0, *)
    @ToolbarContentBuilder
    private var toolbar26: some ToolbarContent {
        // if #available(iOS 27, *) in comment is ignored
        ToolbarItem(placement: .primaryAction) {
            Text("#available(iOS 27, *)")
        }
    }

    var body: some View {
        Text("Hi").hcToolbar {
            ToolbarItem(placement: .primaryAction) { Text("OK") }
        }
    }
}
""",
        },
    ),
    # ------------------------------------------------------------------
    # Rule 4: guard-unuser-notification-center
    # ------------------------------------------------------------------
    Case(
        rule="guard-unuser-notification-center",
        kind="negative",
        title="Unguarded, negated, or else-branch UNUserNotificationCenter.current() calls",
        files={
            "Packages/DemoSupport/Sources/DemoSupport/BadNotifications.swift": """\
import UserNotifications

final class BadNotifications {
    func directCall() {
        _ = UNUserNotificationCenter.current()
    }

    func insideElseBranch() {
        guard UserNotificationCenterAvailability.isAvailable() else {
            _ = UNUserNotificationCenter.current()
            return
        }
    }

    func negatedGuard() {
        guard !UserNotificationCenterAvailability.isAvailable() else { return }
        _ = UNUserNotificationCenter.current()
    }

    func siblingMethodAfterSafeMethod() {
        _ = UNUserNotificationCenter.current()
    }

    func compoundAndEarlyExit(enabled: Bool) {
        if enabled && !UserNotificationCenterAvailability.isAvailable() { return }
        _ = UNUserNotificationCenter.current()
    }

    func commaConditionEarlyExit(opt: Int?) {
        if let _ = opt, !UserNotificationCenterAvailability.isAvailable() { return }
        _ = UNUserNotificationCenter.current()
    }

    func debugOnlyGuardCrossIfdef() {
        #if DEBUG
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        #endif
        _ = UNUserNotificationCenter.current()
    }

    func debugOnlyReturnInsideEarlyExit() {
        if !UserNotificationCenterAvailability.isAvailable() {
            #if DEBUG
            return
            #endif
        }
        _ = UNUserNotificationCenter.current()
    }
}
""",
        },
        expected_substrings=(
            "[guard-unuser-notification-center]",
            "BadNotifications.swift:5:",
            "BadNotifications.swift:10:",
            "BadNotifications.swift:17:",
            "BadNotifications.swift:21:",
            "BadNotifications.swift:26:",
            "BadNotifications.swift:31:",
            "BadNotifications.swift:38:",
            "BadNotifications.swift:47:",
            "Fix:",
        ),
    ),
    Case(
        rule="guard-unuser-notification-center",
        kind="positive",
        title="Dominating guard/if UserNotificationCenterAvailability.isAvailable() and allowlisted file",
        files={
            "Packages/DemoSupport/Sources/DemoSupport/GoodNotifications.swift": """\
import UserNotifications

final class GoodNotifications {
    func guardedWithGuard() async {
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        do {
            _ = await UNUserNotificationCenter.current().notificationSettings()
        }
    }

    func guardedWithIf() {
        if UserNotificationCenterAvailability.isAvailable() {
            _ = UNUserNotificationCenter.current()
        }
    }

    func guardedWithEarlyReturn() {
        if !UserNotificationCenterAvailability.isAvailable() { return }
        _ = UNUserNotificationCenter.current()
    }

    func guardedWithOrEarlyReturn(disabled: Bool) {
        if disabled || !UserNotificationCenterAvailability.isAvailable() { return }
        _ = UNUserNotificationCenter.current()
    }

    func guardedAcrossAllIfdefBranches() {
        #if DEBUG
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        #else
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        #endif
        _ = UNUserNotificationCenter.current()
    }

    func commentAndStringOnly() {
        // UNUserNotificationCenter.current()
        let note = "UNUserNotificationCenter.current()"
        _ = note
    }
}
""",
            "Packages/HappyClawCore/Sources/HappyClawCore/UserNotificationCenterAvailability.swift": """\
import Foundation
public enum UserNotificationCenterAvailability {
    public static func isAvailable() -> Bool { true }
    static func selfAllowlisted() { _ = UNUserNotificationCenter.current() }
}
""",
        },
    ),
    # ------------------------------------------------------------------
    # Rule 5: tests-debug-symbol-guard
    # ------------------------------------------------------------------
    Case(
        rule="tests-debug-symbol-guard",
        kind="negative",
        title="Tests referencing #if DEBUG type/member/enum-case symbols outside #if DEBUG",
        files={
            "Packages/DemoPkg/Sources/DemoPkg/Service.swift": """\
public final class SyncEngine {
    #if DEBUG
    public static var debugFailureOverride: (() -> Void)?
    public func debugForceDisconnect() {}
    public static var shared: SyncEngine { SyncEngine() }
    #else
    public static let shared = SyncEngine()
    #endif
}

public enum SyncMode {
    case live
    #if DEBUG
    case syntheticReplay
    #endif
}

#if DEBUG
public enum DebugRenderProbe {
    public static func record() {}
}
public func debugProbe() -> Bool { true }
#endif
""",
            "Packages/DemoPkg/Tests/DemoPkgTests/UnguardedTests.swift": """\
import Testing

@Test func breaksReleaseBuild() {
    SyncEngine.debugFailureOverride = nil
    SyncEngine.shared.debugForceDisconnect()
    let mode: SyncMode = .syntheticReplay
    DebugRenderProbe.record()
    #expect(debugProbe())
    #require(SyncEngine.debugFailureOverride == nil)
    _ = mode
}

#if !DEBUG
@Test func alsoBreaksReleaseBuild() {
    DebugRenderProbe.record()
}
#endif
""",
        },
        expected_substrings=(
            "[tests-debug-symbol-guard]",
            "UnguardedTests.swift:4:",
            "UnguardedTests.swift:5:",
            "UnguardedTests.swift:6:",
            "UnguardedTests.swift:7:",
            "UnguardedTests.swift:8:",
            "UnguardedTests.swift:9:",
            "UnguardedTests.swift:15:",
            "Fix:",
        ),
    ),
    Case(
        rule="tests-debug-symbol-guard",
        kind="positive",
        title="Tests wrapping #if DEBUG references in #if DEBUG and freely calling Release symbols",
        files={
            "Packages/DemoPkg/Sources/DemoPkg/Service.swift": """\
public final class SyncEngine {
    #if DEBUG
    public static var debugFailureOverride: (() -> Void)?
    public func debugForceDisconnect() {}
    public static var shared: SyncEngine { SyncEngine() }
    #else
    public static let shared = SyncEngine()
    #endif
}

#if DEBUG
public enum DebugRenderProbe {
    public static func record() {}
}
public func debugProbe() -> Bool { true }
#endif
""",
            "Packages/DemoPkg/Tests/DemoPkgTests/GuardedTests.swift": """\
import Testing

@Test func releaseSafeTest() {
    // DebugRenderProbe and debugFailureOverride in comments are ignored.
    let label = "DebugRenderProbe.record() SyncEngine.debugFailureOverride"
    #expect(SyncEngine.shared === SyncEngine.shared)
    _ = label
}

#if DEBUG
@Test func debugOnlyTest() {
    SyncEngine.debugFailureOverride = nil
    SyncEngine.shared.debugForceDisconnect()
    DebugRenderProbe.record()
    #expect(debugProbe())
}
#endif

#if DEBUG && canImport(Foundation)
@Test func compoundDebugGuardTest() {
    DebugRenderProbe.record()
}
#endif
""",
        },
    ),
)


def run_case(case: Case) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory(prefix=f"hc-guard-{case.rule}-{case.kind}-") as td:
        root = Path(td)
        for rel, content in case.files.items():
            target = root / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content, encoding="utf-8")

        proc = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "--root", str(root)],
            capture_output=True,
            text=True,
            check=False,
        )
        combined = (proc.stdout + "\n" + proc.stderr).strip()

        if case.kind == "negative":
            if proc.returncode == 0:
                return False, f"expected non-zero exit code, got 0\noutput:\n{combined}"
            missing = [s for s in case.expected_substrings if s not in combined]
            if missing:
                return False, f"missing expected diagnostics {missing}\noutput:\n{combined}"
            return True, f"BLOCKED (exit {proc.returncode})"
        else:
            if proc.returncode != 0:
                return False, f"expected exit code 0, got {proc.returncode}\noutput:\n{combined}"
            return True, "PASS (exit 0)"


def main() -> int:
    failures: list[str] = []
    neg_pass = pos_pass = 0
    neg_total = sum(1 for c in CASES if c.kind == "negative")
    pos_total = sum(1 for c in CASES if c.kind == "positive")

    for idx, case in enumerate(CASES, 1):
        ok, detail = run_case(case)
        status = "OK" if ok else "FAIL"
        print(f"[{idx:02d}/{len(CASES):02d}] {status:<4} ({case.kind:<8}) {case.rule}: {case.title} -> {detail}")
        if ok:
            if case.kind == "negative":
                neg_pass += 1
            else:
                pos_pass += 1
        else:
            failures.append(f"{case.rule} ({case.kind}): {detail}")

    print(
        f"\nSummary: {neg_pass}/{neg_total} negative violations blocked, "
        f"{pos_pass}/{pos_total} positive allowlist cases passed."
    )
    if failures:
        print("\nFAILURES:", file=sys.stderr)
        for item in failures:
            print(f"  - {item}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
