import KAGCore
import SwiftUI
import UIKit

/// Native modal for `[dialog]` (alert / confirm) styled by `[dialog_opt]`
/// (`graphic`, `okimg`, `cancelimg`, `title_color`, `text_color`, `button_color`).
struct DialogOverlayView: View {
    let presentation: DialogPresentation
    let assets: AssetProvider
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    private var style: DialogStyle { presentation.request.style }
    private var request: DialogRequest { presentation.request }

    private func image(_ key: String) -> UIImage? {
        guard !key.isEmpty, let data = assets.data(for: key) else { return nil }
        return UIImage(data: data)
    }

    private func color(_ raw: String, fallback: Color) -> Color {
        guard let parsed = KAGColor.parse(raw) else { return fallback }
        return Color(parsed.uiColor)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
                .onTapGesture {}
                .accessibilityHidden(true)
            // Leave actions in reach when the script supplies several paragraphs.
            // Very large accessibility labels can also scroll with the message.
            let buttons = actions
            ViewThatFits(in: .vertical) {
                VStack(spacing: 18) {
                    message
                    buttons
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 16) {
                    ScrollView { message }.frame(minHeight: 80)
                    buttons
                }
                ScrollView {
                    VStack(spacing: 18) {
                        message
                        buttons
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 520)
            .background(dialogBackground)
            .shadow(color: .black.opacity(0.4), radius: 18, y: 6)
            .padding(12)
            .accessibilityAction(.escape) {
                if request.type == "confirm" { onCancel() } else { onConfirm() }
            }
            .id(presentation.id)
        }
    }

    private var message: some View {
        VStack(spacing: 10) {
            if !request.title.isEmpty {
                Text(request.title)
                    .font(.title3.bold())
                    .foregroundStyle(color(style.titleColor, fallback: .white))
                    .accessibilityAddTraits(.isHeader)
            }
            Text(request.text)
                .font(.body)
                .foregroundStyle(color(style.textColor, fallback: .white))
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            if request.type == "confirm" {
                dialogButton(request.cancelLabel.isEmpty ? "Cancelar" : request.cancelLabel,
                             imageKey: style.cancelImage, primary: false, action: onCancel)
            }
            dialogButton(request.okLabel.isEmpty ? "Aceptar" : request.okLabel,
                         imageKey: style.okImage, primary: true, action: onConfirm)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var dialogBackground: some View {
        if let frame = image(style.graphic) {
            Image(uiImage: frame)
                .resizable()
        } else {
            RoundedRectangle(cornerRadius: 16)
                .fill(GameTheme.panel)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.13), lineWidth: 1))
        }
    }

    private func dialogButton(_ title: String, imageKey: String, primary: Bool, action: @escaping () -> Void) -> some View {
        let artwork = image(imageKey)
        let useAccent = primary && artwork == nil && style.buttonColor.isEmpty
        return Button(action: action) {
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
                .foregroundStyle(color(style.buttonColor, fallback: useAccent ? GameTheme.ink : .white))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: artwork == nil ? .infinity : 180, minHeight: artwork == nil ? 48 : 52)
                .background {
                    if let artwork = artwork {
                        Image(uiImage: artwork).resizable()
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(useAccent ? GameTheme.accent : GameTheme.control)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(GameButtonStyle())
    }
}
