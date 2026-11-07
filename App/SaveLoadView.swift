import KAGCore
import SwiftUI

/// `saveload_ex` parity: 100 slots (10 pages x 10), lock / unlock, delete with confirmation,
/// scene thumbnail, timestamp and `NEW` badge on the most recent save.
struct SaveLoadView: View {
    @ObservedObject var session: GameSession
    let mode: SaveLoadMode
    let onClose: () -> Void

    @State private var page = 0
    @State private var pendingOverwrite: SaveSlotMetadata?
    @State private var pendingDelete: SaveSlotMetadata?

    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.08), Color(white: 0.16)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 12) {
                header
                pageSelector
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(session.slots(page: page)) { slot in
                            slotCard(slot)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
            .padding(.top, 16)
        }
        .onAppear {
            page = min(max(0, session.initialPage(for: mode)), max(0, session.pageCount - 1))
        }
        .alert("¿Sobrescribir la partida?", isPresented: Binding(get: { pendingOverwrite != nil }, set: { if !$0 { pendingOverwrite = nil } })) {
            Button("Sobrescribir", role: .destructive) {
                if let slot = pendingOverwrite {
                    session.save(slot: slot.index)
                }
                pendingOverwrite = nil
            }
            Button("Cancelar", role: .cancel) {
                pendingOverwrite = nil
            }
        } message: {
            Text("La ranura \((pendingOverwrite?.index ?? 0) + 1) ya contiene una partida.")
        }
        .alert("¿Eliminar la partida?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Eliminar", role: .destructive) {
                if let slot = pendingDelete {
                    session.delete(slot: slot.index)
                }
                pendingDelete = nil
            }
            Button("Cancelar", role: .cancel) {
                pendingDelete = nil
            }
        } message: {
            Text("La partida No.\((pendingDelete?.index ?? 0) + 1) se eliminará de forma permanente.")
        }
    }

    private var header: some View {
        HStack {
            Text(mode == .save ? "Guardar partida" : "Cargar partida")
                .font(.title2.bold())
                .foregroundColor(.white)
            Spacer()
            Button {
                HapticsManager.shared.buttonPress()
                onClose()
            } label: {
                Label("Volver", systemImage: "xmark.circle.fill")
                    .font(.headline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
        }
        .padding(.horizontal, 20)
    }

    private var pageSelector: some View {
        HStack(spacing: 8) {
            ForEach(0..<session.pageCount, id: \.self) { index in
                Button {
                    page = index
                    session.rememberPage(index, mode: mode)
                    HapticsManager.shared.gestureToggle()
                } label: {
                    Text("\(index + 1)")
                        .font(.headline.monospacedDigit())
                        .frame(width: 40, height: 34)
                        .foregroundColor(page == index ? .black : .white)
                        .background(page == index ? Color.white : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private func slotCard(_ slot: SaveSlotMetadata) -> some View {
        HStack(alignment: .top, spacing: 12) {
                ZStack(alignment: .topLeading) {
                    Group {
                        if let image = session.thumbnail(slot: slot.index) {
                            Image(uiImage: image)
                                .resizable()
                                .aspectRatio(16.0 / 9.0, contentMode: .fill)
                        } else {
                            ZStack {
                                Color.white.opacity(0.06)
                                Image(systemName: slot.isEmpty ? "square.dashed" : "photo")
                                    .foregroundColor(.white.opacity(0.4))
                            }
                        }
                    }
                    .frame(width: 160, height: 90)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    if session.isNewest(slot.index) && !slot.isEmpty {
                        Text("NEW")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.pink, in: Capsule())
                            .foregroundColor(.white)
                            .padding(4)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(format: "No.%03d", slot.index + 1))
                            .font(.headline.monospacedDigit())
                            .foregroundColor(.white)
                        Spacer()
                        if !slot.isEmpty {
                            Button {
                                session.toggleLock(slot: slot.index)
                            } label: {
                                Image(systemName: slot.locked ? "lock.fill" : "lock.open")
                                    .foregroundColor(slot.locked ? .yellow : .white.opacity(0.7))
                                    .frame(width: 32, height: 28)
                            }
                            .buttonStyle(.plain)
                            Button {
                                if slot.locked {
                                    HapticsManager.shared.refused()
                                } else {
                                    pendingDelete = slot
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(slot.locked ? .white.opacity(0.25) : .red.opacity(0.85))
                                    .frame(width: 32, height: 28)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text(slot.isEmpty ? "— Vacío —" : slot.dateString)
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.white.opacity(0.7))
                    Text(slot.isEmpty ? "" : slot.title)
                        .font(.callout)
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(slot.locked ? 0.5 : 0.15), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .onTapGesture {
                activate(slot)
            }
    }

    private func activate(_ slot: SaveSlotMetadata) {
        switch mode {
        case .save:
            if slot.locked {
                HapticsManager.shared.refused()
                session.showToast("La ranura está bloqueada")
            } else if !slot.isEmpty {
                pendingOverwrite = slot
            } else {
                session.save(slot: slot.index)
            }
        case .load:
            if slot.isEmpty {
                HapticsManager.shared.refused()
            } else {
                session.load(slot: slot.index)
            }
        }
    }
}
