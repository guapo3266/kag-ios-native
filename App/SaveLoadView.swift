import KAGCore
import SwiftUI
import UIKit

/// The page strip and slot actions stay inside the device's safe area.
/// The game chooses the number of slots, including partial pages.
struct SaveLoadView: View {
    @ObservedObject var session: GameSession
    let mode: SaveLoadMode
    let onClose: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var page = 0
    @State private var pending: Confirmation?

    private enum Confirmation {
        case overwrite(Int)
        case delete(Int)
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 660 && typeSize <= .xLarge
            let column = GridItem(.flexible(minimum: 0), spacing: 10)
            VStack(spacing: 8) {
                header(wide: wide)
                if session.saveStore == nil {
                    Text("No se pudo abrir el almacenamiento de partidas.")
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: column, count: wide ? 2 : 1), spacing: 10) {
                            ForEach(session.slots(page: page)) { slot in
                                slotCard(slot)
                            }
                        }
                        .padding(.bottom, 12)
                    }
                    .id(page) // Each page opens at its first slot.
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .frame(maxWidth: 1120)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .foregroundColor(.white)
        .background(GameTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .overlay(alignment: .bottom) {
            // The game's own toast is behind this full-screen cover.
            if let toast = session.toast {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            page = min(max(0, session.initialPage(for: mode)), max(0, session.pageCount - 1))
        }
        .alert(confirmationTitle, isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        ), presenting: pending) { action in
            switch action {
            case .overwrite(let index):
                Button("Sobrescribir", role: .destructive) { session.save(slot: index) }
            case .delete(let index):
                Button("Eliminar", role: .destructive) { session.delete(slot: index) }
            }
            Button("Cancelar", role: .cancel) {}
        } message: { action in
            switch action {
            case .overwrite(let index):
                Text("Se reemplazará la partida de la ranura \(index + 1).")
            case .delete(let index):
                Text("La partida de la ranura \(index + 1) se eliminará de forma permanente.")
            }
        }
    }

    private var confirmationTitle: String {
        if case .delete = pending { return "¿Eliminar la partida?" }
        return "¿Sobrescribir la partida?"
    }

    private func header(wide: Bool) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                Text(mode == .save ? "Guardar partida" : "Cargar partida")
                    .font(.title3.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .layoutPriority(1)
                    .accessibilityAddTraits(.isHeader)
                if wide {
                    pageSelector
                } else {
                    Spacer(minLength: 0)
                }
                Button {
                    HapticsManager.shared.buttonPress()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(GameTheme.control, in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(GameButtonStyle())
                .accessibilityLabel("Cerrar")
            }
            if !wide { pageSelector }
        }
    }

    private var pageSelector: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(0..<session.pageCount, id: \.self) { index in
                        Button {
                            guard index != page else { return }
                            page = index
                            session.rememberPage(index, mode: mode)
                            HapticsManager.shared.gestureToggle()
                        } label: {
                            Text("\(index + 1)")
                                .font(.headline.monospacedDigit())
                                .padding(.horizontal, 5)
                                .frame(minWidth: 44, minHeight: 44)
                                .foregroundColor(page == index ? GameTheme.ink : .white)
                                .background(page == index ? GameTheme.accent : GameTheme.control,
                                            in: RoundedRectangle(cornerRadius: 12))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(GameButtonStyle())
                        .accessibilityLabel("Página \(index + 1) de \(session.pageCount)")
                        .accessibilityAddTraits(page == index ? .isSelected : [])
                        .id(index)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { proxy.scrollTo(page, anchor: .center) }
            .onChange(of: page) { proxy.scrollTo($0, anchor: .center) }
        }
    }

    private func slotCard(_ slot: SaveSlotMetadata) -> some View {
        let isLatest = !slot.isEmpty && session.isNewest(slot.index)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return HStack(spacing: 0) {
            // Sibling buttons prevent a lock or delete tap from also activating the slot.
            Button {
                activate(slot)
            } label: {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                                         : AnyLayout(HStackLayout(spacing: 10))
                layout {
                    SlotThumbnail(session: session, slot: slot)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(String(format: "N.º %03d", slot.index + 1))
                                .font(.subheadline.bold().monospacedDigit())
                            if isLatest {
                                Text("Nuevo")
                                    .font(.caption2.bold())
                                    .foregroundColor(GameTheme.ink)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(GameTheme.accent, in: Capsule())
                            }
                        }
                        if !slot.isEmpty {
                            Text(slot.dateString)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white.opacity(0.72))
                        }
                        Text(slot.isEmpty ? "Vacía" : slot.title)
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(slot.isEmpty ? 0.65 : 1))
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(GameButtonStyle())
            .accessibilityHint(mode == .save ? "Guardar en esta ranura" : "Cargar esta partida")
            .disabled(mode == .load && slot.isEmpty)
            if !slot.isEmpty {
                VStack(spacing: 4) {
                    Button {
                        session.toggleLock(slot: slot.index)
                    } label: {
                        Image(systemName: slot.locked ? "lock.fill" : "lock.open")
                            .foregroundColor(slot.locked ? GameTheme.accent : .white.opacity(0.82))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(slot.locked ? "Desbloquear ranura \(slot.index + 1)" : "Bloquear ranura \(slot.index + 1)")
                    Button {
                        pending = .delete(slot.index)
                    } label: {
                        Image(systemName: "trash")
                            .foregroundColor(slot.locked ? .white.opacity(0.30) : Color(red: 1, green: 0.56, blue: 0.56))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Eliminar partida de la ranura \(slot.index + 1)")
                    .disabled(slot.locked)
                }
                .font(.system(size: 17, weight: .medium))
                .buttonStyle(GameButtonStyle())
                .background(Color.white.opacity(0.04))
            }
        }
        .background(GameTheme.panel)
        .clipShape(shape)
        .overlay(shape.strokeBorder(isLatest ? GameTheme.accent.opacity(0.6) : .white.opacity(0.10), lineWidth: 1))
    }

    private func activate(_ slot: SaveSlotMetadata) {
        switch mode {
        case .save:
            if slot.locked {
                HapticsManager.shared.refused()
                session.showToast("La ranura está bloqueada")
            } else if !slot.isEmpty {
                pending = .overwrite(slot.index)
            } else {
                session.save(slot: slot.index)
            }
        case .load:
            if !slot.isEmpty { session.load(slot: slot.index) }
        }
    }
}

/// Keep each visible preview across lock changes, alerts and toast updates.
private struct SlotThumbnail: View {
    let session: GameSession
    let slot: SaveSlotMetadata
    @State private var image: UIImage?

    var body: some View {
        Group {
            if slot.hasThumbnail, let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.055)
                    Image(systemName: slot.isEmpty ? "square.dashed" : "photo")
                        .font(.system(size: 20))
                        .foregroundColor(.white.opacity(0.55))
                }
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
        .task(id: slot.date) {
            image = slot.hasThumbnail ? session.thumbnail(slot: slot.index) : nil
        }
    }
}
