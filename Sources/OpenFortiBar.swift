import AppKit
import Combine
import Darwin
import IOKit.pwr_mgt
import LocalAuthentication
import Network
import SwiftUI
import UserNotifications

// MARK: - Helper root (instalado con install-helper.sh)

enum Helper {
    static let base = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/openfortibar", isDirectory: true)
    static let executable = base.appendingPathComponent("vpn-helper")
    static let logURL = base.appendingPathComponent("run/vpn.log")
    static let openfortivpn = base.appendingPathComponent("bin/openfortivpn")
    /// Perfiles originales; install-helper.sh los copia a la carpeta protegida.
    static var sourceProfiles: URL { ConfigDir.profiles }

    static let installCommand = "sudo /Applications/OpenFortiBar.app/Contents/Resources/install-helper.sh"

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    /// Ejecuta install-helper.sh como root pidiendo Touch ID (sudo con pam_tid) y, si la Mac no tiene huella,
    /// no está activada para sudo o se cancela, la contraseña de macOS en una ventana. Un solo aviso.
    @MainActor static func applyProfiles(completion: @escaping @MainActor (String?) -> Void) {
        guard let script = Bundle.main.url(forResource: "install-helper", withExtension: "sh") else {
            return completion("no se encontró install-helper.sh")
        }
        DispatchQueue.global().async {
            let message = runWithTouchID(script.path) ?? "no se pudo ejecutar sudo"
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(message) } }
        }
    }

    /// Activa Touch ID para sudo (/etc/pam.d/sudo_local, que sobrevive a las actualizaciones de macOS) si la Mac
    /// tiene lector de huella. Lo hace install-helper.sh la primera vez, ya como root.
    static var touchIDAvailable: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// Estado compartido con el lector de stderr de sudo (corre en otro hilo).
    private final class SudoState: @unchecked Sendable {
        let lock = NSLock()
        var output = ""
        var prompts = 0
        var cancelled = false
    }

    /// sudo sin -A: con askpass (-A) macOS se salta Touch ID y va directo a la contraseña. Con -S, pam_tid
    /// muestra la huella; solo si se cancela o la Mac no tiene lector, sudo pide la contraseña: la app la
    /// pregunta en una ventana y se la pasa por stdin. Devuelve nil si salió bien o el error si falló.
    private static func runWithTouchID(_ script: String) -> String?? {
        let marker = "[openfortibar-password]"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-k", "-S", "-p", marker, script, NSUserName()] + (touchIDAvailable ? ["--touchid"] : [])
        let stdin = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        let state = SudoState()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            state.lock.lock()
            state.output += String(decoding: data, as: UTF8.self)
            let asks = state.output.contains(marker)
            if asks { state.output = state.output.replacingOccurrences(of: marker, with: "") }
            let retry = state.prompts > 0
            if asks { state.prompts += 1 }
            state.lock.unlock()
            guard asks else { return }
            let password = DispatchQueue.main.sync { MainActor.assumeIsolated { askPassword(retry: retry) } }
            if let password {
                stdin.fileHandleForWriting.write(Data((password + "\n").utf8))
            } else {
                state.lock.lock(); state.cancelled = true; state.lock.unlock()
                try? stdin.fileHandleForWriting.close() // sudo recibe EOF y termina sin contraseña
            }
        }
        guard (try? process.run()) != nil else { return .some("no se pudo ejecutar sudo") }
        process.waitUntilExit()
        stderr.fileHandleForReading.readabilityHandler = nil
        try? stdin.fileHandleForWriting.close()
        if process.terminationStatus == 0 { return .some(nil) }
        state.lock.lock(); defer { state.lock.unlock() }
        if state.cancelled { return .some("cancelado") }
        if state.output.contains("incorrect password") { return .some("contraseña incorrecta") }
        let message = state.output.split(separator: "\n")
            .filter { !$0.contains("Sorry, try again") && !$0.contains("password") }
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return .some(message.isEmpty ? "cancelado" : message)
    }

    /// Ventana para la contraseña de macOS (solo si Touch ID no está disponible o se canceló).
    @MainActor private static func askPassword(retry: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = retry ? "Contraseña incorrecta" : "OpenForti Bar necesita tu contraseña"
        alert.informativeText = retry ? "Vuelve a escribir la contraseña de tu Mac."
            : "Escribe la contraseña de tu Mac para instalar el componente de conexión."
        alert.alertStyle = retry ? .critical : .warning
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Contraseña"
        alert.accessoryView = field
        alert.addButton(withTitle: "Aceptar")
        alert.addButton(withTitle: "Cancelar")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    /// Pide Touch ID (o la contraseña de tu Mac si no hay huella) y copia los perfiles con "vpn-helper import",
    /// que corre sin contraseña de sudo. Si el helper instalado es antiguo y no lo admite, lo reinstala
    /// una vez con la ventana de administrador de macOS.
    @MainActor static func importProfiles(completion: @escaping @MainActor (String?) -> Void) {
        if isOutdated || !isInstalled { return applyProfiles(completion: completion) } // un solo aviso
        let context = LAContext()
        context.localizedCancelTitle = "Cancelar"
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "aplicar los cambios de la conexión") { ok, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard ok else { return completion(error?.localizedDescription ?? "cancelado") }
                    if isOutdated { return applyProfiles(completion: completion) }
                    run(["import"]) { error in
                        if error == nil { completion(nil) } else { applyProfiles(completion: completion) }
                    }
                }
            }
        }
    }

    /// El vpn-helper instalado difiere del que trae esta versión de la app (hay que reinstalarlo con sudo).
    static var isOutdated: Bool {
        guard isInstalled, let bundled = Bundle.main.url(forResource: "vpn-helper", withExtension: "sh") else { return false }
        return !FileManager.default.contentsEqual(atPath: bundled.path, andPath: executable.path)
    }

    /// Igual que `run`, pero espera a que termine (para usarlo antes de que la Mac se suspenda).
    static func runSync(_ args: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", executable.path] + args
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Ejecuta `sudo -n vpn-helper <args>`; devuelve el mensaje de error, o nil si salió bien.
    static func run(_ args: [String], completion: @escaping @MainActor (String?) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", executable.path] + args
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        process.terminationHandler = { process in
            let ok = process.terminationStatus == 0
            let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in completion(ok ? nil : (message.isEmpty ? "Error del helper." : message)) }
        }
        do { try process.run() } catch {
            Task { @MainActor in completion(error.localizedDescription) }
        }
    }
}

// MARK: - Carpeta personal ~/.openforti (como ~/.ssh o ~/.aws)
//
// ~/.openforti/            (700)
//   profiles/  *.conf *.pem  perfiles y certificados (600)
//   icons/     custom-icon.png
//   backups/   openforti-backup-AAAAMMDD-HHMMSS.zip

enum ConfigDir {
    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".openforti", isDirectory: true)
    static let profiles = root.appendingPathComponent("profiles", isDirectory: true)
    static let icons = root.appendingPathComponent("icons", isDirectory: true)
    static let backups = root.appendingPathComponent("backups", isDirectory: true)
    static let legacyProfiles = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/openfortivpn", isDirectory: true)
    static let legacyIcon = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OpenFortiBar/custom-icon.png")

    /// Crea la estructura y copia (sin borrar) lo que había en las rutas anteriores.
    static func prepare() {
        let fm = FileManager.default
        for dir in [root, profiles, icons, backups] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if (try? fm.contentsOfDirectory(atPath: profiles.path))?.isEmpty ?? true,
           let old = try? fm.contentsOfDirectory(at: legacyProfiles, includingPropertiesForKeys: nil) {
            for file in old where ["conf", "pem"].contains(file.pathExtension) {
                let dest = profiles.appendingPathComponent(file.lastPathComponent)
                try? fm.copyItem(at: file, to: dest)
                if file.pathExtension == "conf", var text = try? String(contentsOf: dest, encoding: .utf8) {
                    // ca-file apuntaba a la carpeta anterior: ahora a ~/.openforti/profiles
                    text = text.replacingOccurrences(of: legacyProfiles.path, with: profiles.path)
                    text = text.replacingOccurrences(of: "~/.config/openfortivpn", with: profiles.path)
                    try? text.write(to: dest, atomically: true, encoding: .utf8)
                }
            }
        }
        let icon = icons.appendingPathComponent("custom-icon.png")
        if !fm.fileExists(atPath: icon.path), fm.fileExists(atPath: legacyIcon.path) {
            try? fm.copyItem(at: legacyIcon, to: icon)
        }
        secure()
    }

    /// Permisos estilo ~/.ssh: carpetas 700, archivos 600.
    static func secure() {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for case let url as URL in walker {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            try? fm.setAttributes([.posixPermissions: isDir ? 0o700 : 0o600], ofItemAtPath: url.path)
        }
    }
}

// MARK: - Backup

@MainActor
enum Backup {
    /// Preferencias de la app que se guardan en el backup.
    static let keys = ["icon", "profileIcons", "dimWhenDisconnected", "showLogs", "logsExpanded", "autoCheckUpdates", "profile", "browser", "browserProfile", "browserAskIfClosed", "autoReconnect", "preventSleep", "notchEnabled", "notchIdle", "notifyErrors", "loginOnExpiry", "loginHints", "closeLoginTab"]

    private static func ditto(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = args
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }

