import SwiftUI

extension View {
    /// Turns form fields off while a save runs. The keyboard goes first. A last keystroke can still come
    /// in between, so the model has to refuse changes too: see `AppModel.changeEdit` and `changeDraft`.
    ///
    /// Do not use a plain `disabled` on a field that can have the focus. SwiftUI then takes the keyboard
    /// from a multi-line text field while `focus` still asks for it, and gives it back in an endless
    /// loop. The app stops answering until it is killed.
    func frozen<Field: Hashable>(_ isFrozen: Bool, focus: FocusState<Field?>.Binding) -> some View {
        modifier(FrozenForm(isFrozen: isFrozen, focus: focus))
    }
}

private struct FrozenForm<Field: Hashable>: ViewModifier {
    let isFrozen: Bool
    let focus: FocusState<Field?>.Binding

    func body(content: Content) -> some View {
        content
            .disabled(isFrozen && focus.wrappedValue == nil)
            .onChange(of: isFrozen, initial: true) {
                if isFrozen { focus.wrappedValue = nil }
            }
            // Return or Tab can move the focus on in the same moment. It must not keep the fields on.
            .onChange(of: focus.wrappedValue) {
                if isFrozen, focus.wrappedValue != nil { focus.wrappedValue = nil }
            }
    }
}
