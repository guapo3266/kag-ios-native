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
    @Environment(\.dynamicTypeSize) private var typeSize

    private var prompt: String { edit.placeholder.isEmpty ? "Escribe aquí" : edit.placeholder }

    init(edit: EditState, onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.edit = edit
        self.onCommit = onCommit
        self.onCancel = onCancel
        _text = State(initialValue: edit.value)
    }

    var body: some View {
        GeometryReader { proxy in
            // Only the scrim extends under the keyboard. Keep the same focused field
            // when rotating or switching between software and hardware keyboards.
            let compact = proxy.size.width < 540 || typeSize >= .xxLarge
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .onTapGesture { onCommit(limited(text)) }
                    .accessibilityHidden(true)
                HStack(spacing: 8) {
                    TextField(prompt, text: $text)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .foregroundStyle(.white)
                        .tint(GameTheme.accent)
                        .focused($focused)
                        .submitLabel(.done)
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.words)
                        .onSubmit { onCommit(limited(text)) }
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(GameTheme.control, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(GameTheme.accent.opacity(0.6), lineWidth: 1))
                        .contentShape(Rectangle())
                        .onTapGesture { focused = true }
                        .accessibilityLabel(Text(prompt))
                    actionButton("Cancelar", icon: "xmark", compact: compact, primary: false, action: onCancel)
                    actionButton("Aceptar", icon: "checkmark", compact: compact, primary: true) {
                        onCommit(limited(text))
                    }
                }
                .padding(8)
                .frame(maxWidth: 760)
                .background(GameTheme.panel, in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
        }
        .onAppear { focused = true }
    }

    private func actionButton(_ title: String, icon: String, compact: Bool, primary: Bool,
                              action: @escaping () -> Void) -> some View {
        Button {
            HapticsManager.shared.buttonPress()
            action()
        } label: {
            Group {
                if compact {
                    Image(systemName: icon).font(.system(size: 18, weight: .semibold))
                } else {
                    Text(title).font(.headline).padding(.horizontal, 14)
                }
            }
            .frame(minWidth: 46, minHeight: 46)
            .foregroundStyle(primary ? GameTheme.ink : Color.white)
            .background(primary ? GameTheme.accent : GameTheme.control, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(GameButtonStyle())
        .fixedSize()
        .accessibilityLabel(Text(title))
    }

    private func limited(_ value: String) -> String {
        edit.maxChars > 0 ? String(value.prefix(edit.maxChars)) : value
    }
}
