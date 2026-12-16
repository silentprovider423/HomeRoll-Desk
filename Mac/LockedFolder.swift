import AppKit
import LocalAuthentication
import SwiftUI

/// Immichs „Gesperrter Ordner“ auf dem Mac (HomeRoll-Desk #17): erst Touch ID bzw. Mac-Passwort, dann die PIN des
/// Immich-Kontos (nach der ersten Eingabe im Schlüsselbund, je Konto). Beim Verlassen wird die Sitzung wieder gesperrt.
@MainActor
enum LockedFolder {
    enum State: Equatable { case open, needsSetup, needsPin }

    /// Ordner gerade entsperrt (Ansicht zeigt Fotos)
    static var open = false

    private static var key: String { "lockedFolderPin.\(AccountStore.shared.currentID ?? "-")" }
    static var savedPin: String? { Keychain.get(key) }

    /// Sitzung entsperren – mit gemerkter PIN, wenn es eine gibt.
    static func prepare() async -> State {
        let api = ImmichClient.shared
        guard let s = try? await api.authStatus() else { return .needsPin }
        if s.isElevated { return .open }
        if !s.pinCode { return .needsSetup }
        guard let pin = savedPin else { return .needsPin }
        if (try? await api.unlockSession(pin)) != nil { return .open }
        Keychain.set(nil, for: key)   // PIN in Immich geändert → neu fragen
        return .needsPin
    }

    static func unlock(_ pin: String) async -> Bool {
        guard (try? await ImmichClient.shared.unlockSession(pin)) != nil else { return false }
        Keychain.set(pin, for: key)
        return true
    }

    static func setup(_ pin: String) async -> Bool {
        guard (try? await ImmichClient.shared.setupPin(pin)) != nil else { return false }
        return await unlock(pin)
    }

    /// Verlassen: wieder sperren
    static func close(_ lib: Library) {
        open = false
        Task { await ImmichClient.shared.lockSession() }
    }

    /// Mac-Anmeldung (Touch ID oder Passwort) wie Apples gesperrte Alben
    static func authenticate() async -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["FOTOS_SELFTEST"] != nil { return true }   // Selbsttest ohne Touch-ID-Fenster
        #endif
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return true }   // ohne Passwort nichts zu schützen
        return (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "show the Locked Folder")) ?? false
    }
}

/// Sperrseite vor dem gesperrten Ordner: Touch ID/Passwort, dann ggf. PIN anlegen oder eingeben.
struct LockedFolderGate: View {
    @Bindable var lib: Library
    @State private var state: LockedFolder.State?
    @State private var macOK = false
    @State private var pin = ""
    @State private var first: String?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.rectangle.stack").font(.system(size: 52)).foregroundStyle(.secondary)
            Text("Locked Folder").font(.title.bold())
            if !macOK {
                Text("Use Touch ID or your Mac password to view the Locked Folder.").foregroundStyle(.secondary)
                Button("View Locked Folder") { Task { await start() } }.controlSize(.large).keyboardShortcut(.defaultAction)
            } else if let state, state != .open {
                Text(title).font(.headline)
                Text(state == .needsSetup
                     ? "The PIN belongs to your Immich account, so it also works in the browser and the Immich app. HomeRoll remembers it on this Mac."
                     : "The PIN of your Immich account. HomeRoll remembers it on this Mac.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                SecureField("PIN", text: $pin)
                    .textFieldStyle(.roundedBorder).frame(width: 160).multilineTextAlignment(.center)
                    .onSubmit { Task { await go() } }
                    .onChange(of: pin) { _, v in
                        let d = String(v.filter(\.isNumber).prefix(6)); if d != v { pin = d }
                        if d.count == 6 { Task { await go() } }
                    }
                if let error { Text(error).font(.callout).foregroundStyle(.red) }
                if busy { ProgressView().controlSize(.small) }
            } else {
                ProgressView()
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await start() }
    }

    private var title: String {
        if state == .needsPin { return "Enter PIN" }
        return first == nil ? "Set a PIN" : "Confirm PIN"
    }

    private func start() async {
        guard !macOK else { return }
        guard await LockedFolder.authenticate() else { return }
        macOK = true
        let s = await LockedFolder.prepare()
        if s == .open { await opened() } else { state = s }
    }

    private func go() async {
        let d = pin
        guard d.count == 6, !busy else { return }
        if state == .needsSetup, first == nil { first = d; pin = ""; error = nil; return }
        if state == .needsSetup, first != d { first = nil; pin = ""; error = "The PINs don’t match."; return }
        busy = true; defer { busy = false }
        let ok = state == .needsSetup ? await LockedFolder.setup(d) : await LockedFolder.unlock(d)
        if ok { await opened() } else { pin = ""; error = state == .needsSetup ? "The PIN couldn’t be set." : "Wrong PIN" }
    }

    private func opened() async {
        LockedFolder.open = true
        lib.lockedChanged()
        await lib.load()
    }
}
