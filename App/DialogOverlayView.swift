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

    private var style: DialogStyle { presentation.request.style }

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
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture {}
            VStack(spacing: 22) {
                if !presentation.request.title.isEmpty {
                    Text(presentation.request.title)
                        .font(.title3.bold())
                        .foregroundColor(color(style.titleColor, fallback: .white))
                }
                Text(presentation.request.text)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .foregroundColor(color(style.textColor, fallback: .white))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 18) {
                    if presentation.request.type == "confirm" {
                        dialogButton(presentation.request.cancelLabel.isEmpty ? "Cancelar" : presentation.request.cancelLabel,
                                     imageKey: style.cancelImage, primary: false, action: onCancel)
                    }
                    dialogButton(presentation.request.okLabel.isEmpty ? "OK" : presentation.request.okLabel,
                                 imageKey: style.okImage, primary: true, action: onConfirm)
                }
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 28)
            .frame(maxWidth: 560)
            .background(dialogBackground)
            .shadow(color: .black.opacity(0.4), radius: 18, y: 6)
        }
    }

    @ViewBuilder
    private var dialogBackground: some View {
        if let frame = image(style.graphic) {
            Image(uiImage: frame)
                .resizable()
        } else {
            RoundedRectangle(cornerRadius: 18)
                .fill(Color(white: 0.12).opacity(0.95))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.25), lineWidth: 1))
        }
    }

    private func dialogButton(_ title: String, imageKey: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                if let background = image(imageKey) {
                    Image(uiImage: background)
                        .resizable()
                        .frame(width: 180, height: 52)
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(primary ? Color.accentColor : Color.white.opacity(0.15))
                        .frame(width: 180, height: 52)
                }
                Text(title)
                    .font(.headline)
                    .foregroundColor(color(style.buttonColor, fallback: .white))
            }
        }
        .buttonStyle(.plain)
    }
}
