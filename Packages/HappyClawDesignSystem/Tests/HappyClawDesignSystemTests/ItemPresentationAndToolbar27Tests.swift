import SwiftUI
import Testing
import HappyClawDesignSystem

@Suite("Item presentation and toolbar 27 helpers")
struct ItemPresentationAndToolbar27Tests {
    private struct NonIdentifiableTarget: Equatable {
        let name: String
    }

    @MainActor
    private final class Box<Value> {
        var value: Value

        init(_ value: Value) {
            self.value = value
        }

        var binding: Binding<Value> {
            Binding(
                get: { self.value },
                set: { self.value = $0 }
            )
        }
    }

    @MainActor
    @Test("Fallback isPresented binding tracks optional item presence and clears on dismissal")
    func fallbackBindingLifecycle() {
        let box = Box<NonIdentifiableTarget?>(nil)
        let isPresented = HCItemPresentation27.isPresentedBinding(for: box.binding)

        #expect(isPresented.wrappedValue == false)
        #expect(box.value == nil)

        box.value = NonIdentifiableTarget(name: "alpha")
        #expect(isPresented.wrappedValue == true)

        // Writing `true` while an item is already presented must not clear or mutate it.
        isPresented.wrappedValue = true
        #expect(box.value == NonIdentifiableTarget(name: "alpha"))
        #expect(isPresented.wrappedValue == true)

        // Writing `false` represents system dismissal and must reset the single optional source to nil.
        isPresented.wrappedValue = false
        #expect(box.value == nil)
        #expect(isPresented.wrappedValue == false)

        // Writing `true` when no item is set cannot fabricate a value.
        isPresented.wrappedValue = true
        #expect(box.value == nil)
        #expect(isPresented.wrappedValue == false)

        // Re-presenting with a new item and dismissing works repeatedly.
        box.value = NonIdentifiableTarget(name: "beta")
        #expect(isPresented.wrappedValue == true)
        isPresented.wrappedValue = false
        #expect(box.value == nil)
        #expect(isPresented.wrappedValue == false)
    }

    @MainActor
    @Test("Fallback isPresented binding supports tuple payloads without Identifiable conformance")
    func fallbackBindingWithTupleItem() {
        let box = Box<(workspaceJid: String, sessionId: String)?>(nil)
        let isPresented = HCItemPresentation27.isPresentedBinding(for: box.binding)

        #expect(isPresented.wrappedValue == false)
        box.value = ("ws-1", "sess-42")
        #expect(isPresented.wrappedValue == true)

        isPresented.wrappedValue = false
        #expect(box.value == nil)
        #expect(isPresented.wrappedValue == false)
    }

    @MainActor
    @Test("hcConfirmationDialog and hcAlert overloads construct views for LocalizedStringKey and StringProtocol")
    func presentationModifiersConstructAllOverloads() {
        let box = Box<NonIdentifiableTarget?>(NonIdentifiableTarget(name: "doc.md"))
        let binding = box.binding
        let dynamicTitle = "Dynamic Title"

        let dialogKeyWithMessage = Text("host").hcConfirmationDialog(
            "Delete item?",
            item: binding,
            titleVisibility: .visible
        ) { target in
            Button("Delete \(target.name)", role: .destructive) {}
        } message: { target in
            Text("Will delete \(target.name)")
        }

        let dialogStringWithMessage = Text("host").hcConfirmationDialog(
            dynamicTitle,
            item: binding
        ) { target in
            Button(target.name) {}
        } message: { target in
            Text(target.name)
        }

        let dialogKeyNoMessage = Text("host").hcConfirmationDialog(
            "Confirm",
            item: binding,
            titleVisibility: .hidden
        ) { target in
            Button(target.name) {}
        }

        let dialogStringNoMessage = Text("host").hcConfirmationDialog(
            dynamicTitle,
            item: binding
        ) { target in
            Button(target.name) {}
        }

        let alertKeyWithMessage = Text("host").hcAlert("Rename", item: binding) { target in
            Button(target.name) {}
        } message: { target in
            Text(target.name)
        }

        let alertStringWithMessage = Text("host").hcAlert(dynamicTitle, item: binding) { target in
            Button(target.name) {}
        } message: { target in
            Text(target.name)
        }

        let alertKeyNoMessage = Text("host").hcAlert("Rename", item: binding) { target in
            Button(target.name) {}
        }

        let alertStringNoMessage = Text("host").hcAlert(dynamicTitle, item: binding) { target in
            Button(target.name) {}
        }

        #expect(String(describing: type(of: dialogKeyWithMessage)).isEmpty == false)
        #expect(String(describing: type(of: dialogStringWithMessage)).isEmpty == false)
        #expect(String(describing: type(of: dialogKeyNoMessage)).isEmpty == false)
        #expect(String(describing: type(of: dialogStringNoMessage)).isEmpty == false)
        #expect(String(describing: type(of: alertKeyWithMessage)).isEmpty == false)
        #expect(String(describing: type(of: alertStringWithMessage)).isEmpty == false)
        #expect(String(describing: type(of: alertKeyNoMessage)).isEmpty == false)
        #expect(String(describing: type(of: alertStringNoMessage)).isEmpty == false)
    }

    @MainActor
    @Test("Toolbar minimization and status bar visibility modifiers construct cleanly across platforms")
    func toolbarAndStatusBarModifiersConstruct() {
        let minimized = Text("chat").hcToolbarMinimizeOnScrollDown()
        let neverMinimized = Text("chat").hcToolbarMinimizationBehavior(.never)
        let automaticMinimized = Text("chat").hcToolbarMinimizationBehavior(.automatic)
        let hiddenStatusBar = Text("viewer").hcStatusBarHidden(true)
        let automaticStatusBar = Text("viewer").hcStatusBarHidden(false)

        let hiddenModifier = HCStatusBarHiddenModifier(hidden: true)
        let shownModifier = HCStatusBarHiddenModifier(hidden: false)
        let minimizeModifier = HCToolbarMinimizeOnScrollDownModifier()
        let neverModifier = HCToolbarMinimizationModifier(policy: .never)

        #expect(hiddenModifier.hidden == true)
        #expect(shownModifier.hidden == false)
        #expect(neverModifier.policy == .never)
        #expect(String(describing: type(of: minimizeModifier)).isEmpty == false)
        #expect(String(describing: type(of: minimized)).isEmpty == false)
        #expect(String(describing: type(of: neverMinimized)).isEmpty == false)
        #expect(String(describing: type(of: automaticMinimized)).isEmpty == false)
        #expect(String(describing: type(of: hiddenStatusBar)).isEmpty == false)
        #expect(String(describing: type(of: automaticStatusBar)).isEmpty == false)
    }
}
