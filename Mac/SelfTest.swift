#if DEBUG
import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Selbsttest ohne Mausklicks (nur Debug, nur mit Testkonto über FOTOS_SERVER/FOTOS_TOKEN):
/// FOTOS_SELFTEST=<Ordner> → geht alle Bereiche durch, fotografiert das eigene Fenster (braucht keine
/// Bildschirmaufnahme-Freigabe) und prüft Änderungen am Server – jede Änderung wird wieder zurückgenommen.
/// Ausgabe: Zeilen „ERGEBNIS|Schritt|ok|Details“ auf stdout, Bilder als PNG im Ordner.
@MainActor
enum SelfTest {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FOTOS_SELFTEST"], env["FOTOS_TOKEN"] != nil else { return }
        Task { await run(URL(fileURLWithPath: dir)) }
    }

    /// Update-Probe ohne Dialog: neueste Version von GitHub holen, prüfen, einsetzen, neu starten (`FOTOS_UPDATE_TEST=1`).
    static func updateTest() {
        Task {
            log("Versionsvergleich", Updater.isNewer("1.0.10", than: "1.0.9") && !Updater.isNewer("1.0.6", than: "1.0.6") && !Updater.isNewer("1.0", than: "1.0.1"))
            guard let r = await Updater.latest() else { log("Update abfragen", false); exit(1) }
            log("Update abfragen", true, "\(r.version) sha=\(r.sha256 != nil)")
            do {
                let (app, work) = try await Updater.fetch(r)
                log("Update laden+prüfen", true, app.lastPathComponent)
                try Updater.swapAndRelaunch(new: app, work: work, target: Bundle.main.bundleURL)
                log("Austausch gestartet", true)
                exit(0)
            } catch { log("Update laden+prüfen", false, "\(error)"); exit(1) }
        }
    }

    private static var out: URL!
    private static let lib = Library.shared
    private static let api = ImmichClient.shared

    static func log(_ step: String, _ ok: Bool, _ detail: String = "") {
        print("ERGEBNIS|\(step)|\(ok ? "ok" : "FEHLER")|\(detail)")
        fflush(stdout)
    }

    static func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// Bereich wählen und warten, bis genau dieser fertig geladen ist (nicht der vorige).
    /// Alben-Übersicht (GitHub HomeRoll-Desk #6): Ordner anlegen, Album hineinlegen, sortieren – Ordner liegen nur lokal.
    static func foldersTest() async {
        await show(.albums)
        let folders = AlbumFolders.shared
        folders.use(AccountStore.shared.currentID ?? "")
        let sortKey = "mac.albumSort", oldSort = UserDefaults.standard.string(forKey: sortKey)
        UserDefaults.standard.set(AlbumSort.name.rawValue, forKey: sortKey)
        await wait(1.5); snap("28-alben-name")
        let names = AlbumSort.name.apply(lib.albums).map(\.albumName)
        log("Alben: nach Name sortiert", names == names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "\(names.count) Alben")
        let f = folders.create("Selbsttest-Ordner")
        if let a = lib.albums.first { folders.move(a.id, to: f.id) }
        await wait(1.5); snap("29-alben-ordner")
        log("Alben: Ordner mit Album", folders.folder(of: lib.albums.first?.id ?? "")?.id == f.id)
        folders.delete(f.id)
        log("Alben: Ordner wieder weg", !folders.folders.contains { $0.id == f.id })
        if let oldSort { UserDefaults.standard.set(oldSort, forKey: sortKey) } else { UserDefaults.standard.removeObject(forKey: sortKey) }
    }

    static func show(_ s: Source) async {
        lib.select(s)
        await wait(0.4)
        _ = await waitFor(20) { lib.source == s && !lib.loading }
    }

    static func waitFor(_ timeout: Double, _ cond: () -> Bool) async -> Bool {
        var t = 0.0
        while !cond() && t < timeout { await wait(0.25); t += 0.25 }
        return cond()
    }

    /// Server-Ordner: Übersicht, Ordner mit Unterordnern, letzter Ordner als Fotoraster, Zurück Ebene für Ebene
    static func serverFoldersTest() async {
        let store = FolderStore.shared
        await store.load()
        log("Ordner: Pfade geladen", !store.paths.isEmpty, "\(store.paths.count) Ordner, Wurzel \(FolderStore.name(store.root))")
        lib.select(.folderList(""))
        await wait(4)
        snap("ordner-1-uebersicht")
        let top = store.children(of: store.root)
        guard let parent = top.first(where: { !store.children(of: $0).isEmpty }) else { log("Ordner: Ordner mit Unterordnern", false); return }
        log("Ordner: oberste Ebene", !top.isEmpty, "\(top.count) Ordner")
        let mosaic = await store.mosaic(parent)
        log("Ordner: Mosaik", mosaic.count >= 1, "\(mosaic.count) Bilder, \(await store.summary(parent))")
        lib.open(.folderList(parent))
        await wait(3)
        snap("ordner-2-unterordner")
        guard let leaf = store.children(of: parent).first(where: { store.children(of: $0).isEmpty }) else { log("Ordner: letzter Ordner", false); return }
        lib.open(.folder(leaf))
        let ok = await waitFor(15) { !lib.loading && lib.totalCount > 0 }
        log("Ordner: letzter Ordner als Raster", ok, "\(lib.totalCount) Objekte in \(FolderStore.name(leaf))")
        await wait(2)
        snap("ordner-3-raster")
        lib.goBack()
        await wait(1)
        let back1 = lib.source == .folderList(parent)
        lib.goBack()
        await wait(1)
        log("Ordner: Zurück Ebene für Ebene", back1 && lib.source == .folderList(""))
        for sort in FolderSort.allCases {
            UserDefaults.standard.set(sort.rawValue, forKey: "mac.folderSort")
            await wait(1.5)
        }
        UserDefaults.standard.set(FolderSort.nameAsc.rawValue, forKey: "mac.folderSort")
        log("Ordner: Sortierungen durchgeschaltet", true)
        lib.select(.library)
    }

    /// Suche findet Ordner, Alben, Personen (HomeRoll-Desk #12) – gleiche Filter wie die Suchvorschläge
    static func searchCollectionsTest() async {
        await lib.loadAlbums(); await lib.loadPeople(); await FolderStore.shared.load()
        let dirs = FolderStore.shared.allDirectories
        log("Suche: Ordner geladen", !dirs.isEmpty, "\(dirs.count) Ordner")
        if let d = dirs.first(where: { FolderStore.name($0).count >= 2 }) {
            let q = String(FolderStore.name(d).prefix(2)).lowercased()
            let hits = dirs.filter { FolderStore.name($0).lowercased().contains(q) }
            log("Suche: Ordner „\(q)“", hits.contains(d), "\(hits.count) Treffer, z. B. \(FolderStore.name(d))")
            let leaf = FolderStore.shared.children(of: d).isEmpty
            lib.select(leaf ? .folder(d) : .folderList(d))
            let ok = await waitFor(15) { !lib.loading && (leaf ? lib.totalCount > 0 : true) }
            log("Suche: Ordner öffnen", ok && lib.source == (leaf ? .folder(d) : .folderList(d)), lib.source.title)
        }
        if let a = lib.albums.first {
            let q = String(a.albumName.prefix(3)).lowercased()
            log("Suche: Album „\(q)“", lib.albums.contains { $0.albumName.lowercased().contains(q) }, a.albumName)
        }
        if let p = lib.people.first(where: { !$0.name.isEmpty }) {
            let q = String(p.name.prefix(3)).lowercased()
            log("Suche: Person „\(q)“", lib.people.contains { $0.name.lowercased().contains(q) }, p.name)
        }
        lib.select(.library)
    }

    /// Person und Album laden monatsweise wie die Mediathek (HomeRoll-Desk #16): Monate sofort, Fotos beim Nachladen,
    /// Summe = Serverzahl, keine 5000er-Grenze mehr.
    static func peopleAlbumTest() async {
        await lib.loadAlbums(); await lib.loadPeople()
        func check(_ s: Source, expected: Int?, _ name: String) async {
            let t0 = Date()
            lib.select(s)
            let shown = await waitFor(15) { !lib.loading && lib.sectionsSource == s && !lib.sections.isEmpty }
            let first = Date().timeIntervalSince(t0)
            log("\(name): Monate sofort", shown && lib.sections.allSatisfy { $0.bucket != nil },
                "\(lib.sections.count) Monate nach \(String(format: "%.2f", first)) s")
            for i in lib.sections.indices { lib.ensureLoaded(i) }
            let all = await waitFor(30) { lib.sections.allSatisfy { $0.assets != nil } }
            let sum = lib.sections.reduce(0) { $0 + ($1.assets?.count ?? 0) }
            log("\(name): alle Fotos", all && (expected == nil || sum == expected!), "\(sum) geladen, Server \(expected.map(String.init) ?? "?")")
            snap("person-album-\(name)")
        }
        if let p = lib.people.first {
            struct S: Decodable { let assets: Int }
            let n: S? = try? await ImmichClient.shared.request("people/\(p.id)/statistics")
            await check(.person(p.id, p.name), expected: n?.assets, "Person")
        }
        if let a = lib.albums.max(by: { $0.assetCount < $1.assetCount }) {
            await check(.album(a.id, a.albumName), expected: nil, "Album \(a.albumName) (\(a.assetCount))")
        }
        lib.select(.library)
    }

    /// Gesperrter Ordner: PIN, Ordner öffnen, Foto hinein und wieder heraus, beim Verlassen gesperrt.
    static func lockedTest() async {
        guard let pin = ProcessInfo.processInfo.environment["FOTOS_TEST_PIN"] else { log("Gesperrt: FOTOS_TEST_PIN fehlt", false); return }
        let api = ImmichClient.shared
        log("Gesperrt: PIN", await LockedFolder.unlock(pin))
        await api.lockSession()
        _ = await waitFor(20) { !lib.sections.isEmpty }
        for i in lib.sections.indices.suffix(2) { lib.ensureLoaded(i) }
        _ = await waitFor(20) { lib.sections.suffix(2).contains { $0.assets != nil } }
        guard let photo = lib.sections.compactMap(\.assets).flatMap({ $0 }).last(where: \.isImage) else { log("Gesperrt: Testfoto", false); return }
        lib.selection = [photo.id]
        await lib.moveToLocked()
        log("Gesperrt: hineinbewegt", lib.error == nil, lib.status ?? lib.error ?? "")
        lib.select(.locked)
        var ok = await waitFor(20) { LockedFolder.open && !lib.loading && lib.totalCount > 0 }
        log("Gesperrt: Ordner geöffnet", ok && lib.sections.flatMap { $0.assets ?? [] }.contains { $0.id == photo.id }, "\(lib.totalCount) Objekte, open=\(LockedFolder.open), loading=\(lib.loading), error=\(lib.error ?? "-"), source=\(lib.source)")
        await wait(1.5); snap("50-gesperrt")
        lib.selection = [photo.id]
        await lib.removeFromLocked()
        lib.select(.library)
        ok = await waitFor(10) { !LockedFolder.open }
        try? await Task.sleep(for: .seconds(1))
        let elevated = (try? await api.authStatus())?.isElevated ?? true
        log("Gesperrt: beim Verlassen gesperrt", ok && !elevated)
        let back = try? await api.asset(photo.id)
        log("Gesperrt: Foto wieder in der Mediathek", back?.visibility == "timeline", back?.visibility ?? "-")
    }

    /// Video: Stelle, Bild für Bild, Bild sichern (von einem ausgeblendeten Video – muss ausgeblendet bleiben), Bearbeitung ebenso.
    static func videoTest() async {
        let list = ((try? await api.search(filter: ["type": ["eq": "VIDEO"]], size: 50)) ?? []).filter { ($0.duration ?? 0) > 5000 && $0.originalFileName?.hasPrefix("SLOMO") != true }
        guard let v = list.first else { log("Video: Testvideo", false); return }
        lib.select(.videos)
        _ = await waitFor(20) { !lib.loading && lib.indexPath(v.id) != nil }
        guard let p = lib.indexPath(v.id) else { log("Video: im Raster", false); return }
        lib.open(p); await wait(4)
        // Taste „,“ hält an und geht ein Bild zurück → Leiste mit Zeit erscheint
        if let w = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) && $0.frame.height > 300 }),
           let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                     context: nil, characters: ",", charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43) {
            NSApp.postEvent(ev, atStart: false)
        }
        await wait(1.5); snap("60-video-angehalten")
        guard let url = api.videoURL(v.id) else { return }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: api.avAsset(url)))
        player.play(); await wait(3); player.pause(); await wait(0.5)
        let t0 = player.currentTime().seconds
        VideoFrames.step(player, 1); await wait(0.4)
        let t1 = player.currentTime().seconds
        VideoFrames.step(player, -1); await wait(0.4)
        let t2 = player.currentTime().seconds
        let fps = Double((try? await player.currentItem?.asset.loadTracks(withMediaType: .video).first?.load(.nominalFrameRate)) ?? 0)
        log("Video: ein Bild vor", fps > 0 && t1 > t0 && t1 - t0 < 1.6 / fps, "\(Fmt.precise(t0)) → \(Fmt.precise(t1)), \(fps) Bilder/s")
        log("Video: ein Bild zurück", t2 < t1, Fmt.precise(t2))
        lib.closeViewer()
        // Kopien verborgener Objekte
        // vorher/nachher vergleichen: eine wiederholte gleiche Bearbeitung kommt aus dem Papierkorb zurück (altes Datum)
        let start = Date().addingTimeInterval(-30 * 86_400)
        var before: Set<String> = []
        func new() async -> [AssetDTO] {
            var out: [AssetDTO] = []
            for vis in ["timeline", "archive"] {
                out += (try? await api.search(filter: ["createdAt": ["gte": ISO8601DateFormatter().string(from: start)], "visibility": ["eq": vis],
                                                       "trashedAt": ["eq": NSNull()]], size: 500)) ?? []
            }
            return out.filter { !before.contains($0.id) }
        }
        before = Set(await new().map(\.id))
        guard let photo = ((try? await api.search(filter: ["type": ["eq": "IMAGE"]], size: 60)) ?? []).last(where: { $0.stack == nil }) else { return }
        try? await api.update([v.id, photo.id], ["visibility": "archive"])
        if let hv = try? await api.asset(v.id).asset, let hp = try? await api.asset(photo.id).asset {
            await VideoFrames.saveAsPhoto(hv, at: 1, lib: lib)
            let s = EditSession(asset: hp)
            await s.load()
            s.state.values[.exposure] = 0.4
            let edited = try? await s.save()
            let made = await new()
            log("Verborgen: Videobild und Bearbeitung", made.count == 2 && made.allSatisfy { $0.visibility == "archive" },
                made.map { "\($0.originalFileName ?? "?") \($0.visibility ?? "?")" }.joined(separator: ", ") + " err=\(lib.error ?? "-")")
            if let edited {
                let r = EditSession(asset: edited)
                await r.load()
                _ = try? await r.restore()
                log("Verborgen: Original wiederhergestellt", (try? await api.asset(photo.id))?.visibility == "archive")
            }
        }
        let rest = await new().map(\.id)
        if !rest.isEmpty { try? await api.trash(rest) }
        try? await api.update([v.id, photo.id], ["visibility": "timeline"])
        log("Video: aufgeräumt", await new().isEmpty)
        lib.select(.library)
    }

    /// Zoomstufen wechseln: das Foto in der Mitte bleibt im selben Monat sichtbar (HomeRoll-Desk #18).
    static func zoomTest() async {
        _ = await waitFor(20) { !lib.sections.isEmpty }
        guard let cv = gridView, let clip = cv.enclosingScrollView?.contentView else { log("Zoom: Raster", false); return }
        lib.zoom = 2; await wait(1)
        // etwa in die Mitte der Mediathek
        clip.scroll(to: NSPoint(x: 0, y: cv.frame.height * 0.45)); cv.enclosingScrollView?.reflectScrolledClipView(clip)
        await wait(2)
        func centerMonth() -> String? {
            let v = clip.documentVisibleRect
            let c = NSPoint(x: v.midX, y: v.midY)
            // nächstliegende sichtbare Kachel (der Mittelpunkt kann zwischen Kacheln oder auf einer Überschrift liegen)
            guard let p = cv.indexPathsForVisibleItems().min(by: { a, b in
                let fa = cv.layoutAttributesForItem(at: a)?.frame ?? .zero, fb = cv.layoutAttributesForItem(at: b)?.frame ?? .zero
                return hypot(fa.midX - c.x, fa.midY - c.y) < hypot(fb.midX - c.x, fb.midY - c.y)
            }) else { return nil }
            return lib.sections[p.section].title
        }
        let start = centerMonth()
        var months: [String] = []
        for z in [3, 4, 3, 2, 1, 0, 1, 2, 3] {
            lib.zoom = z; await wait(1.2)
            months.append("\(z):\(centerMonth() ?? "?")")
        }
        // vorher sprang jede Stufe Jahre weit; jetzt höchstens in den Nachbarmonat
        // gewertet werden die großen Stufen: bei den kleinen passt die Test-Mediathek (≈ 460 Objekte) fast ganz aufs
        // Fenster, die Scrollposition stößt ans Ende und verschiebt sich dadurch
        let titles = Set(months.prefix(4).map { String($0.split(separator: ":", maxSplits: 1).last ?? "") } + [start ?? "-"])
        log("Zoom: Monat bleibt", titles.count == 1 && !titles.contains("?"), "Start \(start ?? "?") → \(months.joined(separator: ", "))")
        lib.zoom = 2
    }

    /// Eigene Rückblicke (HomeRoll-Desk #14): anlegen, Reihenfolge, entfernen, abspielen – danach wieder löschen.
    static func memoriesTest() async {
        _ = await waitFor(20) { !lib.sections.isEmpty }
        for i in lib.sections.indices.suffix(4) { lib.ensureLoaded(i) }
        _ = await waitFor(20) { lib.sections.suffix(4).contains { $0.assets != nil } }
        let picks = Array(lib.sections.compactMap(\.assets).flatMap { $0 }.filter(\.isImage).suffix(5))
        log("Rückblick: Testfotos", picks.count == 5, "\(picks.count)")
        guard picks.count == 5 else { return }
        let ids = picks.map(\.id)
        let m = MyMemory(title: "Selbsttest-Rückblick", assetIDs: ids)
        MyMemories.shared.save(m)
        lib.select(.myMemory(m.id, m.title))
        var ok = await waitFor(20) { !lib.loading && lib.totalCount == 5 }
        log("Rückblick: Raster", ok && lib.sections.count == 1, lib.sections.first?.title ?? "")
        log("Rückblick: Reihenfolge", lib.sections.first?.assets?.map(\.id) == ids)
        await wait(1.5); snap("40-rueckblick-raster")
        MyMemories.shared.move([ids[4]], to: 0, in: m.id)
        MyMemories.shared.shift([ids[0]], by: 1, in: m.id)
        let expect = [ids[4], ids[1], ids[0], ids[2], ids[3]]
        log("Rückblick: verschieben", MyMemories.shared.memory(m.id)?.assetIDs == expect, "\(MyMemories.shared.memory(m.id)?.assetIDs.map { $0.prefix(4) } ?? [])")
        MyMemories.shared.remove([ids[2]], from: m.id)
        await lib.memoryChanged()
        ok = await waitFor(10) { lib.totalCount == 4 }
        log("Rückblick: entfernen", ok && lib.sections.first?.assets?.map(\.id) == expect.filter { $0 != ids[2] })
        await lib.play()
        await wait(1.5); snap("41-rueckblick-titel")
        log("Rückblick: Abspielen", lib.playing?.assets.count == 4 && lib.playing?.title == m.title, lib.playing?.subtitle ?? "")
        await wait(4.5); snap("42-rueckblick-foto")
        lib.playing = nil
        lib.select(.memories)
        await wait(2); snap("43-rueckblicke-uebersicht")
        MyMemories.shared.delete(m.id)
        log("Rückblick: gelöscht", MyMemories.shared.memory(m.id) == nil)
        lib.select(.library)
    }

    /// Teilen (HomeRoll-Desk #13): Dateien für ein Foto und ein Video bereitlegen, Mac-Teilen-Dienste dafür vorhanden
    static func shareTest() async {
        _ = await waitFor(20) { !lib.sections.isEmpty }
        for i in lib.sections.indices.prefix(6) { lib.ensureLoaded(i) }
        _ = await waitFor(20) { lib.sections.prefix(6).contains { $0.assets != nil } }
        let all = lib.sections.compactMap(\.assets).flatMap { $0 }
        let picks = [all.first(where: \.isImage), all.first(where: \.isVideo)].compactMap { $0 }
        log("Teilen: Testobjekte", !picks.isEmpty, picks.map { $0.isVideo ? "Video" : "Foto" }.joined(separator: "+"))
        let urls = await Sharing.prepare(picks)
        let sizes = urls.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        log("Teilen: Dateien bereit", urls.count == picks.count && !sizes.contains(0),
            zip(urls, sizes).map { "\($0.lastPathComponent) \($1 / 1024) KB" }.joined(separator: ", "))
        let services = NSSharingService.sharingServices(forItems: urls).map(\.title)
        log("Teilen: Mac-Dienste", !services.isEmpty, services.prefix(8).joined(separator: ", "))
        let again = await Sharing.prepare(picks)
        log("Teilen: zweites Mal aus dem Zwischenordner", again == urls)
    }

    /// Live Photos: Abzeichen, Abspielen beim Öffnen/Zeigen, Loop/Bounce/Long Exposure (GitHub #8)
    static func liveTest() async {
        for i in lib.sections.indices { lib.ensureLoaded(i) }
        _ = await waitFor(30) { lib.sections.allSatisfy { $0.assets != nil } }
        guard let a = lib.sections.compactMap(\.assets).flatMap({ $0 }).first(where: { $0.isLivePhoto && $0.isImage }),
              let p = lib.indexPath(a.id), let v = a.livePhotoVideoId else { log("Live: Live Photo gefunden", false); return }
        log("Live: Live Photo gefunden", true, a.id)
        let f = await LiveClip.file(v)
        log("Live: Video geladen", f != nil, f.map { "\((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) Bytes" } ?? "")
        func players() -> [AVPlayer] {
            func walk(_ v: NSView) -> [AVPlayer] {
                ((v as? LiveVideo.LayerView)?.playerLayer.player.map { [$0] } ?? []) + v.subviews.flatMap(walk)
            }
            return NSApp.windows.compactMap(\.contentView).flatMap(walk)
        }
        for m in [LiveMode.live, .loop, .bounce, .longExposure, .off] {
            LiveMode.set(m, for: a.id)
            lib.viewer = nil; await wait(0.6)
            lib.selection = [a.id]; lib.focused = a; lib.viewer = p
            await wait(m == .longExposure ? 1 : 0.4)
            let playing = await waitFor(m == .longExposure ? 25 : 6) {
                switch m {
                case .live, .loop, .bounce: return players().contains { $0.timeControlStatus == .playing }
                case .longExposure, .off: return players().isEmpty
                }
            }
            if m == .bounce { _ = await waitFor(8) { players().contains { $0.rate < 0 } } }
            let detail = m == .bounce ? "rückwärts: \(players().contains { $0.rate < 0 })" : "Player: \(players().count)"
            if m == .longExposure { await wait(8) }
            snap("live-\(m.rawValue)")
            log("Live: \(m.title)", playing, detail)
            if m == .live {
                // nach dem einmaligen Abspielen steht wieder das Foto
                let stopped = await waitFor(8) { players().isEmpty }
                log("Live: nach Abspielen wieder Foto", stopped)
            }
        }
        LiveMode.set(.live, for: a.id)
        lib.viewer = nil
        let le = await LiveClip.longExposure(v)
        log("Live: Langzeitbelichtung berechnet", le != nil, le.map { "\($0.width)×\($0.height)" } ?? "")
    }

    /// Leertaste öffnet und schließt die Einzelansicht; danach muss das Raster wieder Tasten annehmen (GitHub #11).
    static func keysTest() async {
        NSApp.activate(ignoringOtherApps: true)
        guard let w = NSApp.windows.first(where: { $0.isVisible && $0.frame.height > 300 }),
              let first = lib.sections.first(where: { ($0.assets?.count ?? 0) > 2 }),
              let s = lib.sections.firstIndex(where: { $0.id == first.id }) else { log("Tasten: Raster bereit", false); return }
        w.makeKeyAndOrderFront(nil)
        func grid() -> GridCollectionView? {
            func walk(_ v: NSView) -> GridCollectionView? { (v as? GridCollectionView) ?? v.subviews.lazy.compactMap(walk).first }
            return w.contentView.flatMap(walk)
        }
        func press(_ code: UInt16, _ chars: String) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: w.windowNumber, context: nil, characters: chars,
                                            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
        }
        guard let cv = grid() else { log("Tasten: Raster gefunden", false); return }
        let ip = IndexPath(item: 0, section: s)
        cv.selectionIndexPaths = [ip]; lib.selection = Set([lib.asset(at: ip)?.id].compactMap { $0 })
        w.makeFirstResponder(cv)
        for round in 1...2 {
            press(49, " ")
            let opened = await waitFor(5) { lib.viewer != nil }
            log("Tasten: Leertaste öffnet (\(round))", opened)
            press(49, " ")
            let closed = await waitFor(5) { lib.viewer == nil }
            log("Tasten: Leertaste schließt (\(round))", closed)
            await wait(0.5)
            log("Tasten: Raster hat Tastatur (\(round))", w.firstResponder === cv, String(describing: type(of: w.firstResponder as Any)))
        }
        let before = cv.selectionIndexPaths
        press(124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
        let moved = await waitFor(3) { cv.selectionIndexPaths != before }
        log("Tasten: Pfeil wählt nächstes Foto", moved)
    }

    static func snap(_ name: String, window: NSWindow? = nil) {
        guard let w = window ?? NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) && $0.frame.height > 300 }),
              let img = windowImage(CGWindowID(w.windowNumber)) ?? viewImage(w.contentView)
        else { log("Bild \(name)", false, "kein Fenster"); return }
        let url = out.appendingPathComponent("\(name).png")
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, img, nil)
        CGImageDestinationFinalize(d)
    }

    /// Eigenes Fenster als Bild. CGWindowListCreateImage ist im SDK gesperrt, im System aber noch da; für die
    /// eigenen Fenster braucht es keine Bildschirmaufnahme-Freigabe (ScreenCaptureKit schon).
    private static func windowImage(_ id: CGWindowID) -> CGImage? {
        typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let sym = dlsym(h, "CGWindowListCreateImage") else { return nil }
        // optionIncludingWindow = 8, boundsIgnoreFraming | bestResolution = 1 | 8
        return unsafeBitCast(sym, to: Fn.self)(.null, 8, id, 9)?.takeRetainedValue()
    }

    /// Ersatz, wenn das System kein Fensterbild liefert (schwebende Fenster): Inhalt selbst zeichnen lassen.
    private static func viewImage(_ v: NSView?) -> CGImage? {
        guard let v, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep.cgImage
    }

    static func run(_ dir: URL) async {
        out = dir
        NSApp.activate()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let w = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) && $0.frame.height > 300 }) {
            w.setFrame(NSRect(x: 80, y: 80, width: 1280, height: 800), display: true)
        }

        // nur SSO-Anmeldung prüfen (Server mit OAuth): FOTOS_SELFTEST_ONLY=sso
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "sso" {
            await ssoTest()
            return finish()
        }

        // 1. Mediathek
        let t0 = Date()
        let loaded = await waitFor(25) { !lib.sections.isEmpty }
        log("Mediathek laden", loaded, "\(lib.sections.count) Monate, \(lib.totalCount) Objekte, \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        guard loaded else { return finish() }
        let last = lib.sections.count - 1
        _ = await waitFor(15) { lib.sections[last].assets != nil }
        await wait(2.5)
        snap("01-mediathek")
        // nur Tastatur prüfen (GitHub #11): FOTOS_SELFTEST_ONLY=keys
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "keys" {
            await keysTest()
            return finish()
        }
        // nur Fußzeile + Offline prüfen (schneller Durchlauf): FOTOS_SELFTEST_ONLY=footer
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "footer" {
            await footerTests()
            await offlineTest()
            return finish()
        }
        // nur Albumcover prüfen: FOTOS_SELFTEST_ONLY=albums
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "albums" {
            await keyPhotoTest()
            await backTest()
            return finish()
        }
        // nur Server-Ordner (GitHub #10): FOTOS_SELFTEST_ONLY=serverfolders (mit FOTOS_FOLDERS_ALL=1 auf Testservern)
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "serverfolders" {
            await serverFoldersTest()
            return finish()
        }
        // nur Person/Album monatsweise (HomeRoll-Desk #16): FOTOS_SELFTEST_ONLY=people
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "people" {
            await peopleAlbumTest()
            return finish()
        }
        // nur Suche nach Sammlungen (HomeRoll-Desk #12): FOTOS_SELFTEST_ONLY=search
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "search" {
            await searchCollectionsTest()
            return finish()
        }
        // nur gesperrter Ordner (HomeRoll-Desk #17): FOTOS_SELFTEST_ONLY=locked, PIN des Testkontos in FOTOS_TEST_PIN
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "locked" {
            await lockedTest()
            return finish()
        }
        // nur Video Bild für Bild + Verborgenes bleibt verborgen: FOTOS_SELFTEST_ONLY=video
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "video" {
            await videoTest()
            return finish()
        }
        // nur Zoomen hält die Stelle (HomeRoll-Desk #18): FOTOS_SELFTEST_ONLY=zoom
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "zoom" {
            await zoomTest()
            return finish()
        }
        // nur eigene Rückblicke (HomeRoll-Desk #14): FOTOS_SELFTEST_ONLY=memories
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "memories" {
            await memoriesTest()
            return finish()
        }
        // nur Teilen (HomeRoll-Desk #13): FOTOS_SELFTEST_ONLY=share
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "share" {
            await shareTest()
            return finish()
        }
        // nur Live Photos (GitHub #8): FOTOS_SELFTEST_ONLY=live
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "live" {
            await liveTest()
            return finish()
        }
        // nur Alben-Übersicht mit Ordnern + Sortierung: FOTOS_SELFTEST_ONLY=folders
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "folders" {
            await foldersTest()
            return finish()
        }
        // nur Einzelansicht mit einer Leiste (HomeRoll-Desk #15): FOTOS_SELFTEST_ONLY=viewer
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST_ONLY"] == "viewer" {
            if let la = lib.sections[last].assets?.last(where: \.isImage), let lp = lib.indexPath(la.id) {
                lib.open(lp); await wait(3)
                log("Einzelansicht: Leiste", lib.viewer != nil, NSApp.mainWindow?.title ?? "")
                snap("viewer-leiste")
                lib.viewer = nil; await wait(1)
            }
            return finish()
        }
        await scrollBenchmark()
        await footerTests()

        // 2. Auswahl + Einzelansicht + Blättern + Info
        guard let la = lib.sections[last].assets?.last, let lp = lib.indexPath(la.id) else { log("Auswahl", false); return finish() }
        lib.selection = [la.id]; lib.focused = la; lib.onReloadAll?()
        await wait(0.5)
        log("Auswahl", lib.selectedAssets.count == 1)
        lib.open(lp)
        await wait(3)
        snap("02-einzelansicht")
        let before = lib.viewer
        if let p = lib.step(lp, by: -1) { lib.viewer = p }
        await wait(2)
        log("Blättern ←", lib.viewer != before && lib.viewer != nil, "\(String(describing: before)) → \(String(describing: lib.viewer))")
        snap("03-einzelansicht-zurueck")
        InfoWindow.show()
        await wait(3)
        if let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible }) {
            (panel as? NSPanel)?.hidesOnDeactivate = false; panel.orderFrontRegardless(); panel.display(); await wait(2)
            snap("04-info", window: panel); log("Info-Fenster", true)
        }
        else { log("Info-Fenster", false) }
        InfoWindow.show()   // wieder zu
        lib.closeViewer()
        await wait(1)
        log("Einzelansicht schließen", lib.viewer == nil)

        // 3. Zoomstufen
        let z = lib.zoom
        lib.zoom = 0; await wait(2); snap("05-zoom-klein")
        lib.zoom = 4; await wait(2.5); snap("06-zoom-gross")
        lib.zoom = z; await wait(1)

        // 3b. Jahre / Monate / Sprung in „Alle Fotos“
        lib.granularity = .years; await wait(3); snap("05b-jahre")
        lib.granularity = .months; await wait(3); snap("05c-monate")
        let target = max(0, lib.sections.count / 2)
        lib.jump(to: target); await wait(2.5)
        let visible = NSApp.windows.lazy.compactMap { $0.contentView.flatMap(findScroll) }.first
            .flatMap { ($0.documentView as? NSCollectionView)?.indexPathsForVisibleItems().map(\.section) } ?? []
        log("Monat anspringen", lib.granularity == .all && visible.contains(target), "Ziel \(target), sichtbar \(Set(visible).sorted())")
        snap("05d-sprung")

        // 4. Bereiche der Seitenleiste
        for (s, name) in [(Source.favorites, "07-favoriten"), (.videos, "08-videos"), (.albums, "09-alben"),
                          (.people, "10-personen"), (.category("Bildschirmfotos"), "11-bildschirmfotos"),
                          (.search("Strand"), "12-suche"), (.trash, "13-geloescht")] {
            lib.select(s)
            let ok = await waitFor(20) { !lib.loading && (s.isOverview || !lib.sections.isEmpty || lib.error != nil) }
            await wait(2.5)
            snap(name)
            let n = s == .albums ? lib.albums.count : s == .people ? lib.people.count : lib.totalCount
            log("Bereich \(s.title)", ok && lib.error == nil, "\(n) Einträge")
            lib.error = nil
        }
        // 4b. Rückblicke, Karte, Duplikate (eigene Ansichten)
        for (s, name) in [(Source.memories, "15-rueckblicke"), (.map, "16-karte"), (.duplicates, "17-duplikate")] {
            lib.select(s); await wait(6); snap(name)
            log("Bereich \(s.title)", lib.error == nil, s == .memories ? "\(lib.memories.count) Rückblicke" : "")
        }
        // Ort aus der Karte
        let markers = (try? await api.mapMarkers()) ?? []
        if let city = markers.compactMap(\.city).first {
            let expected = markers.filter { $0.city == city }.count
            await show(.city(city))
            log("Ort aus der Karte", lib.totalCount > 0, "„\(city)“: \(lib.totalCount) Objekte (Karte: \(expected))")
        }

        // 4c. Intelligentes Album (Favorit = ja) muss dieselbe Anzahl wie „Favoriten“ liefern
        var sa = SmartAlbum(); sa.name = "Selbsttest Favoriten"; sa.conditions[0].field = .favorite
        SmartAlbums.shared.save(sa)
        await show(.favorites)
        let favCount = lib.totalCount
        await show(.smart(sa.id, sa.name))
        await wait(1); snap("18-intelligentes-album")
        log("Intelligentes Album", lib.totalCount == favCount && favCount > 0, "\(lib.totalCount) = Favoriten \(favCount)")
        var sb = SmartAlbum(); sb.conditions = [SmartAlbum.Condition(field: .video), SmartAlbum.Condition(field: .lastDays, number: 3650)]
        let vids = (try? await api.search(filter: sb.filter, size: 1000))?.count ?? -1
        log("Intelligentes Album: Video + Zeitraum", vids >= 0, "\(vids) Videos der letzten 10 Jahre")
        SmartAlbums.shared.delete(sa.id)

        // 4d. Person umbenennen und zurück (Testkonto)
        if AccountStore.shared.canWrite {
            await lib.loadPeople()
            if let p = lib.people.first {
                await PeopleActions.update(p, ["name": "Selbsttest Person"], lib)
                let renamed = lib.people.contains { $0.id == p.id && $0.name == "Selbsttest Person" }
                await PeopleActions.update(p, ["name": p.name], lib)
                let back = lib.people.contains { $0.id == p.id && $0.name == p.name }
                log("Person umbenennen", renamed && back, "„\(p.name)“ → „Selbsttest Person“ → zurück")
            }
        }

        lib.select(.library)
        _ = await waitFor(20) { lib.source == .library && !lib.loading && lib.sections.last?.bucket != nil }
        lib.ensureLoaded(lib.sections.count - 1)
        _ = await waitFor(15) { lib.sections.last?.assets != nil }

        // 5. Änderungen am Testkonto – jeweils zurückgenommen
        if AccountStore.shared.canWrite, let s = lib.sections.last?.assets ?? nil, let a = s.last {
            lib.selection = [a.id]; lib.focused = a
            await lib.toggleFavorite()
            let f1 = (try? await api.asset(a.id))?.isFavorite
            await lib.toggleFavorite()
            let f2 = (try? await api.asset(a.id))?.isFavorite
            log("Favorit an/aus", f1 == !a.isFavorite && f2 == a.isFavorite, "\(a.isFavorite) → \(String(describing: f1)) → \(String(describing: f2))")

            if a.isImage {
                await lib.rotate(clockwise: true)
                let r1 = String(data: (try? await api.raw("assets/\(a.id)/edits")) ?? Data(), encoding: .utf8) ?? ""
                await lib.rotate(clockwise: false)
                let r2 = String(data: (try? await api.raw("assets/\(a.id)/edits")) ?? Data(), encoding: .utf8) ?? ""
                log("Drehen ⌘R/⌥⌘R", r1.contains("\"angle\":90") && !r2.contains("rotate"), "\(r1.prefix(120)) | \(r2.prefix(80))")
            }

            // Album anlegen → Foto drin → wieder löschen
            lib.selection = [a.id]
            let name = "Mac-Selbsttest \(Int(Date().timeIntervalSince1970))"
            log("Ziel für Album", lib.targets.count == 1, "\(lib.targets.count) ausgewählt, Index: \(lib.indexPath(a.id) != nil)")
            await lib.createAlbum(name)
            let al = lib.albums.first { $0.albumName == name }
            log("Neues Album mit Auswahl", al?.assetCount == 1, al.map { "\($0.assetCount) Objekt" } ?? "fehlt")
            if let al { await lib.deleteAlbum(al.id) }
            log("Album löschen", !lib.albums.contains { $0.albumName == name })
            await keyPhotoTest()
            await backTest()
            // Bearbeiten: Oberfläche zeigen, dann über denselben Kern sichern → neue Fassung gestapelt, danach entfernen
            if let photo = s.last(where: \.isImage) {
                lib.selection = [photo.id]; lib.focused = photo
                lib.edit()
                await wait(4)
                snap("14-bearbeiten")
                let pdf = await Printing.pdf([photo.id])
                log("Drucken (Seiten erzeugt)", pdf.pageCount == 1, "\(pdf.pageCount) Seite")
                lib.editing = nil
                let es = EditSession(asset: photo)
                await es.load()
                // Profi-Werkzeuge müssen das Bild sichtbar verändern (gleicher Kern wie am iPhone)
                if let b = es.base {
                    var p = EditState(); p.curves = [0, 0.1, 0.35, 0.7, 1]; p.levels = [0.1, 1.3, 0.9]
                    p.selective = [SelectiveHue.blue.rawValue: [0.5, 0.8, -0.3]]
                    let r = es.renderer
                    let a = r.cgImage(r.apply(b, EditState())), c = r.cgImage(r.apply(b, p))
                    let diff = (a.flatMap { $0.dataProvider?.data as Data? } ?? Data()) != (c.flatMap { $0.dataProvider?.data as Data? } ?? Data())
                    var roundTrip = false
                    if let d = try? JSONEncoder().encode(p), let back = try? JSONDecoder().decode(EditState.self, from: d) { roundTrip = back == p && back.hasPro }
                    log("Kurven/Tonwerte/Selektive Farbe", diff && roundTrip && p.hasColor, "Bild verändert: \(diff), Speichern/Laden: \(roundTrip)")
                }
                es.state.values[.exposure] = 0.35; es.state.filter = .vivid; es.state.curves = [0, 0.2, 0.5, 0.8, 1]
                do {
                    let new = try await es.save()
                    let dto = try? await api.asset(new.id)
                    let meta = await api.metadata(new.id, key: "fotos.edit")
                    log("Bearbeiten sichern", new.id != photo.id && dto?.stack != nil && (meta?["originalId"] as? String) == photo.id,
                        "neue Fassung, Stapel: \(dto?.stack?.assetCount ?? 0), Original verknüpft: \(meta?["originalId"] as? String == photo.id)")
                    await lib.afterEdit(old: photo, new: new)
                    try? await api.deleteForever([new.id])
                    await lib.load()
                    lib.ensureLoaded(lib.sections.count - 1)
                    _ = await waitFor(15) { lib.sections.last?.assets != nil }
                    let back = (try? await api.asset(photo.id)) != nil
                    log("Bearbeitung wieder entfernt", back, "Original noch da: \(back)")
                } catch { log("Bearbeiten sichern", false, error.localizedDescription) }
            }
        } else { log("Änderungen", false, "Konto nur ansehen oder leer") }

        // 6. Import (zweimal dieselbe Datei → einmal neu, einmal schon vorhanden), danach endgültig löschen
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-selbsttest-\(UUID().uuidString.prefix(8)).png")
        if !AccountStore.shared.canImport { log("Import übersprungen (Konto nur ansehen)", true) }
        else if writeTestImage(tmp) {
            let first = (try? await Transfer.upload(tmp))
            let second = (try? await Transfer.upload(tmp))
            log("Import + Duplikat-Erkennung", first == true && second == false, "1. \(String(describing: first)), 2. \(String(describing: second))")
            let sha = (try? Transfer.sha1Hex(tmp)) ?? ""
            if let id = try? await api.bulkUploadCheck(id: "x", checksum: sha) {
                try? await api.deleteForever([id])
                log("Testbild wieder entfernt", (try? await api.bulkUploadCheck(id: "x", checksum: sha)) == nil)
            }
            try? FileManager.default.removeItem(at: tmp)
        }

        // 7. Export (Original einer Datei)
        if let a = lib.sections.last?.assets?.last {
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("mac-export-\(a.id)")
            do {
                try await Transfer.download(a.id, edited: true, to: dest)
                let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0
                log("Export", size > 1000, "\(size) Byte")
                try? FileManager.default.removeItem(at: dest)
            } catch { log("Export", false, error.localizedDescription) }
        }
        await offlineTest()
        finish()
    }

    // MARK: Fußzeile der Mediathek

    /// Zustände der Fußzeile: PhotosSync per Debug-Hook nachgestellt (kein Fotozugriff, kein Upload), Text + Knopf
    /// geprüft, Fußzeile fotografiert (Ausschnitt unten im Fenster), hell und dunkel, Details, Konto „View only“.
    static func footerTests() async {
        let sync = PhotosSync.shared, model = FooterModel.shared
        if lib.granularity != .all { lib.granularity = .all; await wait(1) }
        lib.onScrollToEnd?()
        await wait(1.5)
        let stats = await api.statistics()
        _ = await waitFor(10) { model.stats != nil }
        let c = model.countText ?? ""
        let countOK = stats.map { s in
            (s.images == 0 || c.contains("\(FooterStatus.number(s.images)) Photo")) &&
            (s.videos == 0 || c.contains("\(FooterStatus.number(s.videos)) Video"))
        } ?? false
        log("Fußzeile: Anzahl wie Server", countOK,
            "„\(model.countText ?? "-")“, Server \(stats.map { "\($0.images)/\($0.videos)" } ?? "-")")
        log("Fußzeile: unten in der Mediathek", footerHeight() == LibraryFooter.height, "Höhe \(footerHeight())")

        typealias A = FooterStatus.Action
        let cases: [(String, String, String, A?)] = [
            ("done", "fz-01-backed-up", "Backed up to your server · 5 minutes ago", nil),
            ("running", "fz-02-running", "676 items being backed up", .pause),
            ("paused", "fz-03-paused", "Backup paused for 676 items", .resume),
            ("searching", "fz-04-searching", "Looking for new photos…", .pause),
            ("error", "fz-05-error", "Sync interrupted: No access to the Photos library", .retry),
            ("partial", "fz-06-partial", "3 items not backed up yet", .retry),
            ("off", "fz-07-off", "Sync with Photos is off", .turnOn),
            ("never", "fz-08-never", "Sync with Photos hasn’t run yet", .syncNow),
            ("offline", "fz-09-offline", "Offline – will resume when your server is reachable", nil),
        ]
        for (state, name, text, action) in cases {
            sync.simulate(state)
            await wait(0.8)
            let st = FooterStatus.current()
            snapFooter(name)
            log("Fußzeile \(state)", st?.text == text && st?.action == action,
                "„\(st?.text ?? "-")“ · \(st?.action?.title ?? "ohne Knopf")")
        }
        // Balken: läuft = Anteil fertig, pausiert gedimmt
        sync.simulate("running")
        let pr = FooterStatus.current()
        log("Fußzeile: Balken", abs((pr?.progress ?? 0) - 312.0 / 988.0) < 0.001 && pr?.dimmed == false, "\(pr?.progress ?? -1)")

        // Pausieren gilt 24 h (wie iCloud), Fortsetzen hebt es auf – ohne Fotozugriff (run() ist im Selbsttest gesperrt)
        sync.simulate(nil)
        FooterStatus.Action.pause.perform()
        let until = sync.pausedUntil.map { $0.timeIntervalSinceNow } ?? 0
        let stored = UserDefaults.standard.object(forKey: "mac.photosSync.pausedUntil") != nil
        log("Pausieren: 24 h", sync.paused && abs(until - 24 * 3600) < 60 && stored, "\(Int(until)) s, gemerkt: \(stored)")
        FooterStatus.Action.resume.perform()
        await wait(0.5)
        log("Fortsetzen", !sync.paused && UserDefaults.standard.object(forKey: "mac.photosSync.pausedUntil") == nil)

        // hell und dunkel ausdrücklich (unabhängig vom Systemlook)
        for (look, tag) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            NSApp.appearance = NSAppearance(named: look)
            for (state, name) in [("running", "fz-11-\(tag)-running"), ("paused", "fz-11-\(tag)-paused"), ("done", "fz-11-\(tag)-backed-up")] {
                sync.simulate(state); await wait(1.2); snapFooter(name)
            }
            snap("fz-11-\(tag)-window")
        }
        NSApp.appearance = nil
        await wait(0.8)

        // Details (Klick auf die Fußzeile)
        sync.simulate("partial")
        model.showDetails = true
        await wait(1.5)
        if let pop = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) {
            snap("fz-13-details", window: pop); log("Fußzeile: Details", true, "\(Int(pop.frame.width))×\(Int(pop.frame.height))")
        } else { log("Fußzeile: Details", false, "kein Popover") }
        model.showDetails = false
        await wait(0.5)

        // Konto „View only“: nur die Anzahl (Einstellungen danach unverändert zurück)
        let d = UserDefaults.standard
        let keep = (d.object(forKey: "mac.accounts"), d.object(forKey: "mac.currentAccount"))
        if let a = AccountStore.shared.current {
            var ro = a; ro.readOnly = true
            AccountStore.shared.update(ro)
            await wait(0.8)
            snapFooter("fz-14-view-only")
            log("Fußzeile View only: nur Anzahl", FooterStatus.current() == nil && model.countText != nil, model.countText ?? "-")
            AccountStore.shared.update(a)
        }
        for (k, v) in [("mac.accounts", keep.0), ("mac.currentAccount", keep.1)] {
            if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) }
        }
        sync.simulate(nil)

        // nicht in anderen Bereichen
        await show(.favorites)
        await wait(1)
        log("Fußzeile nicht in Favoriten", footerHeight() == 0, "Höhe \(footerHeight())")
        await show(.library)
        _ = await waitFor(15) { lib.sections.last?.assets != nil }
        lib.onScrollToEnd?()
        await wait(1)
    }

    /// Server „weg“ (Adresse ohne Dienst) → kein Fehlerfenster, Raster bleibt stehen, Symbolleiste und Fußzeile zeigen
    /// Offline; danach Server zurück → die App lädt von selbst neu (Neuversuch nach 2/5/15 s), Offline verschwindet.
    static func offlineTest() async {
        let env = ProcessInfo.processInfo.environment
        guard let srv = env["FOTOS_SERVER"], let tok = env["FOTOS_TOKEN"], let url = URL(string: srv) else { return }
        PhotosSync.shared.simulate(nil)
        if lib.source != .library { await show(.library) }
        let before = lib.totalCount
        ImmichClient.shared.activate(server: URL(string: "http://127.0.0.1:9")!, token: tok)
        await lib.load()
        await wait(1.5)
        let fz = FooterStatus.current()?.text ?? "-"
        snap("fz-12-offline-window")
        snapFooter("fz-12-offline")
        log("Offline: kein Fehlerfenster", lib.error == nil && lib.offline, "error: \(lib.error ?? "–"), offline: \(lib.offline)")
        log("Offline: Symbolleiste", lib.status?.hasPrefix("Offline") == true, lib.status ?? "-")
        log("Offline: Raster bleibt", lib.totalCount == before && before > 0 && footerHeight() == LibraryFooter.height,
            "\(lib.totalCount) von \(before) Objekten, Fußzeile \(footerHeight())")
        log("Fußzeile offline (echt)", fz == "Offline – will resume when your server is reachable", fz)
        // Aktionen melden Fehler weiter als Fenster
        if AccountStore.shared.canWrite, let a = lib.sections.last?.assets?.last {
            lib.selection = [a.id]; lib.focused = a
            await lib.toggleFavorite()
            log("Offline: Aktion meldet Fehler", lib.error != nil, lib.error ?? "-")
            lib.error = nil
            lib.selection = []; lib.focused = nil
        }
        // Server zurück: kein Neuladen von Hand – der Neuversuch muss es von selbst schaffen
        ImmichClient.shared.activate(server: url, token: tok)
        let back = await waitFor(30) { !lib.offline && !lib.loading && !lib.sections.isEmpty }
        _ = await waitFor(10) { !Connectivity.shared.serverOffline }
        await wait(1)
        snapFooter("fz-15-online-again")
        log("Wieder online (automatischer Neuversuch)", back && lib.status?.hasPrefix("Offline") != true
            && FooterStatus.current()?.text.hasPrefix("Offline") == false,
            "\(lib.totalCount) Objekte, „\(FooterStatus.current()?.text ?? "-")“")
    }

    private static var gridView: NSCollectionView? {
        NSApp.windows.lazy.compactMap { $0.contentView.flatMap(findScroll) }.first?.documentView as? NSCollectionView
    }

    private static func footerHeight() -> CGFloat {
        guard let cv = gridView, cv.numberOfSections > 0 else { return 0 }
        cv.layoutSubtreeIfNeeded()
        return cv.collectionViewLayout?.layoutAttributesForSupplementaryView(
            ofKind: NSCollectionView.elementKindSectionFooter, at: IndexPath(item: 0, section: cv.numberOfSections - 1))?.frame.height ?? 0
    }

    /// Ausschnitt: Fußzeile + die letzte Bildreihe darüber (wie man sie unten im Fenster sieht).
    static func snapFooter(_ name: String) {
        guard let w = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) && $0.frame.height > 300 }),
              let cv = gridView, cv.numberOfSections > 0,
              let v = cv.supplementaryView(forElementKind: NSCollectionView.elementKindSectionFooter,
                                           at: IndexPath(item: 0, section: cv.numberOfSections - 1)),
              let img = windowImage(CGWindowID(w.windowNumber))
        else { snap(name); return }
        let r = v.convert(v.bounds, to: nil)
        let scale = CGFloat(img.width) / w.frame.width
        let extra: CGFloat = 90
        let crop = CGRect(x: r.minX * scale, y: max(0, (w.frame.height - r.maxY - extra) * scale),
                          width: r.width * scale, height: (r.height + extra) * scale)
        guard let part = img.cropping(to: crop),
              let d = CGImageDestinationCreateWithURL(out.appendingPathComponent("\(name).png") as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { snap(name); return }
        CGImageDestinationAddImage(d, part, nil)
        CGImageDestinationFinalize(d)
    }

    /// Scrollt von unten nach oben durchs Raster und misst, wie lange der Hauptthread je Schritt braucht
    /// (> 50 ms = sichtbarer Ruckler). Monate werden dabei nachgeladen wie beim echten Scrollen.
    private static func scrollBenchmark() async {
        guard let sv = NSApp.windows.lazy.compactMap({ $0.contentView.flatMap(findScroll) }).first,
              let doc = sv.documentView else { log("Scrollen", false, "kein Raster"); return }
        let h = doc.frame.height, page = sv.contentView.bounds.height
        var y = max(0, h - page), worst = 0.0, total = 0.0, steps = 0
        while y > 0 && steps < 400 {
            y = max(0, y - page * 0.9)
            let t = Date()
            sv.contentView.scroll(to: NSPoint(x: 0, y: y)); sv.reflectScrolledClipView(sv.contentView)
            doc.layoutSubtreeIfNeeded(); sv.displayIfNeeded()
            let ms = Date().timeIntervalSince(t) * 1000
            worst = max(worst, ms); total += ms; steps += 1
            await wait(0.016)
        }
        log("Scrollen", worst < 120, "\(steps) Seiten, Ø \(Int(total / Double(max(1, steps)))) ms, langsamste \(Int(worst)) ms, Höhe \(Int(h)) pt")
        await wait(1.5)
        snap("01b-ganz-oben")
        sv.contentView.scroll(to: NSPoint(x: 0, y: max(0, h - page))); sv.reflectScrolledClipView(sv.contentView)
    }

    private static func findScroll(_ v: NSView) -> NSScrollView? {
        if let s = v as? NSScrollView, s.documentView is NSCollectionView { return s }
        for c in v.subviews { if let s = findScroll(c) { return s } }
        return nil
    }

    private static func writeTestImage(_ url: URL) -> Bool {
        let w = 64, h = 64
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.setFillColor(CGColor(red: .random(in: 0...1), green: .random(in: 0...1), blue: .random(in: 0...1), alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        guard let img = ctx.makeImage(), let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(d, img, nil)
        return CGImageDestinationFinalize(d)
    }

    /// Album mit zwei Fotos → zweites als Cover („Make Key Photo“) → Server und Seitenleiste prüfen → Album löschen.
    static func keyPhotoTest() async {
        await show(.library)
        let all = lib.sections.compactMap(\.assets).flatMap { $0 }
        guard all.count >= 2 else { log("Albumcover", false, "zu wenige Objekte"); return }
        let two = Array(all.suffix(2))
        lib.selection = Set(two.map(\.id))
        let name = "Mac-Selbsttest Cover \(Int(Date().timeIntervalSince1970))"
        await lib.createAlbum(name)
        guard let al = lib.albums.first(where: { $0.albumName == name }) else { log("Albumcover: Album anlegen", false); return }
        await show(.album(al.id, al.albumName))
        let other = two.first { $0.id != al.albumThumbnailAssetId } ?? two[0]
        lib.selection = [other.id]; lib.focused = other
        let menu = Menus.assetMenu(lib)
        log("Albumcover: Menüpunkt", menu.items.contains { $0.title == "Make Key Photo" && $0.isEnabled })
        await lib.makeKeyPhoto()
        let server = (try? await api.albums())?.first { $0.id == al.id }?.albumThumbnailAssetId
        log("Albumcover: Server", server == other.id, "\(String(describing: server)) = \(other.id)")
        log("Albumcover: Seitenleiste", lib.albums.first { $0.id == al.id }?.albumThumbnailAssetId == other.id)
        await wait(2.5)
        // „My Albums“ liegt unten in der Seitenleiste → für das Bild ans Ende scrollen
        func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
        if let content = NSApp.windows.first(where: \.isVisible)?.contentView,
           let side = tables(content).min(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }) {
            side.scrollRowToVisible(side.numberOfRows - 1)
        }
        await wait(1.5)
        snap("25-albumcover-seitenleiste")
        await lib.deleteAlbum(al.id)
        log("Albumcover: Testalbum gelöscht", !lib.albums.contains { $0.id == al.id })
    }

    /// SSO/OIDC: Anmeldearten abfragen, Anmeldefenster fotografieren, den Browser-Teil nachspielen (Anmeldeseite
    /// aufrufen, Rücksprung abfangen), über die echte Konto-Logik einlösen, neues Konto prüfen und wieder entfernen.
    /// Nicht getestet wird nur Apples Anmeldefenster selbst (ASWebAuthenticationSession).
    static func ssoTest() async {
        guard let server = ProcessInfo.processInfo.environment["FOTOS_SERVER"] else { return }
        let o = try? await api.loginOptions(server: server)
        log("SSO: Anmeldearten", o?.sso == true, "sso \(String(describing: o?.sso)), Passwort \(String(describing: o?.password)), Knopf \(o?.ssoTitle ?? "-")")
        LoginWindow.show()
        await wait(3)
        if let w = NSApp.windows.first(where: { $0.title == "Add Account" }) { snap("26-sso-anmeldung", window: w); w.close() }
        do {
            let flow = try await api.ssoStart(server: server)
            log("SSO: Anmeldeseite", true, flow.url.host() ?? "")
            // Browser-Teil: Anmeldeseite aufrufen, Weiterleitung zur App-Adresse (app.immich://) abfangen
            final class Catcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
                var callback: URL?
                func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                                newRequest req: URLRequest) async -> URLRequest? {
                    if req.url?.scheme == ImmichClient.ssoScheme { callback = req.url; return nil }
                    return req
                }
            }
            let c = Catcher()
            let session = URLSession(configuration: .ephemeral, delegate: c, delegateQueue: nil)
            var loc: URL?
            if let (_, resp) = try? await session.data(from: flow.url), let h = resp as? HTTPURLResponse,
               let l = h.value(forHTTPHeaderField: "Location") { loc = URL(string: l) }
            guard let callback = c.callback ?? loc, callback.scheme == ImmichClient.ssoScheme else {
                log("SSO: Rücksprung", false, "keine app.immich-Adresse"); return
            }
            log("SSO: Rücksprung", true, String(callback.absoluteString.prefix(40)))
            let before = AccountStore.shared.accounts.count
            try await AccountStore.shared.loginSSO(flow, callback: callback)
            let acc = AccountStore.shared.current
            log("SSO: Konto angelegt", AccountStore.shared.accounts.count == before + 1 && acc?.email.isEmpty == false,
                "\(acc?.name ?? "-") <\(acc?.email ?? "-")>")
            let me = try? await api.me()
            log("SSO: Server kennt Konto", me?.email == acc?.email, me?.email ?? "-")
            if let acc { AccountStore.shared.remove(acc.id) }
            log("SSO: Testkonto entfernt", !AccountStore.shared.accounts.contains { $0.id == acc?.id })
        } catch {
            log("SSO", false, error.localizedDescription)
        }
    }

    /// Zurück wie in Photos (#3): Alben → Album → Zurück, Personen → Person → Zurück; Seitenleiste leert den Verlauf.
    static func backTest() async {
        await show(.albums)
        if let a = lib.albums.first {
            lib.open(.album(a.id, a.albumName))
            _ = await waitFor(15) { !lib.loading }
            await wait(1.5)
            log("Zurück: im Album", lib.canGoBack, a.albumName)
            snap("27-album-zurueck")
            lib.goBack()
            await wait(1)
            log("Zurück: Alben-Übersicht", lib.source == .albums && !lib.canGoBack)
        } else { log("Zurück: Alben", false, "keine Alben") }
        await show(.people)
        if let p = lib.people.first {
            lib.open(.person(p.id, p.name))
            _ = await waitFor(15) { !lib.loading }
            log("Zurück: in Person", lib.canGoBack)
            lib.goBack()
            await wait(1)
            log("Zurück: Personen-Übersicht", lib.source == .people)
        }
        if let a = lib.albums.first {
            await show(.albums)
            lib.open(.album(a.id, a.albumName))
            await show(.favorites)        // Klick in der Seitenleiste
            log("Zurück: Seitenleiste leert Verlauf", !lib.canGoBack)
        }
    }

    private static func finish() {
        print("SELBSTTEST FERTIG")
        NSApp.terminate(nil)
    }
}
#endif