    static var defaultName: String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        return "openforti-backup-\(f.string(from: Date())).zip"
    }

    /// Crea un .zip con profiles/, icons/ y settings.json.
    static func create(at destination: URL) throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("openforti-backup-\(UUID().uuidString)/openforti", isDirectory: true)
        defer { try? fm.removeItem(at: staging.deletingLastPathComponent()) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for dir in [ConfigDir.profiles, ConfigDir.icons] where fm.fileExists(atPath: dir.path) {
            try fm.copyItem(at: dir, to: staging.appendingPathComponent(dir.lastPathComponent))
        }
        var settings: [String: Any] = ["app": "OpenForti Bar", "version": Updater.currentVersion, "created": ISO8601DateFormatter().string(from: Date())]
        var prefs: [String: Any] = [:]
        for key in keys { if let v = UserDefaults.standard.object(forKey: key) { prefs[key] = v } }
        settings["preferences"] = prefs
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
            .write(to: staging.appendingPathComponent("settings.json"))
        try? fm.removeItem(at: destination)
        guard ditto(["-c", "-k", "--keepParent", staging.path, destination.path]) else {
            throw NSError(domain: "Backup", code: 1, userInfo: [NSLocalizedDescriptionKey: "No se pudo crear el .zip"])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    /// Restaura un backup: reemplaza profiles/ e icons/ y aplica las preferencias.
    /// Antes guarda automáticamente un backup del estado actual en ~/.openforti/backups.
    static func restore(from zip: URL) throws -> URL {
        let fm = FileManager.default
        let safety = ConfigDir.backups.appendingPathComponent("antes-de-restaurar-" + defaultName.replacingOccurrences(of: "openforti-backup-", with: ""))
        try create(at: safety)
        let tmp = fm.temporaryDirectory.appendingPathComponent("openforti-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        guard ditto(["-x", "-k", zip.path, tmp.path]) else {
            throw NSError(domain: "Backup", code: 2, userInfo: [NSLocalizedDescriptionKey: "El archivo no es un .zip válido"])
        }
        let base = tmp.appendingPathComponent("openforti", isDirectory: true)
        guard fm.fileExists(atPath: base.appendingPathComponent("settings.json").path) else {
            throw NSError(domain: "Backup", code: 3, userInfo: [NSLocalizedDescriptionKey: "No es un backup de OpenForti Bar"])
        }
        for name in ["profiles", "icons"] {
            let src = base.appendingPathComponent(name), dst = ConfigDir.root.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path) else { continue }
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: src, to: dst)
        }
        if let data = try? Data(contentsOf: base.appendingPathComponent("settings.json")),
           let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let prefs = json["preferences"] as? [String: Any] {
            for (key, value) in prefs where keys.contains(key) { UserDefaults.standard.set(value, forKey: key) }
        }
        ConfigDir.secure()
        MenuBarIcon.clearCache()
        return safety
    }

    static var existing: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: ConfigDir.backups, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { $0.pathExtension == "zip" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

// MARK: - Perfiles de conexión (carpeta protegida del helper)

struct Profile: Identifiable, Hashable {
    let id: String
    let name: String
    let host: String
    let file: URL
}

enum ProfileStore {
    /// Copia protegida del helper; mientras no esté instalado, los perfiles originales.
    static var directory: URL {
        Helper.isInstalled ? Helper.base.appendingPathComponent("profiles", isDirectory: true) : Helper.sourceProfiles
    }

    static func load() -> [Profile] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "conf" }
            .compactMap { file -> Profile? in
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
                let id = file.deletingPathExtension().lastPathComponent
                let port = field("port", in: text).map { ":\($0)" } ?? ""
                return Profile(
                    id: id,
                    name: field("nombre", in: text, comment: true) ?? id,
                    host: (field("host", in: text) ?? "?") + port,
                    file: file)
            }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// Lee `clave = valor`, o `# clave: valor` cuando `comment` es true.
    private static func field(_ key: String, in text: String, comment: Bool = false) -> String? {
        for raw in text.split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if comment {
                guard line.hasPrefix("#") else { continue }
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            guard let sep = line.firstIndex(where: { $0 == "=" || $0 == ":" }),
                  line[..<sep].trimmingCharacters(in: .whitespaces) == key else { continue }
            return line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}

// MARK: - Estado

enum VPNState {
    case disconnected, waitingLogin, connecting, connected, disconnecting, external

    var title: String {
        switch self {
        case .disconnected: "Desconectado"
        case .waitingLogin: "Inicia sesión en el navegador…"
        case .connecting: "Conectando…"
        case .connected: "Conectado"
        case .disconnecting: "Desconectando…"
        case .external: "Conectado fuera de la app"
        }
    }

    var color: Color {
        switch self {
        case .connected, .external: .green
        case .disconnected: .secondary
        default: .orange
        }
    }

    /// Punto de estado sobre el logo en la barra; sin punto = desconectado.
    var dotColor: NSColor? {
        switch self {
        case .connected, .external: .systemGreen
        case .disconnected: nil
        default: .systemOrange
        }
    }
}

// MARK: - Íconos (configurables desde ⚙︎)

enum AppIcon: String, CaseIterable, Identifiable {
    case shield, utp, lockShield, network, key, bolt, globe, custom
    var id: String { rawValue }

    var title: String {
        switch self {
        case .shield: "Escudo"
        case .utp: "UTP"
        case .lockShield: "Candado"
        case .network: "Red"
        case .key: "Llave"
        case .bolt: "Túnel"
        case .globe: "Mundo"
        case .custom: "Personalizado"
        }
    }

    /// PNG incluido en la app, o símbolo del sistema (SF Symbols).
    private var resource: String? {
        switch self {
        case .shield: "openfortibar-logo"
        case .utp: "utp-logo"
        default: nil
        }
    }

    private var symbol: String? {
        switch self {
        case .lockShield: "lock.shield.fill"
        case .network: "network.badge.shield.half.filled"
        case .key: "key.fill"
        case .bolt: "bolt.horizontal.circle.fill"
        case .globe: "globe.americas.fill"
        default: nil
        }
    }

    var isSymbol: Bool { symbol != nil }

    static var customURL: URL { ConfigDir.icons.appendingPathComponent("custom-icon.png") }

    var image: NSImage? {
        if let resource { return Bundle.main.url(forResource: resource, withExtension: "png").flatMap(NSImage.init(contentsOf:)) }
        if let symbol {
            let config = NSImage.SymbolConfiguration(pointSize: 64, weight: .regular)
            return NSImage(systemSymbolName: symbol, accessibilityDescription: title)?.withSymbolConfiguration(config)
        }
        return NSImage(contentsOf: Self.customURL)
    }

    static var current: AppIcon {
        AppIcon(rawValue: UserDefaults.standard.string(forKey: "icon") ?? "") ?? .shield
    }

    /// Íconos por conexión, guardados como JSON {perfil: ícono} en la clave "profileIcons".
    static func decode(_ json: String) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(json.utf8))) ?? [:]
    }

    static func encode(_ map: [String: String]) -> String {
        (try? String(decoding: JSONEncoder().encode(map), as: UTF8.self)) ?? "{}"
    }

    /// Ícono de la conexión seleccionada; si no tiene uno propio, el ícono de la app.
    static func resolve(app: String, profileIcons: String, profile: String?) -> AppIcon {
        if let profile, let raw = decode(profileIcons)[profile], let icon = AppIcon(rawValue: raw) { return icon }
        return AppIcon(rawValue: app) ?? .shield
    }
}

@MainActor
enum MenuBarIcon {
    private static var cache: [String: NSImage] = [:]

    static func clearCache() { cache.removeAll() }

    static func image(for state: VPNState, icon: AppIcon, dim: Bool, dotFaded: Bool = false) -> NSImage {
        let key = "\(state)-\(icon.rawValue)-\(dim)-\(dotFaded)"
        if let cached = cache[key] { return cached }
        let logo = icon.image
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let fraction: CGFloat = dim && state == .disconnected ? 0.45 : 1
            let rect = NSRect(x: 1, y: 1, width: 16, height: 16)
            if icon.isSymbol, let logo {
                // Los símbolos se pintan con el color del texto de la barra (claro u oscuro).
                let tinted = NSImage(size: logo.size, flipped: false) { r in
                    logo.draw(in: r)
                    NSColor.labelColor.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: fraction)
            } else {
                logo?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: fraction)
            }
            if let dot = state.dotColor {
                let rect = NSRect(x: 10, y: 10, width: 7, height: 7)
                NSColor.white.setFill()
                NSBezierPath(ovalIn: rect).fill()
                (dotFaded ? dot.withAlphaComponent(0.25) : dot).setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            }
            return true
        }
        image.isTemplate = false
        cache[key] = image
        return image
    }
}

// MARK: - Aviso de suspensión (IOKit)

/// Avisa antes de que la Mac se suspenda y espera a que `willSleep` termine antes de permitirlo
/// (NSWorkspace.willSleepNotification no espera). Las constantes son iokit_common_msg(0x270/0x280).
final class SleepWatcher {
    private static let canSleep: natural_t = 0xE000_0270
    private static let willSleepMessage: natural_t = 0xE000_0280
    private var rootPort: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?
    private let willSleep: () -> Void

    init(willSleep: @escaping () -> Void) {
        self.willSleep = willSleep
        rootPort = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &port, { refcon, _, type, argument in
            guard let refcon else { return }
            Unmanaged<SleepWatcher>.fromOpaque(refcon).takeUnretainedValue().handle(type, argument)
        }, &notifier)
        if let port {
            CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
        }
    }

    private func handle(_ type: natural_t, _ argument: UnsafeMutableRawPointer?) {
        switch type {
        case Self.canSleep:
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))
        case Self.willSleepMessage:
            willSleep()
            IOAllowPowerChange(rootPort, Int(bitPattern: argument))
        default:
            break
        }
    }
}

// MARK: - Controlador

@MainActor
final class VPNController: ObservableObject {
    @Published var profiles: [Profile] = []
    @Published var selectedID: String {
        didSet { UserDefaults.standard.set(selectedID, forKey: "profile") }
    }
    @Published var launchAtLogin: Bool {
        didSet { LoginItem.set(launchAtLogin) }
    }
    @Published private(set) var state: VPNState = .disconnected
    @Published private(set) var logTail = ""
    @Published private(set) var interface: String?
    @Published private(set) var address: String?
    @Published private(set) var connectedSince: Date?
    @Published private(set) var lastError: String? {
        didSet { if let lastError, lastError != oldValue { History.event("error: \(lastError)") } }
    }
    /// La sesión del servidor expiró: hay que iniciar sesión de nuevo (el botón dice «Iniciar sesión»).
    @Published private(set) var sessionExpired = false
    /// Líneas del log del helper ya copiadas al historial (-1: aún no leído).
    private var logLineCount = -1
    private var logSize = 0
    /// Se avisó un problema con una notificación: al volver a conectar se avisa también.
    private var notifiedProblem = false
    /// Intento de reconexión automática en curso (0 = ninguno) y cuándo se lanza el siguiente.
    @Published private(set) var reconnectAttempt = 0
    @Published private(set) var reconnectAt: Date?
    static let reconnectDelays: [TimeInterval] = [3, 5, 10, 15, 20, 30, 30, 60, 60, 60, 120, 120, 300, 300]

    var logURL: URL { Helper.logURL }
    private var reconnectWork: DispatchWorkItem?
    private var sleepAssertion: IOPMAssertionID = 0
    private var wakeObserver: Any?
    private var sleepWatcher: SleepWatcher?
    /// El túnel se pausó antes de suspender y se reanudará con la misma sesión al despertar.
    @Published private(set) var pausedForSleep = false
    /// El login SAML en curso lo pidió el usuario (botón Conectar): solo entonces se abre el navegador.
    private var userInitiatedLogin = false

    private var starting = false
    private var stopping = false
    private var startRequestedAt: Date?
    private var loginURL: URL?
    private var timer: Timer?

    init() {
        selectedID = UserDefaults.standard.string(forKey: "profile") ?? ""
        // La primera vez, el ícono queda configurado para aparecer al iniciar sesión.
        // Solo abre la app: la VPN nunca se conecta sola.
        if !UserDefaults.standard.bool(forKey: "loginItemConfigured") {
            UserDefaults.standard.set(true, forKey: "loginItemConfigured")
            LoginItem.set(true)
        }
        launchAtLogin = LoginItem.isEnabled
        reloadProfiles()
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        // Antes de suspender: pausa el túnel sin cerrar la sesión. Al despertar: lo reanuda con esa sesión
        // a los pocos segundos (lo que tarda en volver la red).
        sleepWatcher = SleepWatcher { [weak self] in
            MainActor.assumeIsolated { self?.prepareForSleep() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.poll()
                if self.pausedForSleep && self.state == .disconnected {
                    self.reconnectAttempt = max(self.reconnectAttempt, 1)
                    self.scheduleReconnectWork(after: 3)
                } else if self.reconnectWork != nil {
                    self.scheduleReconnectWork(after: 5)
                }
            }
        }
    }

    var selected: Profile? { profiles.first { $0.id == selectedID } ?? profiles.first }

    func reloadProfiles() {
        profiles = ProfileStore.load()
        if !profiles.contains(where: { $0.id == selectedID }), let first = profiles.first {
            selectedID = first.id
        }
    }

    func connect() {
        guard let profile = selected, state == .disconnected else { return }
        cancelReconnect()
        userInitiatedLogin = true
        sessionExpired = false
        Notifier.shared.clear()
        guard Helper.isInstalled else {
            lastError = "Primero instala el helper (ver aviso arriba)."
            return
        }
        lastError = nil
        loginURL = nil
        starting = true
        state = .connecting
        History.separator("Conectar: \(profile.name) (\(profile.host))")
        // La app atiende la vuelta del login (127.0.0.1:8020) para mostrar su página y cerrar la pestaña;
        // openfortivpn escucha entonces en otro puerto. Un helper antiguo no lo admite: usa el 8020 él mismo.
        let launch: @MainActor (Bool) -> Void = { [weak self] relay in
            guard let self else { return }
            guard !self.stopping else { self.starting = false; return }
            Helper.run(["start", profile.id] + (relay ? [String(LoginRelay.helperPort)] : [])) { [weak self] error in
                guard let self else { return }
                self.starting = false
                if let error {
                    self.lastError = error
                    self.notify("No se pudo conectar la VPN", error)
                } else {
                    self.startRequestedAt = Date()
                    self.logLineCount = 0 // el helper vació el log
                    self.logSize = 0
                }
                self.poll()
            }
        }
        if Helper.isOutdated { launch(false) } else { LoginRelay.shared.start(launch) }
    }

    /// Notificación del sistema; se recuerda para avisar también cuando vuelva a conectar.
    private func notify(_ title: String, _ body: String, login: Bool = false) {
        notifiedProblem = true
        Notifier.shared.post(title, body, login: login)
    }

    /// El servidor ya no acepta la sesión guardada: se deja de reintentar y se pide iniciar sesión.
    private func handleSessionExpired() {
        reconnectWork?.cancel()
        reconnectWork = nil
        reconnectAt = nil
        reconnectAttempt = 0
        pausedForSleep = false
        sessionExpired = true
        lastError = "Tu sesión de la VPN expiró. Inicia sesión de nuevo."
        if UserDefaults.standard.bool(forKey: "loginOnExpiry") {
            notify("La sesión de la VPN expiró", "Abriendo el inicio de sesión en el navegador…")
            connect()
        } else {
            notify("La sesión de la VPN expiró", "Pulsa «Iniciar sesión» para volver a conectar.", login: true)
        }
    }

