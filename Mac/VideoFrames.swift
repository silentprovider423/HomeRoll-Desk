import AppKit
import AVFoundation
import SwiftUI

/// Angehaltenes Video: genaue Stelle mit Hundertstelsekunden, Bild für Bild, Bild als Foto sichern (HomeRoll #74).
struct VideoFrameBar: View {
    let asset: Asset
    let player: AVPlayer
    @Bindable var lib: Library
    @State private var time = 0.0
    @State private var paused = false
    @State private var saving = false

    var body: some View {
        // die Zeit auch beim Ziehen am Regler des Players mitführen (dessen eigene Anzeige kennt nur Sekunden)
        HStack(spacing: 10) {
            Button { VideoFrames.step(player, -1) } label: { Image(systemName: "backward.frame.fill") }.help("Previous Frame (,)")
            Text(Fmt.precise(time)).monospacedDigit().frame(minWidth: 62)
            Button { VideoFrames.step(player, 1) } label: { Image(systemName: "forward.frame.fill") }.help("Next Frame (⇧,)")
            Divider().frame(height: 16)
            Button { save() } label: { Image(systemName: "photo.badge.plus") }
                .help("Save Video Frame as Photo").disabled(saving || !AccountStore.shared.canWrite)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .opacity(paused ? 1 : 0).allowsHitTesting(paused)
        .animation(.easeOut(duration: 0.15), value: paused)
        .task(id: ObjectIdentifier(player)) {
            while !Task.isCancelled {
                let t = player.currentTime().seconds
                if t.isFinite, t != time { time = t }
                let p = player.timeControlStatus == .paused
                if p != paused { paused = p }
                try? await Task.sleep(for: .milliseconds(paused ? 40 : 200))
            }
        }
    }

    private func save() {
        saving = true
        let t = player.currentTime().seconds
        Task { await VideoFrames.saveAsPhoto(asset, at: t, lib: lib); saving = false }
    }
}

@MainActor
enum VideoFrames {
    static func step(_ p: AVPlayer, _ n: Int) {
        p.pause()
        guard let item = p.currentItem else { return }
        let from = p.currentTime().seconds
        // über die Bildrate statt `step(byCount:)`: das sprang direkt nach dem Anhalten eine Viertelsekunde weit
        Task {
            let fps = Double((try? await item.asset.loadTracks(withMediaType: .video).first?.load(.nominalFrameRate)) ?? 0)
            let end = item.duration.seconds
            let to = from + Double(n) / (fps > 0 ? fps : 30)
            await p.seek(to: CMTime(seconds: max(0, end.isFinite ? min(end, to) : to), preferredTimescale: 6000),
                         toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    /// Bild des Originalvideos an dieser Stelle als Foto sichern (Datum und Ort vom Video) – wie auf dem iPhone.
    static func saveAsPhoto(_ a: Asset, at seconds: Double, lib: Library) async {
        let api = ImmichClient.shared
        guard let url = api.originalURL(a.id, edited: true) else { return }
        lib.status = "Saving video frame…"
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("frame-\(UUID().uuidString).mov")
            try await api.data(url).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
            let cg = try await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            guard let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.95])
            else { throw APIError.badURL }
            let dto = try await api.asset(a.id)
            let base = ((dto.originalFileName ?? "VIDEO") as NSString).deletingPathExtension
            let id = try await api.upload(jpeg, filename: base + "_bild.jpg", created: dto.fileCreatedAt)
            try await api.keepHidden(id, like: a)
            if let lat = dto.exifInfo?.latitude, let lon = dto.exifInfo?.longitude {
                try? await api.update([id], ["latitude": lat, "longitude": lon])
            }
            lib.status = "Video frame saved as photo"
        } catch {
            lib.status = nil
            lib.error = "The video frame couldn’t be saved: \(error.localizedDescription)"
        }
    }
}
