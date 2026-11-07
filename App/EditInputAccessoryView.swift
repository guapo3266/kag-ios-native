import KAGCore
import SwiftUI

/// Native text input bar shown above the iOS keyboard when an `[edit]` box is tapped, so the
/// keyboard never covers inputs placed low on the canvas (e.g. `top=649`). The value is stored
/// in the VM and written to the bound JS variable (`f.player.name`) on `[commit]`.
struct EditInputAccessoryView: View {
    let edit: EditState
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    @State private var text: String
    @FocusState private var focused: Bool

    init(edit: EditState, onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.edit = edit
        self.onCommit = onCommit
        self.onCancel = onCancel
        _text = State(initialValue: edit.value)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture {
                    onCommit(text)
                }
            HStack(spacing: 12) {
                Image(systemName: "character.cursor.ibeam")
                    .foregroundColor(.secondary)
                TextField(edit.placeholder.isEmpty ? "Escribe aquí" : edit.placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 20))
                    .focused($focused)
                    .submitLabel(.done)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.words)
                    .onSubmit {
                        onCommit(limited(text))
                    }
                Button("Cancelar") {
                    HapticsManager.shared.buttonPress()
                    onCancel()
                }
                .buttonStyle(.bordered)
                Button("Aceptar") {
                    HapticsManager.shared.buttonPress()
                    onCommit(limited(text))
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
        .onAppear {
            focused = true
        }
    }

    private func limited(_ value: String) -> String {
        edit.maxChars > 0 ? String(value.prefix(edit.maxChars)) : value
    }
}