    /// Abre el login en el navegador, entrando directo con la cuenta de Microsoft configurada (si hay).
    private func openLogin(_ url: URL, ask: Bool) {
        let profile = selected?.id
        Task { @MainActor in
            let target = await LoginHint.resolve(url, profile: profile)
            if ask { Browser.openLogin(target) } else { Browser.open(target) }
        }
    }

    /// Copia al historial (~/.openforti/logs) las líneas nuevas del log del helper.
    private func recordHistory(_ log: String) {
        let size = log.utf8.count
        var lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        lines.removeLast() // vacía o a medio escribir
        if logLineCount < 0 {
            logLineCount = lines.count // al abrir la app no se duplica lo anterior
        } else {
            if size < logSize || lines.count < logLineCount { logLineCount = 0 } // log vaciado (conexión nueva)
            if lines.count > logLineCount { History.vpn(Array(lines[logLineCount...])) }
            logLineCount = lines.count
        }
        logSize = size
    }

    /// Tras reanudar con la sesión guardada, el helper (o openfortivpn) dejó constancia de que el servidor la rechazó.
    private static func sessionExpired(in log: String) -> Bool {
        guard let resume = log.range(of: "Reconectando con la sesión guardada", options: .backwards) else { return false }
        let after = log[resume.upperBound...]
        return after.contains("La sesión expiró en el servidor") || after.contains("Could not authenticate")
            || after.contains("Logged out.")
    }

    /// Cierra el túnel, incluido uno abierto fuera de la app (p. ej. `openforti-cli` en Terminal).
    func disconnect() {
        History.event("desconectar (pulsado en la app)")
        cancelReconnect()
        sessionExpired = false
        lastError = nil
        stopping = true
        state = .disconnecting
        Helper.run(["stop"]) { [weak self] error in
            guard let self else { return }
            if let error {
                self.stopping = false
                self.lastError = error
            }
            self.poll()
        }
    }

    /// Cierra la app; si hay un túnel abierto, primero lo desconecta.
    func quit() { stopTunnel { NSApp.terminate(nil) } }

    /// Desconecta el túnel si hay uno abierto y luego ejecuta `then`.
    func stopTunnel(then: @escaping @MainActor () -> Void) {
        guard state != .disconnected else { return then() }
        Helper.run(["stop"]) { _ in then() }
    }

    func reopenLogin() {
        if let loginURL { openLogin(loginURL, ask: false) }
    }

    func poll() {
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        recordHistory(log)
        var expired = false
        logTail = log.split(separator: "\n", omittingEmptySubsequences: false).suffix(300).joined(separator: "\n")
        let wasActive = [.waitingLogin, .connecting, .connected].contains(state)

        if Self.pgrep("-f", Helper.openfortivpn.path) {
            startRequestedAt = nil
            if log.contains("Tunnel is up and running") {
                if connectedSince == nil {
                    connectedSince = Date()
                    History.event("conectado")
                    if notifiedProblem {
                        notifiedProblem = false
                        Notifier.shared.post("VPN conectada de nuevo", selected.map { "Conexión: \($0.name)" } ?? "")
                    }
                }
                sessionExpired = false
                reconnectAttempt = 0
                pausedForSleep = false
                (interface, address) = Self.pppAddress() ?? (nil, nil)
                state = stopping ? .disconnecting : .connected
            } else {
                if loginURL == nil, let url = Self.authenticateURL(in: log) {
                    loginURL = url
                    // Solo se abre el navegador cuando el usuario pidió conectar, nunca en una reconexión.
                    if userInitiatedLogin { openLogin(url, ask: true) }
                    userInitiatedLogin = false
                }
                state = stopping ? .disconnecting : (loginURL != nil ? .waitingLogin : .connecting)
            }
        } else if starting {
            state = .connecting
        } else if let started = startRequestedAt, Date().timeIntervalSince(started) < 5 {
            state = .connecting
        } else {
            if wasActive && !stopping && pausedForSleep && reconnectAttempt == 0 {
                // Túnel pausado a propósito antes de suspender: sin error; se reanuda al despertar.
            } else if wasActive && !stopping && Self.sessionExpired(in: log) {
                expired = true
            } else if wasActive && !stopping {
                let wasConnected = state == .connected, wasRetrying = reconnectAttempt > 0
                let lastErrorLine = log.split(separator: "\n").last { $0.hasPrefix("ERROR:") }
                let error = lastErrorLine.map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
                    ?? (wasConnected ? "Se perdió la conexión." : "No se pudo conectar.")
                lastError = error
                // Reconecta si se cortó estando conectada o si falló un intento automático.
                if wasConnected || wasRetrying { scheduleReconnect() }
                let auto = UserDefaults.standard.object(forKey: "autoReconnect") as? Bool ?? true
                if pausedForSleep && reconnectWork != nil {
                    lastError = nil
                } else if !wasConnected && !wasRetrying {
                    notify("No se pudo conectar la VPN", error)
                } else if !auto {
                    notify("Se perdió la conexión VPN", error)
                } else if reconnectAttempt == 0 {
                    notify("No se pudo reconectar la VPN", lastError ?? error)
                } else if reconnectAttempt == 3 {
                    notify("La VPN se cortó y no logra reconectar", "\(error) Sigo intentando…")
                }
            }
            stopping = false
            startRequestedAt = nil
            connectedSince = nil
            interface = nil
            address = nil
            state = Self.pgrep("-x", "openfortivpn") ? .external : .disconnected
            if expired { handleSessionExpired() }
        }
        if LoginRelay.shared.isRunning && !starting && [.connected, .disconnected, .external].contains(state) {
            LoginRelay.shared.stop()
        }
        StatusItemTooltip.set("OpenForti Bar — \(statusTitle)")
        updateSleepAssertion()
    }

    // MARK: Reconexión automática y suspensión

    private func scheduleReconnect() {
        guard UserDefaults.standard.object(forKey: "autoReconnect") as? Bool ?? true else { return }
        guard reconnectAttempt < Self.reconnectDelays.count else {
            lastError = "No se pudo reconectar después de \(reconnectAttempt) intentos."
            reconnectAttempt = 0
            return
        }
        reconnectAttempt += 1
        scheduleReconnectWork(after: Self.reconnectDelays[reconnectAttempt - 1])
    }

    private func scheduleReconnectWork(after delay: TimeInterval) {
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reconnectNow() } }
        reconnectWork = work
        reconnectAt = Date().addingTimeInterval(delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func reconnectNow() {
        reconnectWork?.cancel()
        reconnectWork = nil
        reconnectAt = nil
        guard state == .disconnected else { return }
        // Siempre con la sesión guardada: una reconexión automática nunca abre el navegador.
        resumeSession()
    }

    func cancelReconnect() {
        reconnectWork?.cancel()
        reconnectWork = nil
        reconnectAt = nil
        reconnectAttempt = 0
        pausedForSleep = false
    }

    /// Llamado antes de suspender (la Mac espera a que termine): corta el túnel sin hacer logout
    /// para poder reanudarlo al despertar con la misma sesión.
    private func prepareForSleep() {
        guard state == .connected, UserDefaults.standard.object(forKey: "autoReconnect") as? Bool ?? true else { return }
        reconnectWork?.cancel()
        reconnectWork = nil
        reconnectAt = nil
        reconnectAttempt = 0
        pausedForSleep = true
        if !Helper.runSync(["suspend"]) { pausedForSleep = false } // helper antiguo o sin sesión: comportamiento normal
    }

    /// Reanuda el túnel con la sesión guardada (sin login). Si el servidor ya no la acepta, inicia sesión de nuevo.
    private func resumeSession() {
        lastError = nil
        loginURL = nil
        starting = true
        state = .connecting
        Helper.run(["resume"]) { [weak self] error in
            guard let self else { return }
            self.starting = false
            if let error, error.contains("sesión guardada") {
                // No hay sesión guardada (el servidor la cerró o la rechazó): se pide iniciar sesión.
                self.state = .disconnected
                self.handleSessionExpired()
            } else if let error {
                self.state = .disconnected
                self.lastError = error
                if self.reconnectAttempt > 0 { self.scheduleReconnect() }
            } else {
                self.startRequestedAt = Date()
            }
            self.poll()
        }
    }

    /// Estado para el ícono y los textos: mientras espera para reconectar se muestra como «conectando».
    var displayState: VPNState {
        state == .disconnected && (reconnectAt != nil || pausedForSleep) ? .connecting : state
    }

    var isReconnecting: Bool {
        (pausedForSleep || reconnectAttempt > 0) && [.disconnected, .connecting, .waitingLogin].contains(state)
            && displayState != .disconnected
    }

    var statusTitle: String { isReconnecting && displayState == .connecting ? "Reconectando…" : displayState.title }

    /// Mientras está conectada (y si la opción está activa) impide que la Mac se suspenda por inactividad.
    /// Cerrar la tapa o suspender a mano sigue suspendiendo.
    private func updateSleepAssertion() {
        let want = state == .connected && UserDefaults.standard.bool(forKey: "preventSleep")
        if want && sleepAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "OpenForti Bar: VPN conectada" as CFString, &sleepAssertion)
        } else if !want && sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }

    private static func authenticateURL(in log: String) -> URL? {
        guard let line = log.split(separator: "\n").first(where: { $0.contains("Authenticate at '") }),
              let start = line.range(of: "'"), let end = line.range(of: "'", options: .backwards),
              start.upperBound < end.lowerBound else { return nil }
        return URL(string: String(line[start.upperBound..<end.lowerBound]))
    }

    /// true si `pgrep <args>` encuentra algún proceso (incluidos los de root).
    private static func pgrep(_ args: String...) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-q"] + args
        process.standardOutput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static func pppAddress() -> (String, String)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("ppp"), let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            return (name, String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        return nil
    }
}

// MARK: - Tooltip del ícono

enum StatusItemTooltip {
    @MainActor static func set(_ text: String) {
        if let button = AppDelegate.shared?.statusItem?.button, button.toolTip != text { button.toolTip = text }
    }
}

// MARK: - Actualizaciones (último release de GitHub)

@MainActor
final class Updater: ObservableObject {
    static let repo = "SebastianEPH/OpenFortiBar"
    enum Status: Equatable { case idle, checking, upToDate, available(String), downloading, failed(String) }

