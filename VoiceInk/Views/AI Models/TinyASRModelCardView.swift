import SwiftUI

struct TinyASRModelCardView: View {
    let model: TinyASRModel
    @ObservedObject var manager: TranscriptionModelManager
    @State private var pendingDeletion: TinyASRPack?

    private static let sortedPacks = TinyASRPack.languages.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

    var body: some View {
        let current = manager.currentTranscriptionModel?.name == model.name
        let installed = model.installed
        let remaining = Self.sortedPacks.filter { !installed.contains($0) }
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.displayName).font(.system(size: 13, weight: .semibold))
                Text(model.description).foregroundStyle(.secondary)
                if let pack = manager.tinyASRDownload {
                    HStack {
                        ProgressView().controlSize(.mini)
                        Text(pack.title)
                        Button("Cancel") { manager.cancelTinyASRDownload() }
                    }
                } else {
                    HStack {
                        if !remaining.isEmpty {
                            Menu("Download") {
                                ForEach(remaining, id: \.file) { pack in
                                    Button("\(pack.title) · \(size([pack], installed: installed))") {
                                        manager.downloadTinyASR([pack], for: model)
                                    }
                                }
                                Divider()
                                Button("Download all · \(size(remaining, installed: installed))") {
                                    manager.downloadTinyASR(remaining, for: model)
                                }
                            }
                            .fixedSize()
                        }
                        if !installed.isEmpty {
                            Menu("Installed: \(installed.count)") {
                                ForEach(installed, id: \.file) { pack in
                                    Button(role: .destructive) { pendingDeletion = pack } label: {
                                        Label(pack.title, systemImage: "trash")
                                    }
                                }
                            }
                            .fixedSize()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if current {
                Text("Default Model").foregroundStyle(.secondary)
            } else if !installed.isEmpty {
                Button("Set as Default") { manager.setDefaultTranscriptionModel(model) }
            }
        }
        .controlSize(.small)
        .font(.caption)
        .padding(16)
        .background(CardBackground(isSelected: current, useAccentGradientWhenSelected: current))
        .alert("Delete language pack?", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { pack in
            Button("Delete", role: .destructive) {
                do {
                    try model.delete(pack)
                } catch {
                    NotificationManager.shared.showNotification(title: "TinyASR: \(error.localizedDescription)", type: .error)
                }
                if model.installed.isEmpty { manager.handleModelDeleted(model.name) }
                else { manager.refreshAllAvailableModels() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pack in Text(pack.title) }
    }

    private func size(_ packs: [TinyASRPack], installed: [TinyASRPack]) -> String {
        let files = installed.isEmpty ? packs + TinyASRPack.helpers : packs
        return ByteCountFormatter.string(fromByteCount: Int64(files.map(\.bytes).reduce(0, +)), countStyle: .file)
    }
}