    @Published var status: Status = .idle
    private var assetURL: URL?

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private struct Release: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        let tag_name: String
        let assets: [Asset]
    }

    /// Compara versiones "1.2.0" numéricamente; las de desarrollo cuentan como antiguas.
    static func isNewer(_ remote: String, than local: String) -> Bool {
        let parse = { (v: String) in v.split(separator: "-").first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? [] }
        let (r, l) = (parse(remote), parse(local))
        for i in 0..<max(r.count, l.count) {
            let (a, b) = (i < r.count ? r[i] : 0, i < l.count ? l[i] : 0)
            if a != b { return a > b }
        }
        return local.contains("-")
    }

    func check() {
        status = .checking
        Task {
            do {
                var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                let (data, _) = try await URLSession.shared.data(for: request)
                let release = try JSONDecoder().decode(Release.self, from: data)
                let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
                assetURL = release.assets.first { $0.name.hasSuffix(".zip") }?.browser_download_url
                status = Self.isNewer(version, than: Self.currentVersion) && assetURL != nil ? .available(version) : .upToDate
            } catch {
                status = .failed("No se pudo consultar GitHub")
            }
        }
    }

    /// Descarga el .zip, lo descomprime y reemplaza la app actual; luego la reabre.
    func install(beforeQuit: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void) {
        guard let assetURL else { return }
        status = .downloading
        Task {
            do {
                let (zip, _) = try await URLSession.shared.download(from: assetURL)
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("openfortibar-update-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", zip.path, dir.path]
                try unzip.run(); unzip.waitUntilExit()
                let newApp = dir.appendingPathComponent("OpenFortiBar.app")
                guard unzip.terminationStatus == 0, FileManager.default.fileExists(atPath: newApp.path) else {
                    status = .failed("El paquete descargado no es válido"); return
                }
                let target = Bundle.main.bundleURL.path
                let script = """
                while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.3; done
                rm -rf "\(target)" && ditto "\(newApp.path)" "\(target)"
                xattr -dr com.apple.quarantine "\(target)" 2>/dev/null
                open "\(target)"; rm -rf "\(dir.path)"
                """
                let relauncher = Process()
                relauncher.executableURL = URL(fileURLWithPath: "/bin/zsh")
                relauncher.arguments = ["-c", script]
                try relauncher.run()
                beforeQuit { NSApp.terminate(nil) }
            } catch {
                status = .failed("Error al descargar: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Configuración (⚙︎)

/// Campos editables de un perfil .conf; el resto de líneas se conserva tal cual.
struct ProfileForm: Equatable {
    var name = "", host = "", port = "", domains = "", setDNS = true

    init() {}
    init(text: String) {
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
                if let v = Self.value(body, "nombre", ":") { name = v }
                if let v = Self.value(body, "dns-domains", ":") { domains = v }
            } else {
                if let v = Self.value(line, "host", "=") { host = v }
                if let v = Self.value(line, "port", "=") { port = v }
                if let v = Self.value(line, "set-dns", "=") { setDNS = v != "0" }
            }
        }
    }

    private static func value(_ line: String, _ key: String, _ sep: Character) -> String? {
        guard let i = line.firstIndex(of: sep), line[..<i].trimmingCharacters(in: .whitespaces) == key else { return nil }
        return line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
    }

    /// Devuelve `text` con los campos del formulario puestos (reemplaza la línea o la agrega).
    func apply(to text: String) -> String {
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        func set(_ key: String, _ value: String, comment: Bool) {
            let match: (String) -> Bool = { raw in
                var l = raw.trimmingCharacters(in: .whitespaces)
                if comment { guard l.hasPrefix("#") else { return false }; l = l.dropFirst().trimmingCharacters(in: .whitespaces) }
                else if l.hasPrefix("#") { return false }
                guard let i = l.firstIndex(where: { $0 == "=" || $0 == ":" }) else { return false }
                return l[..<i].trimmingCharacters(in: .whitespaces) == key
            }
            let newLine = comment ? "# \(key): \(value)" : "\(key) = \(value)"
            if let i = lines.firstIndex(where: match) {
                if value.isEmpty { lines.remove(at: i) } else { lines[i] = newLine }
            } else if !value.isEmpty {
                if comment { lines.insert(newLine, at: lines.prefix { $0.hasPrefix("#") }.count) } else { lines.append(newLine) }
            }
        }
        set("nombre", name.trimmingCharacters(in: .whitespaces), comment: true)
        set("dns-domains", domains.trimmingCharacters(in: .whitespaces), comment: true)
        set("host", host.trimmingCharacters(in: .whitespaces), comment: false)
        set("port", port.trimmingCharacters(in: .whitespaces), comment: false)
        set("set-dns", setDNS ? "1" : "0", comment: false)
        return lines.joined(separator: "\n")
    }
}

/// Estado local de la UI (se evita `@State`, que con swiftc directo requiere el plugin de macros).
@MainActor
final class UIState: ObservableObject {
    @Published var showSettings = false
    @Published var editProfileID = ""
    @Published var editText = ""
    @Published var editSaved = ""
    @Published var form = ProfileForm()
    @Published var formSaved = ProfileForm()
    @Published var showRaw = false
    @Published var editMessage: String?
    @Published var editError = false
    @Published var applying = false
    private var observer: Any?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .panelDidClose, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showSettings = false; self?.backupMessage = nil }
        }
        qaObserver = NotificationCenter.default.addObserver(forName: .qaSettings, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.showSettings = note.object as? Bool ?? false }
        }
    }
    private var qaObserver: Any?
    @Published var customError: String?
    @Published var backupMessage: String?
    @Published var backupError = false
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, connection, appearance, backup
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "General"
        case .connection: "Conexión"
        case .appearance: "Personalización"
        case .backup: "Backup"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .connection: "network"
        case .appearance: "paintbrush"
        case .backup: "externaldrive"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var vpn: VPNController
    @AppStorage("icon") private var icon = AppIcon.shield.rawValue
    @AppStorage("dimWhenDisconnected") private var dim = true
    @AppStorage("showLogs") private var showLogs = true
    @AppStorage("autoCheckUpdates") private var autoCheckUpdates = true
    @AppStorage("profileIcons") private var profileIcons = "{}"
    @AppStorage("browser") private var browser = Browser.system.rawValue
    @AppStorage("browserProfile") private var browserProfile = ""
    @AppStorage("browserAskIfClosed") private var browserAskIfClosed = false
    @AppStorage("settingsTab") private var tab = SettingsTab.general.rawValue
    @AppStorage("autoReconnect") private var autoReconnect = true
    @AppStorage("preventSleep") private var preventSleep = false
    @AppStorage("notchEnabled") private var notchEnabled = true
    @AppStorage("notchIdle") private var notchIdle = true
    @AppStorage("notifyErrors") private var notifyErrors = true
    @AppStorage("loginOnExpiry") private var loginOnExpiry = false
    @AppStorage("loginHints") private var loginHints = "{}"
    @AppStorage("closeLoginTab") private var closeLoginTab = true
    @ObservedObject var ui: UIState
    @ObservedObject var updater: Updater
    @ObservedObject private var notifier = Notifier.shared

    private var updateRow: some View {
        HStack(spacing: 8) {
            Text("v\(Updater.currentVersion)").font(.caption).foregroundStyle(.secondary)
            switch updater.status {
            case .idle: EmptyView()
            case .checking: ProgressView().controlSize(.mini); Text("Buscando…").font(.caption)
            case .upToDate: Text("Estás en la última versión").font(.caption).foregroundStyle(.green)
            case .available(let v): Text("Nueva versión v\(v)").font(.caption).foregroundStyle(.orange)
            case .downloading: ProgressView().controlSize(.mini); Text("Actualizando…").font(.caption)
            case .failed(let m): Text(m).font(.caption).foregroundStyle(.red)
            }
            Spacer()
            if case .available = updater.status {
                Button("Actualizar ahora") { updater.install(beforeQuit: vpn.stopTunnel) }.buttonStyle(.borderedProminent)
            } else {
                Button("Buscar actualizaciones") { updater.check() }
                    .disabled(updater.status == .checking || updater.status == .downloading)
            }
        }
        .controlSize(.small)
    }

    private var backupSummary: String {
        let list = Backup.existing
        guard let last = list.first else { return "Incluye perfiles, certificados, íconos y preferencias. Aún no hay backups." }
        return "\(list.count) backup(s) en ~/.openforti/backups · último: \(last.lastPathComponent)"
    }

    private func createBackup(choose: Bool) {
        var dest = ConfigDir.backups.appendingPathComponent(Backup.defaultName)
        if choose {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = Backup.defaultName
            panel.allowedContentTypes = [.zip]
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { return }
            dest = url
        }
        do {
            try Backup.create(at: dest)
            ui.backupError = false
            ui.backupMessage = "Backup creado: \(dest.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))"
        } catch {
            ui.backupError = true
            ui.backupMessage = "Error: \(error.localizedDescription)"
        }
    }

    private func restoreBackup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.directoryURL = ConfigDir.backups
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let safety = try Backup.restore(from: url)
            vpn.reloadProfiles()
            ui.backupError = false
            ui.backupMessage = "Restaurado. Estado anterior guardado en \(safety.lastPathComponent). Para aplicar los perfiles, pulsa «Guardar y aplicar» en Conexión."
        } catch {
            ui.backupError = true
            ui.backupMessage = "Error: \(error.localizedDescription)"
        }
    }

    private func hintBinding(_ id: String) -> Binding<String> {
        Binding(
            get: { AppIcon.decode(loginHints)[id] ?? "" },
            set: { value in
                var map = AppIcon.decode(loginHints)
                let value = value.trimmingCharacters(in: .whitespaces)
                map[id] = value.isEmpty ? nil : value
                loginHints = AppIcon.encode(map)
            }
        )
    }

    private func profileBinding(_ id: String) -> Binding<String> {
        Binding(
            get: { AppIcon.decode(profileIcons)[id] ?? "" },
            set: { value in
                var map = AppIcon.decode(profileIcons)
                map[id] = value.isEmpty ? nil : value
                profileIcons = AppIcon.encode(map)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { ui.showSettings = false } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                Text("Configuración").font(.headline)
                Spacer()
            }
            tabBar
            Divider()
            switch SettingsTab(rawValue: tab) ?? .general {
            case .general: generalTab
            case .connection: connectionTab
            case .appearance: appearanceTab
            case .backup: backupTab
            }
        }
        .toggleStyle(.checkbox)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { item in
                let active = tab == item.rawValue
                Button { tab = item.rawValue } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.symbol).font(.system(size: 16)).frame(height: 18)
                        Text(item.title).font(.caption2).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                    .background(active ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private var generalTab: some View {
        Text("Inicio").font(.subheadline.bold())
        Toggle("Abrir al iniciar sesión", isOn: $vpn.launchAtLogin)
        Toggle("Mostrar logs en el panel", isOn: $showLogs)

        Divider()
        Text("Avisos y errores").font(.subheadline.bold())
        Toggle("Notificarme si no conecta, se corta o expira la sesión", isOn: $notifyErrors)
        if notifyErrors && !notifier.authorized {
            Label("macOS tiene desactivados los avisos de OpenForti Bar: llegan sin el botón «Iniciar sesión». Actívalos en Ajustes → Notificaciones → OpenForti Bar.",
                  systemImage: "bell.slash.fill")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .onAppear { notifier.refreshAuthorization() }
        }
        HStack {
            Button("Probar aviso") {
                Notifier.shared.post("OpenForti Bar", "Así se verán los avisos de la VPN.")
            }
            Button("Ajustes de notificaciones…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
            }
        }
        .controlSize(.small)
        HStack {
            Button("Abrir historial") { History.open() }
            Button { NSWorkspace.shared.activateFileViewerSelecting([History.file]) } label: { Image(systemName: "folder") }
                .help("Mostrar en Finder")
            Text("Todo lo que pasa con la VPN, con fecha y hora, en ~/.openforti/logs.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)

        Divider()
        Text("Actualizaciones").font(.subheadline.bold())
        updateRow
        Toggle("Buscar actualizaciones al abrir el panel", isOn: $autoCheckUpdates)
    }

    @ViewBuilder private var connectionTab: some View {
        Text("Perfil de conexión").font(.subheadline.bold())
        connectionEditor

        Divider()
        Text("Navegador para el login").font(.subheadline.bold())
        browserSection

        Divider()
        Text("Suspensión y cortes").font(.subheadline.bold())
        Toggle("Reconectar automáticamente si la conexión se corta", isOn: $autoReconnect)
        Toggle("Evitar que la Mac se suspenda sola mientras está conectada", isOn: $preventSleep)
        Toggle("Si la sesión expira, abrir el inicio de sesión automáticamente", isOn: $loginOnExpiry)
        Text("La VPN no puede seguir abierta mientras la Mac está suspendida (tampoco al cerrar la tapa). Al despertar se reconecta sola; si tu sesión de Microsoft sigue abierta en el navegador, normalmente el login se completa sin pedirte nada.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var appearanceTab: some View {
        Text("Ícono de la app").font(.subheadline.bold())
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
            ForEach(AppIcon.allCases) { option in
                Button { select(option) } label: {
                    VStack(spacing: 4) {
                        Group {
                            if let image = option.image {
                                Image(nsImage: image).resizable().scaledToFit()
                                    .foregroundStyle(.primary)
                            } else {
                                Image(systemName: "plus.square.dashed").resizable().scaledToFit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 30, height: 30)
                        Text(option.title).font(.caption2).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(6)
                    .background(icon == option.rawValue ? Color.accentColor.opacity(0.2) : .clear,
                                in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .stroke(icon == option.rawValue ? Color.accentColor : .secondary.opacity(0.3)))
                }
                .buttonStyle(.plain)
            }
        }
        HStack {
            Button("Elegir imagen…") { pickCustom() }
            if let customError = ui.customError { Text(customError).font(.caption).foregroundStyle(.red) }
        }
        .controlSize(.small)
        Toggle("Atenuar el ícono cuando está desconectado", isOn: $dim)

        Divider()
        Text("Isla en el notch").font(.subheadline.bold())
        Toggle("Mostrar avisos arriba (conectado, reconectando, desconectado)", isOn: $notchEnabled)
        Toggle("Indicador permanente junto al notch mientras está conectado", isOn: $notchIdle)
            .disabled(!notchEnabled)
        Text("En pantallas sin notch, la isla aparece arriba al centro.")
            .font(.caption).foregroundStyle(.secondary)

        if !vpn.profiles.isEmpty {
            Divider()
            Text("Ícono por conexión").font(.subheadline.bold())
            Text("Al seleccionar una conexión en el panel, la barra muestra su ícono.")
                .font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(vpn.profiles) { profile in
                    GridRow {
                        Text(profile.name).lineLimit(1)
                        Picker("", selection: profileBinding(profile.id)) {
                            Text("Igual que la app").tag("")
                            Divider()
                            ForEach(AppIcon.allCases.filter { $0 != .custom || $0.image != nil }) {
                                Text($0.title).tag($0.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 170)
                    }
                }
            }
        }
    }

    @ViewBuilder private var backupTab: some View {
        Text("Backup").font(.subheadline.bold())
        Text("Incluye perfiles, certificados, íconos y preferencias en un .zip.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("Crear backup") { createBackup(choose: false) }
            Button("Guardar en…") { createBackup(choose: true) }
            Button("Restaurar…") { restoreBackup() }
            Button { NSWorkspace.shared.open(ConfigDir.root) } label: { Image(systemName: "folder") }
                .help("Abrir ~/.openforti")
        }
        .controlSize(.small)
        if let message = ui.backupMessage {
            Text(message).font(.caption).foregroundStyle(ui.backupError ? .red : .green)
                .textSelection(.enabled)
        } else {
            Text(backupSummary).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var browserSection: some View {
        let current = Browser(rawValue: browser) ?? .system
        let options = Browser.installed
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Navegador").foregroundStyle(.secondary)
                Picker("", selection: Binding(get: { browser }, set: { browser = $0; browserProfile = "" })) {
                    ForEach(options) { Text($0.displayName).tag($0.rawValue) }
                    if !options.contains(current) { Text("\(current.title) (no instalado)").tag(current.rawValue) }
                }
                .labelsHidden()
                .frame(maxWidth: 240, alignment: .leading)
            }
            if current.supportsProfiles {
                let profiles = current.profiles
                GridRow {
                    Text("Perfil").foregroundStyle(.secondary)
                    Picker("", selection: $browserProfile) {
                        Text("El último perfil que usaste en \(current.title)").tag("")
                        if !profiles.isEmpty { Divider() }
                        ForEach(profiles) { Text($0.name).tag($0.id) }
                        if !browserProfile.isEmpty && !profiles.contains(where: { $0.id == browserProfile }) {
                            Text("\(browserProfile) (no encontrado)").tag(browserProfile)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240, alignment: .leading)
                }
            }
            if let profile = vpn.selected {
                GridRow {
                    Text("Cuenta").foregroundStyle(.secondary)
                    TextField("tu.correo@empresa.com", text: hintBinding(profile.id))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                        .help("Correo de Microsoft con el que entrar en \(profile.name)")
                }
                GridRow {
                    Text("")
                    Text("Si tienes varias cuentas de Microsoft abiertas, entra directo con esta en vez de mostrarte la lista (para \(profile.name)).")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 240, alignment: .leading)
                }
            }
        }
        Toggle("Cerrar la pestaña del login al terminar", isOn: $closeLoginTab)
        if current != .system {
            Toggle("Si \(current.title) no está abierto, preguntar antes de abrirlo", isOn: $browserAskIfClosed)
            if !current.supportsProfiles {
                Text("\(current.title) no permite elegir el perfil desde otra app; se usa el que tenga abierto.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        HStack {
            Button("Probar") { Browser.open(URL(string: "https://example.com")!) }
                .help("Abre una página de prueba con el navegador y perfil elegidos")
            Text("Aquí se abrirá la página de inicio de sesión (SSO/SAML).").font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)
    }

    @ViewBuilder private var connectionEditor: some View {
        if vpn.profiles.isEmpty {
            Text("No hay conexiones en ~/.openforti/profiles.").font(.caption).foregroundStyle(.secondary)
        } else {
            Picker("Perfil", selection: Binding(get: { ui.editProfileID }, set: { loadProfile($0) })) {
                ForEach(vpn.profiles) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .frame(maxWidth: 200, alignment: .leading)
            .onAppear { if ui.editProfileID.isEmpty { loadProfile(vpn.selectedID) } }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Nombre").foregroundStyle(.secondary)
                    TextField("UTP", text: $ui.form.name)
                }
                GridRow {
                    Text("Servidor").foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("vpn.empresa.com", text: $ui.form.host)
                        Text(":").foregroundStyle(.secondary)
                        TextField("443", text: $ui.form.port).frame(width: 60)
                    }
                }
                GridRow {
                    Text("Dominios").foregroundStyle(.secondary)
                    TextField("empresa.com intranet.local", text: $ui.form.domains)
                        .help("Dominios que se resuelven con el DNS de la VPN, separados por espacio")
                }
                GridRow {
                    Text("")
                    Toggle("Usar el DNS de la VPN", isOn: $ui.form.setDNS)
                }
            }
            .textFieldStyle(.roundedBorder)
            .disabled(ui.showRaw)

            DisclosureGroup("Avanzado", isExpanded: Binding(get: { ui.showRaw }, set: { toggleRaw($0) })) {
                TextEditor(text: $ui.editText)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(height: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.3)))
            }
            .font(.caption)

            HStack {
                Button("Guardar") { saveProfile() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasChanges || ui.applying)
                Button("Descartar") { loadProfile(ui.editProfileID) }
                    .disabled(!hasChanges || ui.applying)
                if ui.applying { ProgressView().controlSize(.mini) }
            }
            .controlSize(.small)
            if let message = ui.editMessage {
                Text(message).font(.caption).foregroundStyle(ui.editError ? .red : .green).textSelection(.enabled)
            }
        }
    }

    private var hasChanges: Bool { ui.form != ui.formSaved || ui.editText != ui.editSaved }

    private func sourceFile(_ id: String) -> URL { Helper.sourceProfiles.appendingPathComponent("\(id).conf") }

    private func loadProfile(_ id: String) {
        let id = vpn.profiles.contains { $0.id == id } ? id : (vpn.profiles.first?.id ?? "")
        ui.editProfileID = id
        ui.editText = (try? String(contentsOf: sourceFile(id), encoding: .utf8)) ?? ""
        ui.editSaved = ui.editText
        ui.form = ProfileForm(text: ui.editText)
        ui.formSaved = ui.form
        ui.showRaw = false
        ui.editMessage = nil
    }

    /// Al abrir "Avanzado" el texto refleja el formulario; al cerrarlo, el formulario refleja el texto.
    private func toggleRaw(_ open: Bool) {
        if open { ui.editText = ui.form.apply(to: ui.editText) } else { ui.form = ProfileForm(text: ui.editText) }
        ui.showRaw = open
    }

    private func saveProfile() {
        let text = ui.showRaw ? ui.editText : ui.form.apply(to: ui.editText)
        let file = sourceFile(ui.editProfileID)
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            ui.editError = true; ui.editMessage = "No se pudo guardar: \(error.localizedDescription)"; return
        }
        ui.applying = true
        ui.editMessage = nil
        Helper.importProfiles { error in
            ui.applying = false
            vpn.reloadProfiles()
            if let error {
                ui.editError = true; ui.editMessage = "Guardado, pero no se aplicó: \(error)"
            } else {
                let id = ui.editProfileID
                loadProfile(id)
                ui.editError = false; ui.editMessage = "Guardado. Se usará en la próxima conexión."
            }
        }
    }

    private func select(_ option: AppIcon) {
        if option == .custom && option.image == nil { return pickCustom() }
        icon = option.rawValue
        MenuBarIcon.clearCache()
    }

    /// Copia la imagen elegida a Application Support para que no dependa del archivo original.
    private func pickCustom() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url, let image = NSImage(contentsOf: url),
              let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { return }
        do {
            try FileManager.default.createDirectory(at: AppIcon.customURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: AppIcon.customURL)
            ui.customError = nil
            icon = AppIcon.custom.rawValue
            MenuBarIcon.clearCache()
        } catch {
            ui.customError = "No se pudo guardar la imagen"
        }
    }
}

// MARK: - Navegador para el login SAML

/// Navegadores soportados. Los basados en Chromium permiten elegir el perfil (`--profile-directory`).
enum Browser: String, CaseIterable, Identifiable {
    case system = "", safari, chrome, edge, brave, chromium, vivaldi, arc, firefox
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "Predeterminado del sistema"
        case .safari: "Safari"
        case .chrome: "Google Chrome"
        case .edge: "Microsoft Edge"
        case .brave: "Brave"
        case .chromium: "Chromium"
        case .vivaldi: "Vivaldi"
        case .arc: "Arc"
        case .firefox: "Firefox"
        }
    }

    var bundleID: String? {
        switch self {
        case .system: nil
        case .safari: "com.apple.Safari"
        case .chrome: "com.google.Chrome"
        case .edge: "com.microsoft.edgemac"
        case .brave: "com.brave.Browser"
        case .chromium: "org.chromium.Chromium"
        case .vivaldi: "com.vivaldi.Vivaldi"
        case .arc: "company.thebrowser.Browser"
        case .firefox: "org.mozilla.firefox"
        }
    }

    /// Carpeta de datos (donde está "Local State") de los navegadores Chromium que aceptan --profile-directory.
    private var chromiumDataDir: URL? {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        switch self {
        case .chrome: return base.appendingPathComponent("Google/Chrome")
        case .edge: return base.appendingPathComponent("Microsoft Edge")
        case .brave: return base.appendingPathComponent("BraveSoftware/Brave-Browser")
        case .chromium: return base.appendingPathComponent("Chromium")
        case .vivaldi: return base.appendingPathComponent("Vivaldi")
        default: return nil
        }
    }

    var supportsProfiles: Bool { chromiumDataDir != nil }

    var appURL: URL? {
        guard let bundleID else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    var isInstalled: Bool { self == .system || appURL != nil }

    var isRunning: Bool {
        guard let bundleID else { return true }
        return !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Nombre a mostrar: para "Predeterminado" incluye cuál es (p. ej. "Predeterminado del sistema (Safari)").
    var displayName: String {
        guard self == .system else { return title }
        if let probe = URL(string: "https://example.com"),
           let app = NSWorkspace.shared.urlForApplication(toOpen: probe) {
            return "\(title) (\(app.deletingPathExtension().lastPathComponent))"
        }
        return title
    }

    static var installed: [Browser] { allCases.filter(\.isInstalled) }

    static var selected: Browser { Browser(rawValue: UserDefaults.standard.string(forKey: "browser") ?? "") ?? .system }

    struct Profile: Identifiable, Hashable { let id: String; let name: String }

    /// Perfiles leídos de "Local State" (profile.info_cache): id = carpeta ("Default", "Profile 1"), name = nombre visible.
    var profiles: [Profile] {
        guard let dir = chromiumDataDir,
              let data = try? Data(contentsOf: dir.appendingPathComponent("Local State")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = json["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: [String: Any]]
        else { return [] }
        return cache.map { key, info in
            let name = (info["name"] as? String) ?? key
            let account = (info["user_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Profile(id: key, name: account.map { "\(name) — \($0)" } ?? name)
        }
        .sorted { a, b in
            if a.id == "Default" { return true }
            if b.id == "Default" { return false }
            return a.id.localizedStandardCompare(b.id) == .orderedAscending
        }
    }

    /// Abre `url` con el navegador y perfil configurados. Si el navegador elegido no está instalado, usa el predeterminado.
    @MainActor static func open(_ url: URL) {
        let browser = selected
        guard browser != .system, let app = browser.appURL else {
            NSWorkspace.shared.open(url); return
        }
        let profile = UserDefaults.standard.string(forKey: "browserProfile") ?? ""
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if browser.supportsProfiles, !profile.isEmpty {
            // Una instancia nueva le pasa los argumentos a la que ya está abierta (o la abre si no lo está).
            config.createsNewApplicationInstance = true
            config.arguments = ["--profile-directory=\(profile)", url.absoluteString]
            NSWorkspace.shared.openApplication(at: app, configuration: config) { _, error in
                if error != nil { DispatchQueue.main.async { NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) } }
            }
        } else {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: config)
        }
    }

    /// Navegador que de verdad abre las páginas (el elegido, o el predeterminado del sistema).
    static var effectiveBundleID: String? {
        if let id = selected.bundleID, selected.appURL != nil { return id }
        guard let probe = URL(string: "https://example.com"), let app = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return nil }
        return Bundle(url: app)?.bundleIdentifier
    }

    /// Cierra la pestaña de vuelta del login (127.0.0.1:8020) con AppleScript: una página no puede cerrar
    /// una pestaña que no abrió ella misma. macOS pide permiso la primera vez («controlar Google Chrome»).
    /// Firefox no lo permite; ahí la página queda con su aviso.
    @MainActor static func closeLoginTab(after delay: TimeInterval) {
        guard LoginPage.autoClose, let id = effectiveBundleID,
              id != "org.mozilla.firefox",
              !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return }
        let prefix = "http://127.0.0.1:\(LoginRelay.publicPort)"
        let script = """
        tell application id "\(id)"
          repeat with w in every window
            try
              set n to count of tabs of w
              repeat with i from n to 1 by -1
                if (URL of tab i of w) starts with "\(prefix)" then close tab i of w
              end repeat
            end try
          end repeat
        end tell
        """
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.3) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            process.standardOutput = FileHandle.nullDevice
            let stderr = Pipe()
            process.standardError = stderr
            process.terminationHandler = { p in
                guard p.terminationStatus != 0 else { return }
                let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                Task { @MainActor in History.event("no se pudo cerrar la pestaña del login: \(message.trimmingCharacters(in: .whitespacesAndNewlines))") }
            }
            try? process.run()
        }
    }

    /// Abre la URL de login respetando la opción "si no está abierto": abrirlo directamente o preguntar antes.
    @MainActor static func openLogin(_ url: URL) {
        let browser = selected
        guard browser != .system, browser.appURL != nil, !browser.isRunning,
              UserDefaults.standard.bool(forKey: "browserAskIfClosed") else { return open(url) }
        // Se muestra después del ciclo actual para no bloquear el poll que detectó la URL.
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "\(browser.title) no está abierto"
            alert.informativeText = "OpenForti Bar necesita abrir la página de inicio de sesión de la VPN. ¿Quieres abrir \(browser.title)?"
            alert.addButton(withTitle: "Abrir \(browser.title)")
            alert.addButton(withTitle: "Usar el predeterminado")
            alert.addButton(withTitle: "Cancelar")
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn: open(url)
            case .alertSecondButtonReturn: NSWorkspace.shared.open(url)
            default: break // Se puede reabrir con «Abrir de nuevo» en el panel.
            }
        }
    }
}

// MARK: - Notificaciones

/// Avisos del sistema cuando algo falla (o la sesión expira) aunque el panel esté cerrado.
@MainActor
final class Notifier: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    /// macOS permite los avisos de la app. Si no, se usa `display notification` (sin botón) como respaldo.
    @Published private(set) var authorized = true
    nonisolated static let loginCategory = "openfortibar.login"
    nonisolated static let loginAction = "openfortibar.login.action"
    /// Pulsar «Iniciar sesión» en el aviso de sesión expirada.
    var onLogin: (() -> Void)?
    /// Pulsar el aviso: abre el panel.
    var onOpen: (() -> Void)?

    static var enabled: Bool { UserDefaults.standard.object(forKey: "notifyErrors") as? Bool ?? true }

    func setup() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let login = UNNotificationAction(identifier: Self.loginAction, title: "Iniciar sesión", options: [.foreground])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.loginCategory, actions: [login], intentIdentifiers: [])])
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            let detail = error.map { " (\($0.localizedDescription))" } ?? ""
            Task { @MainActor in
                Notifier.shared.authorized = granted
                History.event("notificaciones \(granted ? "permitidas" : "no permitidas por macOS")\(detail)")
            }
        }
    }

    /// Un solo aviso a la vez: cada uno reemplaza al anterior para no acumularlos.
    func post(_ title: String, _ body: String, login: Bool = false) {
        History.event("aviso: \(title) — \(body)")
        guard Self.enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if login { content.categoryIdentifier = Self.loginCategory }
        // Sin permiso, macOS descarta el aviso sin dar error: se consulta antes y, si no hay, se usa el respaldo.
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let ok = (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional)
                && settings.alertSetting != .disabled
            Task { @MainActor in
                Notifier.shared.authorized = ok
                guard ok else { return Notifier.fallback(title, body) }
                center.add(UNNotificationRequest(identifier: "openfortibar.status", content: content, trigger: nil)) { error in
                    guard error != nil else { return }
                    Task { @MainActor in Notifier.fallback(title, body) }
                }
            }
        }
    }

    /// Respaldo cuando macOS no deja avisar a la app: notificación de AppleScript (sin botones).
    private static func fallback(_ title: String, _ body: String) {
        let quote = { (s: String) in "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "display notification \(quote(body)) with title \(quote(title)) subtitle \"OpenForti Bar\" sound name \"Funk\""]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// Vuelve a consultar el permiso (por si se activó en Ajustes).
    func refreshAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let ok = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            Task { @MainActor in Notifier.shared.authorized = ok }
        }
    }

    func clear() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["openfortibar.status"])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let login = response.actionIdentifier == Self.loginAction
            || (response.actionIdentifier == UNNotificationDefaultActionIdentifier
                && response.notification.request.content.categoryIdentifier == Self.loginCategory)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { login ? self.onLogin?() : self.onOpen?() }
        }
        completionHandler()
    }
}

// MARK: - Historial (~/.openforti/logs)

/// El log del helper se vacía en cada conexión; aquí se guarda todo, con fecha y hora, para poder revisar
/// después los errores (~/.openforti/logs/historial.log, rota a historial.1.log al pasar de 5 MB).
@MainActor
enum History {
    static let dir = ConfigDir.root.appendingPathComponent("logs", isDirectory: true)
    static let file = dir.appendingPathComponent("historial.log")
    private static let maxSize = 5_000_000
    private static let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()

    static func event(_ text: String) { append(["[app] \(text)"]) }

    /// Abre el historial en la app de texto predeterminada (Consola/TextEdit).
    static func open() {
        if !FileManager.default.fileExists(atPath: file.path) { event("historial creado") }
        NSWorkspace.shared.open(file)
    }

    /// Líneas nuevas del log de openfortivpn (sin la lista de rutas, que no aporta).
    static func vpn(_ lines: [Substring]) {
        append(lines.filter { !$0.hasPrefix("add net ") && !$0.hasPrefix("add host ") && !$0.isEmpty }.map(String.init))
    }

    static func separator(_ text: String) { append(["", "──────── \(text) ────────"]) }

    private static func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > maxSize {
            let old = dir.appendingPathComponent("historial.1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: file, to: old)
        }
        let stamp = formatter.string(from: Date())
        let text = lines.map { $0.isEmpty || $0.hasPrefix("────") ? $0 : "[\(stamp)] \($0)" }.joined(separator: "\n") + "\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: file)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}

// MARK: - Cuenta de Microsoft para el login (login_hint)

/// Correo con el que entrar en cada conexión. Microsoft lo usa para ir directo a esa cuenta en lugar de
/// mostrar la lista de cuentas abiertas en el navegador. Se guarda como JSON {perfil: correo} en "loginHints".
@MainActor
enum LoginHint {
    static func get(_ profile: String?) -> String {
        guard let profile else { return "" }
        return AppIcon.decode(UserDefaults.standard.string(forKey: "loginHints") ?? "{}")[profile] ?? ""
    }

    static func set(_ email: String, for profile: String) {
        var map = AppIcon.decode(UserDefaults.standard.string(forKey: "loginHints") ?? "{}")
        let email = email.trimmingCharacters(in: .whitespaces)
        map[profile] = email.isEmpty ? nil : email
        UserDefaults.standard.set(AppIcon.encode(map), forKey: "loginHints")
    }

    /// La URL de login del gateway (…/remote/saml/start) solo responde con un script que redirige a Microsoft.
    /// Se lee esa redirección y se le agrega `login_hint`. Si algo falla, se abre la URL original.
    static func resolve(_ url: URL, profile: String?) async -> URL {
        let email = get(profile)
        guard !email.isEmpty else { return url }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let html = String(data: data, encoding: .utf8),
              let start = html.range(of: "window.location='") ?? html.range(of: "window.location=\""),
              let end = html[start.upperBound...].firstIndex(where: { $0 == "'" || $0 == "\"" }),
              var components = URLComponents(string: String(html[start.upperBound..<end])),
              let host = components.host, host.hasSuffix("microsoftonline.com") || host.hasSuffix("microsoft.com")
        else {
            History.event("no se pudo preparar el login con la cuenta \(email); se abre la página normal")
            return url
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~@")
        let value = email.addingPercentEncoding(withAllowedCharacters: allowed) ?? email
        components.percentEncodedQuery = (components.percentEncodedQuery.map { $0 + "&" } ?? "") + "login_hint=\(value)"
        return components.url ?? url
    }
}

// MARK: - Página de vuelta del login (127.0.0.1:8020)

/// Microsoft devuelve el navegador a http://127.0.0.1:8020/?id=… La app atiende ese puerto, le pasa el id a
/// openfortivpn (que escucha en `helperPort`) y muestra su propia página. Luego cierra esa pestaña.
@MainActor
final class LoginRelay {
    static let shared = LoginRelay()
    static let publicPort: UInt16 = 8020
    static let helperPort: UInt16 = 18020
    private var listener: NWListener?
    /// Solo para QA: no se apaga solo al ver la VPN conectada.
    var keepAlive = false

    var isRunning: Bool { listener != nil && !keepAlive }

    /// Empieza a escuchar; `ready` dice si se pudo (si no, openfortivpn usará el 8020 como siempre).
    func start(_ ready: @escaping @MainActor (Bool) -> Void) {
        if listener != nil { return ready(true) }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.publicPort)!)
        guard let listener = try? NWListener(using: params) else { return ready(false) }
        var answered = false
        let answer: @MainActor (Bool) -> Void = { ok in
            guard !answered else { return }
            answered = true
            ready(ok)
        }
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: answer(true)
                case .failed(let error), .waiting(let error):
                    History.event("no se pudo escuchar en 127.0.0.1:\(Self.publicPort): \(error)")
                    self?.stop()
                    answer(false)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { Self.serve(connection) }
        }
        self.listener = listener
        listener.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { answer(listener.state == .ready) }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private static func serve(_ connection: NWConnection) {
        connection.start(queue: .main)
        read(connection, Data())
    }

    private static func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
            MainActor.assumeIsolated {
                var buffer = buffer
                if let data { buffer.append(data) }
                let complete = buffer.range(of: Data("\r\n\r\n".utf8)) != nil
                if !complete && !done && error == nil && buffer.count < 65536 { return read(connection, buffer) }
                let firstLine = String(decoding: buffer.prefix { $0 != 13 && $0 != 10 }, as: UTF8.self)
                let parts = firstLine.split(separator: " ")
                let path = parts.count > 1 ? String(parts[1]) : "/"
                if path.hasPrefix("/?") && path.contains("id=") {
                    forward(path) { error in
                        if let error { History.event("el login no llegó a openfortivpn: \(error)") }
                        let shown = error.map { _ in "La VPN ya no estaba esperando este inicio de sesión (quizá se canceló o expiró)." }
                        respond(connection, status: "200 OK", html: LoginPage.html(error: shown))
                        if error == nil { Browser.closeLoginTab(after: LoginPage.closeDelay) }
                    }
                } else if path.hasPrefix("/favicon") {
                    respond(connection, status: "404 Not Found", html: "")
                } else {
                    respond(connection, status: "200 OK", html: LoginPage.html(error: "Esta página solo se usa al volver del inicio de sesión."))
                }
            }
        }
    }

    private static func respond(_ connection: NWConnection, status: String, html: String) {
        let body = Data(html.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Reenvía `GET <path>` a openfortivpn y devuelve nil si respondió 200.
    private static func forward(_ path: String, completion: @escaping @MainActor (String?) -> Void) {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: helperPort)!, using: .tcp)
        var finished = false
        let finish: @MainActor (String?) -> Void = { error in
            guard !finished else { return }
            finished = true
            connection.cancel()
            completion(error)
        }
        var response = Data()
        func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
                MainActor.assumeIsolated {
                    if let data { response.append(data) }
                    if done || error != nil || response.range(of: Data("</html>".utf8)) != nil {
                        let line = String(decoding: response.prefix { $0 != 13 && $0 != 10 }, as: UTF8.self)
                        finish(line.contains(" 200") ? nil : (line.isEmpty ? "openfortivpn no respondió" : line))
                    } else {
                        receive()
                    }
                }
            }
        }
        connection.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                switch state {
                case .ready:
                    let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(helperPort)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
                    receive()
                case .failed(let error), .waiting(let error):
                    finish("no se pudo contactar a openfortivpn (\(error.localizedDescription))")
                default: break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { finish("openfortivpn tardó demasiado en responder") }
    }
}

/// Página que ve el usuario al terminar el login en el navegador.
@MainActor
enum LoginPage {
    static let closeDelay: TimeInterval = 3
    static var autoClose: Bool { UserDefaults.standard.object(forKey: "closeLoginTab") as? Bool ?? true }

    /// Ícono actual de la app (el de la conexión elegida), en PNG pequeño para incrustarlo.
    private static var logo: String {
        let icon = AppIcon.resolve(app: UserDefaults.standard.string(forKey: "icon") ?? AppIcon.shield.rawValue,
                                   profileIcons: UserDefaults.standard.string(forKey: "profileIcons") ?? "{}",
                                   profile: UserDefaults.standard.string(forKey: "profile"))
        guard let image = icon.image ?? AppIcon.shield.image else { return "" }
        let size = 96
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return "" }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return "" }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    static func html(error: String?) -> String {
        let ok = error == nil
        let seconds = Int(closeDelay)
        let accent = ok ? "#34c759" : "#ff3b30"
        let glyph = ok ? "<path d=\"M14 27l8 8 16-17\"/>" : "<path d=\"M17 17l18 18M35 17L17 35\"/>"
        let title = ok ? "¡Listo, iniciaste sesión!" : "No se pudo completar el inicio de sesión"
        let text = ok ? "OpenForti Bar está conectando la VPN. Ya puedes volver a lo que estabas haciendo."
                      : escape(error ?? "") + "<br>Vuelve a OpenForti Bar y pulsa Conectar de nuevo."
        let footer: String
        if ok && autoClose {
            footer = """
            <div class="bar"><i></i></div>
            <small id="msg">Esta pestaña se cerrará en <b id="s">\(seconds)</b> s</small>
            """
        } else {
            footer = "<div class=\"sp\"></div><small id=\"msg\">Ya puedes cerrar esta pestaña.</small>"
        }
        let logo = self.logo
        return """
        <!DOCTYPE html>
        <html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(ok ? "Sesión iniciada" : "Error") · OpenForti Bar</title>
        \(logo.isEmpty ? "" : "<link rel=\"icon\" href=\"\(logo)\">")
        <style>
        :root{color-scheme:light dark;--bg:#f2f2f7;--card:rgba(255,255,255,.82);--text:#1d1d1f;--muted:#6e6e73;--track:#e5e5ea;--accent:\(accent)}
        @media (prefers-color-scheme:dark){:root{--bg:#0b0b0d;--card:rgba(32,32,36,.82);--text:#f5f5f7;--muted:#98989d;--track:#38383c}}
        *{box-sizing:border-box}
        body{margin:0;min-height:100vh;display:grid;place-items:center;background:var(--bg);color:var(--text);
          font:15px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Text","Helvetica Neue",Arial,sans-serif;overflow:hidden}
        .glow{position:fixed;inset:-30%;background:radial-gradient(circle at 50% 42%,color-mix(in srgb,var(--accent) 28%,transparent),transparent 45%);
          animation:breathe 4s ease-in-out infinite;pointer-events:none}
        .card{position:relative;width:min(440px,90vw);padding:44px 38px 30px;background:var(--card);border-radius:26px;text-align:center;
          backdrop-filter:blur(30px);-webkit-backdrop-filter:blur(30px);border:1px solid color-mix(in srgb,var(--text) 8%,transparent);
          box-shadow:0 30px 80px rgba(0,0,0,.18);animation:pop .6s cubic-bezier(.2,.9,.3,1.25) both}
        .badge{position:relative;width:92px;height:92px;margin:0 auto 22px;border-radius:50%;background:var(--accent);display:grid;place-items:center;
          box-shadow:0 10px 30px color-mix(in srgb,var(--accent) 45%,transparent);animation:ring 2.2s ease-out .7s infinite}
        .badge svg{width:48px;height:48px}
        .badge path{fill:none;stroke:#fff;stroke-width:6;stroke-linecap:round;stroke-linejoin:round;stroke-dasharray:60;stroke-dashoffset:60;
          animation:draw .55s .35s ease-out forwards}
        h1{font-size:23px;line-height:1.25;margin:0 0 8px;font-weight:700;letter-spacing:-.01em}
        p{margin:0 auto;color:var(--muted);max-width:330px}
        .bar{height:5px;border-radius:3px;background:var(--track);margin:28px 0 12px;overflow:hidden}
        .bar i{display:block;height:100%;border-radius:3px;background:var(--accent);transform-origin:left;animation:shrink \(seconds)s linear forwards}
        .sp{height:26px}
        small{color:var(--muted);font-size:12.5px}
        .brand{display:flex;gap:8px;align-items:center;justify-content:center;margin-top:24px;padding-top:18px;font-size:12.5px;color:var(--muted);
          border-top:1px solid color-mix(in srgb,var(--text) 8%,transparent)}
        .brand img{width:20px;height:20px;border-radius:5px}
        button{margin-top:14px;border:0;border-radius:10px;padding:8px 18px;font:inherit;font-size:13px;font-weight:600;cursor:pointer;
          color:var(--text);background:var(--track)}
        button:hover{filter:brightness(.95)}
        @keyframes draw{to{stroke-dashoffset:0}}
        @keyframes pop{from{opacity:0;transform:scale(.92) translateY(14px)}}
        @keyframes ring{0%{box-shadow:0 0 0 0 color-mix(in srgb,var(--accent) 50%,transparent)}100%{box-shadow:0 0 0 26px transparent}}
        @keyframes shrink{to{transform:scaleX(0)}}
        @keyframes breathe{50%{opacity:.6;transform:scale(1.05)}}
        </style></head><body>
        <div class="glow"></div>
        <main class="card">
          <div class="badge"><svg viewBox="0 0 52 52">\(glyph)</svg></div>
          <h1>\(title)</h1>
          <p>\(text)</p>
          \(footer)
          <br><button onclick="closeTab()">Cerrar pestaña</button>
          <div class="brand">\(logo.isEmpty ? "" : "<img src=\"\(logo)\" alt=\"\">")OpenForti Bar</div>
        </main>
        <script>
        function closeTab(){window.close();setTimeout(function(){var m=document.getElementById('msg');if(m)m.textContent='Ya puedes cerrar esta pestaña.';var b=document.querySelector('.bar');if(b)b.style.visibility='hidden'},400)}
        \(ok && autoClose ? "var n=\(seconds);var t=setInterval(function(){n--;var s=document.getElementById('s');if(n>0){if(s)s.textContent=n}else{clearInterval(t);closeTab()}},1000);" : "")
        </script>
        </body></html>
        """
    }
}

// MARK: - Inicio de sesión (LaunchAgent)

enum LoginItem {
    static let label = "io.github.sebastianeph.openfortibar"
    static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func set(_ enabled: Bool) {
        guard enabled else {
            try? FileManager.default.removeItem(at: plist)
            return
        }
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [Bundle.main.executablePath ?? ""],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? data.write(to: plist)
        }
    }
}

// MARK: - Interfaz

struct PanelView: View {
    @EnvironmentObject var vpn: VPNController
    @AppStorage("showLogs") private var showLogs = true
    @AppStorage("logsExpanded") private var logsExpanded = true
    @StateObject private var updater = Updater()
    @AppStorage("icon") private var icon = AppIcon.shield.rawValue
    @AppStorage("profileIcons") private var profileIcons = "{}"
    @AppStorage("autoCheckUpdates") private var autoCheckUpdates = true
    @StateObject private var ui = UIState()

    var body: some View {
        Group {
            if ui.showSettings {
                SettingsView(ui: ui, updater: updater)
            } else {
                main
            }
        }
        .padding(14)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            vpn.reloadProfiles()
            if autoCheckUpdates && updater.status == .idle { updater.check() }
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            if vpn.state == .connected { details }
            notes
            actionButton
            if showLogs {
                Divider()
                logs
            }
            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: AppIcon.resolve(app: icon, profileIcons: profileIcons, profile: vpn.selected?.id).image ?? NSImage())
                .resizable()
                .frame(width: 30, height: 30)
                .opacity(vpn.displayState == .disconnected ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("OpenForti Bar").font(.headline)
                Text(vpn.statusTitle).font(.subheadline).foregroundStyle(vpn.displayState.color)
            }
            Spacer()
            if vpn.profiles.isEmpty {
                Text("Sin conexiones").font(.caption).foregroundStyle(.red)
            } else {
                Picker("Conexión", selection: $vpn.selectedID) {
                    ForEach(vpn.profiles) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(vpn.state != .disconnected)
                .help(vpn.selected?.host ?? "")
            }
        }
    }

    private var details: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                Text("IP").foregroundStyle(.secondary)
                Text(vpn.address ?? "—").textSelection(.enabled)
            }
            GridRow {
                Text("Interfaz").foregroundStyle(.secondary)
                Text(vpn.interface ?? "—")
            }
            if let since = vpn.connectedSince {
                GridRow {
                    Text("Tiempo").foregroundStyle(.secondary)
                    Text(since, style: .timer).monospacedDigit()
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder private var notes: some View {
        if !Helper.isInstalled || Helper.isOutdated {
            VStack(alignment: .leading, spacing: 6) {
                Label(Helper.isInstalled
                      ? "Hay una actualización del componente de conexión. Instálala para seguir conectando sin problemas."
                      : "Falta un paso (una sola vez): instalar el componente que conecta la VPN.",
                      systemImage: "info.circle.fill")
                    .font(.caption)
                HStack {
                    Button(Helper.isInstalled ? "Actualizar componente" : "Instalar componente") {
                        ui.applying = true
                        ui.editMessage = nil
                        Helper.applyProfiles { error in
                            ui.applying = false
                            ui.editError = error != nil
                            ui.editMessage = error.map { "No se pudo instalar: \($0)" }
                            vpn.reloadProfiles()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ui.applying)
                    if ui.applying { ProgressView().controlSize(.mini) }
                    Spacer()
                }
                .controlSize(.small)
                Text(ui.editError ? (ui.editMessage ?? "") : (Helper.touchIDAvailable ? "Se pedirá Touch ID (o tu contraseña si lo cancelas)." : "macOS te pedirá tu contraseña."))
                    .font(.caption)
                    .foregroundStyle(ui.editError ? .red : .secondary)
            }
            .padding(8)
            .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
        }
        switch vpn.state {
        case .waitingLogin:
            HStack {
                Text("Completa el login de Microsoft en el navegador.").font(.caption)
                Spacer()
                Button("Abrir de nuevo") { vpn.reopenLogin() }.controlSize(.small)
            }
        case .external:
            Text("Hay una VPN abierta fuera de la app (por ejemplo, con openforti-cli en Terminal). Desconéctala para usar la app.")
                .font(.caption).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
        if let error = vpn.lastError {
            HStack(alignment: .firstTextBaseline) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Historial") { History.open() }
                    .controlSize(.small)
                    .help("Ver el historial de conexiones y errores")
            }
        }
        if let at = vpn.reconnectAt {
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Label("Reconectando en \(max(0, Int(at.timeIntervalSince(context.date).rounded(.up)))) s (intento \(vpn.reconnectAttempt) de \(VPNController.reconnectDelays.count))",
                          systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                Spacer()
                Button("Ahora") { vpn.reconnectNow() }
                Button("Cancelar") { vpn.cancelReconnect() }
            }
            .controlSize(.small)
        } else if vpn.reconnectAttempt > 0, [.connecting, .waitingLogin].contains(vpn.state) {
            Label("Reconectando (intento \(vpn.reconnectAttempt) de \(VPNController.reconnectDelays.count))…", systemImage: "arrow.clockwise")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var actionButton: some View {
        switch vpn.displayState {
        case .disconnected:
            Button { vpn.connect() } label: {
                Label(vpn.sessionExpired ? "Iniciar sesión" : "Conectar",
                      systemImage: vpn.sessionExpired ? "person.badge.key.fill" : "power")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(vpn.selected == nil)
        case .waitingLogin, .connecting, .connected:
            Button(role: .destructive) { vpn.disconnect() } label: {
                Label(vpn.state == .connected ? "Desconectar" : "Cancelar", systemImage: "xmark.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        case .external:
            Button(role: .destructive) { vpn.disconnect() } label: {
                Label("Desconectar", systemImage: "xmark.circle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        case .disconnecting:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        }
    }

    private var logs: some View {
        DisclosureGroup(isExpanded: $logsExpanded) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(vpn.logTail.isEmpty ? "Sin actividad todavía." : vpn.logTail)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(height: 200)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .onAppear { proxy.scrollTo("end") }
                .onChange(of: vpn.logTail) { proxy.scrollTo("end") }
            }
            HStack {
                Button("Copiar") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(vpn.logTail, forType: .string)
                }
                Button("Abrir archivo") { NSWorkspace.shared.open(vpn.logURL) }
                Button("Historial") { History.open() }
                    .help("Todas las conexiones anteriores, con fecha y hora (~/.openforti/logs)")
                Spacer()
            }
            .controlSize(.small)
            .padding(.top, 4)
        } label: {
            Text("Logs").font(.headline)
        }
    }

    private var footer: some View {
        HStack {
            Toggle("Abrir al iniciar sesión", isOn: $vpn.launchAtLogin)
                .toggleStyle(.checkbox)
                .font(.caption)
            Spacer()
            Button { NSWorkspace.shared.open(Helper.sourceProfiles) } label: {
                Image(systemName: "folder")
            }
            .help("Conexiones (~/.openforti/profiles). Para editarlas: ⚙︎ Configuración → Conexión")
            Button { ui.showSettings = true } label: {
                Image(systemName: "gearshape")
                    .overlay(alignment: .topTrailing) {
                        if case .available = updater.status {
                            Circle().fill(.orange).frame(width: 6, height: 6).offset(x: 3, y: -3)
                        }
                    }
            }
            .keyboardShortcut(",")
            .help({ if case .available(let v) = updater.status { return "Configuración — nueva versión v\(v) disponible" }; return "Configuración (⌘,)" }())
            Button { vpn.quit() } label: {
                Image(systemName: "power")
            }
            .keyboardShortcut("q")
            .help(vpn.state == .disconnected ? "Salir (⌘Q)" : "Desconectar y salir (⌘Q)")
        }
        .controlSize(.small)
    }
}

// MARK: - Ícono en la barra + popover
//
// Se usa NSStatusItem + NSPopover en lugar de MenuBarExtra: el popover ajusta su tamaño al
// contenido SwiftUI automáticamente (preferredContentSize), sin estirarse ni dejar huecos.

// MARK: - Isla en el notch

/// Lo que muestra la isla junto al notch.
enum NotchPhase: Equatable {
    case hidden, idle, connecting(String), reconnecting, connected, lost(String)

    var wing: CGFloat {
        switch self {
        case .hidden: 0
        case .idle: 26
        case .connected: 96
        case .connecting, .reconnecting, .lost: 118
        }
    }
    var tint: Color {
        switch self {
        case .idle, .connected: .green
        case .connecting, .reconnecting: .orange
        case .lost: .red
        case .hidden: .clear
        }
    }
    var busy: Bool {
        switch self { case .connecting, .reconnecting: true; default: false }
    }
}

@MainActor final class NotchModel: ObservableObject {
    @Published var phase: NotchPhase = .hidden
    @Published var notchWidth: CGFloat = 0
    @Published var notchHeight: CGFloat = 32
}

struct NotchView: View {
    @ObservedObject var model: NotchModel
    @State private var pulse = false

    var body: some View {
        let phase = model.phase
        let wing = phase.wing
        let height = model.notchHeight
        let hidden = phase == .hidden
        UnevenRoundedRectangle(bottomLeadingRadius: height * 0.42, bottomTrailingRadius: height * 0.42)
            .fill(.black)
            .frame(width: max(model.notchWidth, 40) + wing * 2, height: height)
            .overlay(alignment: .leading) {
                leading.frame(width: wing, height: height).opacity(wing > 0 ? 1 : 0)
            }
            .overlay(alignment: .trailing) {
                trailing.frame(width: wing, height: height).opacity(wing > 0 ? 1 : 0)
            }
            .shadow(color: phase.tint.opacity(phase == .idle ? 0 : (phase.busy ? (pulse ? 0.9 : 0.25) : 0.7)),
                    radius: phase.busy ? (pulse ? 10 : 4) : 8)
            .opacity(hidden ? 0 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(.spring(response: 0.45, dampingFraction: 0.72), value: phase)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
            }
    }

    @ViewBuilder private var leading: some View {
        HStack {
            switch model.phase {
            case .idle:
                Circle().fill(.green).frame(width: 7, height: 7).shadow(color: .green, radius: 3)
            case .connected:
                Image(systemName: "lock.shield.fill").foregroundStyle(.green)
            case .connecting, .reconnecting:
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.orange)
                    .rotationEffect(.degrees(pulse ? 360 : 0))
                    .animation(.linear(duration: 1.2).repeatForever(autoreverses: false), value: pulse)
            case .lost:
                Image(systemName: "xmark.shield.fill").foregroundStyle(.red)
            case .hidden:
                EmptyView()
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.leading, model.phase == .idle ? 10 : 14)
    }

    @ViewBuilder private var trailing: some View {
        HStack {
            Spacer(minLength: 0)
            switch model.phase {
            case .idle:
                Image(systemName: "lock.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.green)
            case .connected:
                Text("Conectado").foregroundStyle(.green)
            case .connecting(let text):
                Text(text).foregroundStyle(.orange)
            case .reconnecting:
                Text("Reconectando…").foregroundStyle(.orange)
            case .lost(let text):
                Text(text).foregroundStyle(.red)
            case .hidden:
                EmptyView()
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .lineLimit(1)
        .padding(.trailing, model.phase == .idle ? 10 : 14)
    }
}

/// Ventana transparente sobre el notch (o arriba al centro en pantallas sin notch) que muestra la isla.
/// No recibe clics ni aparece en Mission Control.
@MainActor final class NotchOverlay {
    private let vpn: VPNController
    private let model = NotchModel()
    private var panel: NSPanel?
    private var lastState: VPNState?
    private var flashWork: DispatchWorkItem?
    private var observers: [Any] = []
    private var cancellable: Any?
    private static let maxWing: CGFloat = 140, padding: CGFloat = 24

    init(vpn: VPNController) {
        self.vpn = vpn
        cancellable = vpn.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.update() } }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
        update()
    }

    private var enabled: Bool { UserDefaults.standard.object(forKey: "notchEnabled") as? Bool ?? true }
    private var showIdle: Bool { UserDefaults.standard.object(forKey: "notchIdle") as? Bool ?? true }

    /// La pantalla con notch (si hay) o la principal.
    private var screen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar + 1
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: NotchView(model: model))
        return panel
    }

    private func layout() {
        guard let panel, let screen else { return }
        let frame = screen.frame
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            model.notchWidth = frame.width - left.width - right.width
            model.notchHeight = screen.safeAreaInsets.top
        } else {
            model.notchWidth = 0
            model.notchHeight = NSStatusBar.system.thickness
        }
        let width = max(model.notchWidth, 40) + Self.maxWing * 2 + Self.padding * 2
        let height = model.notchHeight + Self.padding
        panel.setFrame(NSRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height), display: true)
    }

    private func flash(_ phase: NotchPhase, then next: NotchPhase) {
        flashWork?.cancel()
        model.phase = phase
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flashWork = nil
                self?.model.phase = next
            }
        }
        flashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func update() {
        // QA: OPENFORTIBAR_QA_NOTCH=1 recorre los estados de la isla (para capturas), sin mirar la VPN.
        if ProcessInfo.processInfo.environment["OPENFORTIBAR_QA_NOTCH"] == "1" {
            guard panel == nil else { return }
            panel = makePanel(); layout(); panel?.orderFrontRegardless()
            let phases: [NotchPhase] = [.connected, .idle, .reconnecting, .connecting("Conectando…"), .lost("Conexión perdida"), .hidden]
            for (i, phase) in phases.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(i) * 3) { [weak self] in self?.model.phase = phase }
            }
            return
        }
        guard enabled else {
            flashWork?.cancel(); flashWork = nil
            model.phase = .hidden
            panel?.orderOut(nil)
            lastState = vpn.displayState
            return
        }
        if panel == nil { panel = makePanel(); layout() }
        panel?.orderFrontRegardless()

        let state = vpn.displayState
        let idle: NotchPhase = showIdle ? .idle : .hidden
        switch state {
        case .connecting, .waitingLogin:
            flashWork?.cancel(); flashWork = nil
            model.phase = vpn.isReconnecting ? .reconnecting
                : .connecting(state == .waitingLogin ? "Inicia sesión…" : "Conectando…")
        case .connected:
            if lastState != .connected { flash(.connected, then: idle) }
            else if flashWork == nil { model.phase = idle }
        case .disconnected:
            if lastState == .connected || lastState == .disconnecting {
                flash(.lost(lastState == .disconnecting ? "Desconectado" : "Conexión perdida"), then: .hidden)
            } else if flashWork == nil {
                model.phase = .hidden
            }
        case .disconnecting:
            break
        case .external:
            if flashWork == nil { model.phase = .hidden }
        }
        lastState = state
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static weak var shared: AppDelegate?
    let vpn = VPNController()
    var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var observers: [Any] = []
    private var cancellable: Any?
    private var notch: NotchOverlay?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        ConfigDir.prepare()
        vpn.reloadProfiles()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        statusItem = item

        let host = NSHostingController(rootView: PanelView().environmentObject(vpn))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        refreshIcon()
        notch = NotchOverlay(vpn: vpn)
        Notifier.shared.onLogin = { [weak self] in self?.vpn.connect() }
        Notifier.shared.onOpen = { [weak self] in self?.showPanel() }
        Notifier.shared.setup()
        cancellable = vpn.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshIcon() }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshIcon() }
        })

        // QA: OPENFORTIBAR_OPEN=1 abre el panel al iniciar (para capturas automáticas).
        if ProcessInfo.processInfo.environment["OPENFORTIBAR_OPEN"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.toggle() }
        }
        // QA: OPENFORTIBAR_QA_RELAY=1 atiende 127.0.0.1:8020 como al iniciar sesión (para probar la página).
        if ProcessInfo.processInfo.environment["OPENFORTIBAR_QA_RELAY"] == "1" {
            LoginRelay.shared.keepAlive = true
            LoginRelay.shared.start { print("RELAY \($0 ? "listo" : "falló")"); fflush(stdout) }
        }
        // QA: OPENFORTIBAR_QA_BACKUP=1 crea un backup, lo restaura, imprime el resultado y sale.
        if ProcessInfo.processInfo.environment["OPENFORTIBAR_QA_BACKUP"] == "1" {
            let dest = ConfigDir.backups.appendingPathComponent("qa-" + Backup.defaultName)
            do {
                try Backup.create(at: dest)
                print("CREADO \(dest.path)")
                let safety = try Backup.restore(from: dest)
                print("RESTAURADO; respaldo previo \(safety.path)")
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.removeItem(at: safety)
            } catch { print("ERROR \(error.localizedDescription)") }
            exit(0)
        }
        // QA: OPENFORTIBAR_QA=1 recorre main → config → main → sin logs → config → main (3 s por paso).
        if ProcessInfo.processInfo.environment["OPENFORTIBAR_QA"] == "1" {
            let steps: [() -> Void] = [
                { self.toggle() },
                { NotificationCenter.default.post(name: .qaSettings, object: true) },
                { NotificationCenter.default.post(name: .qaSettings, object: false) },
                { UserDefaults.standard.set(false, forKey: "showLogs") },
                { NotificationCenter.default.post(name: .qaSettings, object: true) },
                { NotificationCenter.default.post(name: .qaSettings, object: false) },
                { UserDefaults.standard.set(true, forKey: "showLogs") },
            ]
            for (i, step) in steps.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(i) * 3, execute: step)
            }
        }
    }

    private var blinkTimer: Timer?
    private var blinkPhase = false

    func refreshIcon() {
        let defaults = UserDefaults.standard
        let icon = AppIcon.resolve(app: defaults.string(forKey: "icon") ?? AppIcon.shield.rawValue,
                                   profileIcons: defaults.string(forKey: "profileIcons") ?? "{}",
                                   profile: vpn.selected?.id)
        let dim = defaults.object(forKey: "dimWhenDisconnected") as? Bool ?? true
        // Mientras conecta o reconecta, el punto naranja parpadea («cargando»).
        let busy = [.connecting, .waitingLogin, .disconnecting].contains(vpn.displayState)
        if busy && blinkTimer == nil {
            blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.blinkPhase.toggle(); self?.refreshIcon() }
            }
        } else if !busy, let timer = blinkTimer {
            timer.invalidate(); blinkTimer = nil; blinkPhase = false
        }
        let image = MenuBarIcon.image(for: vpn.displayState, icon: icon, dim: dim, dotFaded: busy && blinkPhase)
        if statusItem?.button?.image !== image { statusItem?.button?.image = image }
    }

    @objc func toggle() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func showPanel() {
        guard let button = statusItem?.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        NotificationCenter.default.post(name: .panelDidClose, object: nil)
    }
}

extension Notification.Name {
    static let panelDidClose = Notification.Name("OpenFortiBarPanelDidClose")
    static let qaSettings = Notification.Name("OpenFortiBarQASettings")
}

@main
struct OpenFortiBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}
