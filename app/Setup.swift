// First start: copies the game files from the user's own disc (or an image of it) next to the saved games.
// The app itself holds no files from the disc and is never changed.
import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Copying

struct SetupError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Copies the disc on a background thread.
final class Installer: @unchecked Sendable {
    static let program = "SLES_541.88"
    private static let programHash = "6d107e6f4dec065e4e36a6a19802ff6f998a5df01c04cbcac019d13d8bf76598"
    private static let iconHash = "7ea688888963e88da46a0b40f3a38d4f31dfe84583a0dc9e08af87c6fd18d925"
    /// Names and sizes of everything the game reads. AAA.AAA on the disc is only padding.
    static let files: [(name: String, size: Int)] = [
        ("SLES_541.88", 3966472), ("BT_DATA.PAK", 1718272), ("C2_DATA.PAK", 140580864), ("C3_DATA.PAK", 158054400),
        ("C4_DATA.PAK", 156424192), ("C5_DATA.PAK", 217409536), ("C6_DATA.PAK", 163538944), ("C7_DATA.PAK", 167145472),
        ("C8_DATA.PAK", 219985920), ("CONFIG/CONFIG.TXT", 54), ("DATA/ATTRACT.BIK", 49975708), ("DATA/AV_DE.BIK", 22581440),
        ("DATA/AV_FR.BIK", 22581528), ("DATA/AV_GB.BIK", 22598628), ("DATA/AV_NL.BIK", 22597336), ("DATA/CPYRT_DE.BIK", 895352),
        ("DATA/CPYRT_FR.BIK", 931380), ("DATA/CPYRT_GB.BIK", 909832), ("DATA/CPYRT_NL.BIK", 922556), ("DATA/NICK.BIK", 1484236),
        ("DATA/THQ_AU.BIK", 3854460), ("DATA/THQ_LOGO.BIK", 2330028), ("IOP.DAT", 165415), ("IOPRP310.IMG", 278353),
        ("MN_DATA.PAK", 8736768), ("STATIC.RAW", 31154), ("SYSTEM.CNF", 56)
    ]
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.withLock { stopped = true } }
    private func check() throws { if lock.withLock({ stopped }) { throw CancellationError() } }

    /// `source` is a disc, a folder with its contents, or a disc image. `folder` appears only when everything is complete.
    func install(from source: URL, to folder: URL, progress: @escaping (Double) -> Void) throws {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isFolder) else { throw SetupError("“\(source.lastPathComponent)” can’t be found.") }
        var root = source, mount: URL?
        if !isFolder.boolValue {
            root = try attach(source)
            mount = root
        }
        defer { if let mount { detach(mount) } }
        try examine(root)
        try check()

        let parent = folder.deletingLastPathComponent(), part = parent.appendingPathComponent(folder.lastPathComponent + ".part")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try? fm.removeItem(at: part) // left over from an interrupted attempt
        let total = Self.files.reduce(0) { $0 + $1.size }
        if let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < Int64(total) + 200_000_000 {
            throw SetupError("There isn’t enough free space. The game needs \(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)).")
        }
        do {
            var done = 0
            for file in Self.files {
                let to = part.appendingPathComponent(file.name)
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard fm.createFile(atPath: to.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let unreadable = SetupError("“\(file.name)” could not be read completely. The disc may be dirty, or the image damaged or cut off.")
                guard let input = try? FileHandle(forReadingFrom: root.appendingPathComponent(file.name)) else { throw unreadable }
                let output = try FileHandle(forWritingTo: to)
                defer { try? input.close(); try? output.close() }
                var copied = 0, hash = SHA256()
                while true {
                    try check()
                    let count = try autoreleasepool { () -> Int in
                        let data: Data?
                        do { data = try input.read(upToCount: 4 << 20) } catch { throw unreadable }
                        guard let data, !data.isEmpty else { return 0 }
                        try output.write(contentsOf: data)
                        if file.name == Self.program { hash.update(data: data) }
                        return data.count
                    }
                    if count == 0 { break }
                    copied += count
                    done += count
                    progress(Double(done) / Double(total))
                }
                guard copied == file.size else { throw unreadable }
                if file.name == Self.program, hash.finalize().map({ String(format: "%02x", $0) }).joined() != Self.programHash {
                    throw SetupError("The game program on this disc is not the one this app was made for. The disc may be damaged or modified.")
                }
            }
            makeIcon(part)
            try? fm.removeItem(at: folder)
            try fm.moveItem(at: part, to: folder)
        } catch {
            try? fm.removeItem(at: part)
            throw error
        }
    }

    /// The game's own icon for the Dock. The app does without it if this fails.
    private func makeIcon(_ folder: URL) {
        guard let raw = try? Data(contentsOf: folder.appendingPathComponent("STATIC.RAW")),
              SHA256.hash(data: raw).map({ String(format: "%02x", $0) }).joined() == Self.iconHash else { return }
        try? writePNG(gameIcon([UInt8](raw), size: 1024), to: folder.appendingPathComponent("icon.png"))
    }

    private func examine(_ root: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.appendingPathComponent(Self.program).path) else {
            let names = try fm.contentsOfDirectory(atPath: root.path)
            if let other = names.first(where: { $0.range(of: "^S[A-Z]{3}_[0-9]{3}\\.[0-9]{2}$", options: .regularExpression) != nil }) {
                throw SetupError("This is a different PlayStation 2 disc (\(Self.serial(other))). The app only works with the European release SLES-54188; other releases have different code.")
            }
            throw SetupError("This is not the game’s disc. The European release SLES-54188 is needed.")
        }
        for file in Self.files {
            let size = (try? fm.attributesOfItem(atPath: root.appendingPathComponent(file.name).path))?[.size] as? Int
            guard size == file.size else { throw SetupError(size == nil ? "“\(file.name)” is missing. The disc image may be incomplete." : "“\(file.name)” has the wrong size. The disc image may be incomplete or modified.") }
        }
    }
    private static func serial(_ name: String) -> String { name.replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: ".", with: "") }

    private func hdiutil(_ arguments: [String]) throws -> (Int32, Data) {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = arguments
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, out)
    }
    private func attach(_ image: URL) throws -> URL {
        // The second attempt opens images whose name doesn't end in .iso.
        for extra in [[], ["-imagekey", "diskimage-class=CRawDiskImage"]] {
            let (status, out) = try hdiutil(["attach", "-plist", "-readonly", "-nobrowse", "-noautoopen", "-mountrandom", NSTemporaryDirectory()] + extra + [image.path])
            guard status == 0, let list = try? PropertyListSerialization.propertyList(from: out, format: nil) as? [String: Any],
                  let entities = list["system-entities"] as? [[String: Any]] else { continue }
            if let point = entities.compactMap({ $0["mount-point"] as? String }).first { return URL(fileURLWithPath: point, isDirectory: true) }
            if let device = entities.compactMap({ $0["dev-entry"] as? String }).first { _ = try? hdiutil(["detach", device]) }
        }
        throw SetupError("“\(image.lastPathComponent)” can’t be opened as a disc image. Use an .iso image of the disc.")
    }
    private func detach(_ mount: URL) {
        for force in [[], ["-force"]] { if (try? hdiutil(["detach", mount.path] + force))?.0 == 0 { return } }
    }
}

// MARK: - Window

@MainActor final class SetupModel: ObservableObject {
    enum Step: Equatable { case choose, copying, done, failed(String) }
    @Published var step = Step.choose
    @Published var progress = 0.0
    @Published var disc: URL?
    let folder: URL
    private var installer: Installer?
    init(folder: URL) { self.folder = folder }

    /// The disc is recognised by its name, so that macOS need not ask for access before the user has chosen it.
    func look() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
        let found = volumes.first { $0.lastPathComponent.uppercased().hasPrefix("AVATAR06") }
        if found != disc { disc = found }
    }
    func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose the disc, or an .iso image of it"
        panel.prompt = "Use"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        if panel.runModal() == .OK, let url = panel.url { start(url) }
    }
    func start(_ source: URL) {
        guard step != .copying, step != .done else { return }
        let installer = Installer(), folder = folder
        self.installer = installer
        progress = 0
        step = .copying
        Thread.detachNewThread {
            var shown = 0.0
            let result = Result {
                try installer.install(from: source, to: folder) { p in
                    guard p - shown > 0.004 || p == 1 else { return }
                    shown = p
                    DispatchQueue.main.async { self.progress = p }
                }
            }
            DispatchQueue.main.async {
                self.installer = nil
                switch result {
                case .success: self.step = .done
                case .failure(is CancellationError): self.step = .choose
                case .failure(let error): self.step = .failed(error.localizedDescription)
                }
            }
        }
    }
    func cancel() { installer?.cancel() }
    var busy: Bool { installer != nil }
    /// Round, as drawn: macOS puts the system's version of an app icon on a grey tile.
    var icon: NSImage {
        (step == .done ? NSImage(contentsOf: folder.appendingPathComponent("icon.png")) : nil)
            ?? Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap { NSImage(contentsOf: $0) } ?? NSApp.applicationIconImage
    }

    /// The game needs a fresh process: it sets up its own window and menus.
    func play() {
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        let environment = ProcessInfo.processInfo.environment
        options.environment = environment.filter { $0.key.hasPrefix("AVATAR_") && $0.key != "AVATAR_SETUPRUN" } // tests stay hidden
        options.activates = environment["AVATAR_HIDDEN"] == nil
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: options) { _, error in
            DispatchQueue.main.async { if let error { self.step = .failed(error.localizedDescription) } else { exit(0) } }
        }
    }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel
    @State private var aimed = false
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: model.icon).resizable().frame(width: 104, height: 104)
            switch model.step {
            case .choose:
                title("Add your game", "This app needs the files from your own European disc of Avatar: The Legend of Aang (SLES-54188). They are copied once, to this Mac only. That takes 1.4 GB.")
                buttons
            case .copying:
                title("Copying the game", "You can play as soon as this is finished.")
                ProgressView(value: model.progress).frame(width: 320)
                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
            case .done:
                title("Ready to play", "You don’t need the disc any more. Keys, picture and sound can be changed in the settings (⌘,).")
                Button("Play") { model.play() }.keyboardShortcut(.defaultAction).controlSize(.large)
            case .failed(let text):
                title("That didn’t work", text)
                buttons
            }
        }
        .padding(30)
        .frame(width: 500, height: 370)
        .background(aimed ? Color.accentColor.opacity(0.12) : .clear)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            model.start(url)
            return true
        } isTargeted: { aimed = $0 }
        .onAppear { model.look() }
        .onReceive(tick) { _ in if model.step != .copying { model.look() } }
    }
    private func title(_ head: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Text(head).font(.title.bold())
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
    }
    @ViewBuilder private var buttons: some View {
        if let disc = model.disc {
            Button("Use the Disc “\(disc.lastPathComponent)”") { model.start(disc) }.keyboardShortcut(.defaultAction).controlSize(.large)
            Button("Choose Something Else…") { model.choose() }.buttonStyle(.link)
        } else {
            Button("Choose Disc or Image…") { model.choose() }.keyboardShortcut(.defaultAction).controlSize(.large)
            Text("Or drag an .iso file onto this window.").font(.callout).foregroundStyle(.tertiary)
        }
    }
}

@MainActor private final class SetupDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model: SetupModel
    init(_ model: SetupModel) { self.model = model }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.busy else { return .terminateNow }
        model.cancel() // lets the copy clean up and eject the image first
        let t = Timer(timeInterval: 0.1, repeats: true) { _ in MainActor.assumeIsolated { if !self.model.busy { NSApp.reply(toApplicationShouldTerminate: true) } } }
        RunLoop.main.add(t, forMode: .common)
        return .terminateLater
    }
}

@MainActor private func setupWindow(_ model: SetupModel) -> NSWindow {
    let w = NSWindow(contentViewController: NSHostingController(rootView: SetupView(model: model)))
    w.styleMask = [.titled, .closable, .miniaturizable]
    w.title = "Avatar: The Legend of Aang"
    w.isReleasedWhenClosed = false
    return w
}

/// Shows the first-start window. Does not return.
@_cdecl("avatarSetup") public func avatarSetup(_ folder: UnsafePointer<CChar>) {
    let folder = URL(fileURLWithPath: String(cString: folder), isDirectory: true)
    let environment = ProcessInfo.processInfo.environment
    // AVATAR_INSTALL=disc, folder or image: copies without a window (tools/setup.sh, tests).
    if let source = environment["AVATAR_INSTALL"] {
        do {
            try Installer().install(from: URL(fileURLWithPath: source), to: folder) { _ in }
            print("installed in \(folder.path)")
            exit(0)
        } catch {
            print("not installed: \(error.localizedDescription)")
            exit(1)
        }
    }
    MainActor.assumeIsolated {
        let app = NSApplication.shared, model = SetupModel(folder: folder), delegate = SetupDelegate(model)
        // AVATAR_SETUPSHOT=dir draws every step into a picture and quits (test).
        if let shots = environment["AVATAR_SETUPSHOT"] {
            app.setActivationPolicy(.prohibited)
            let window = setupWindow(model), disc = URL(fileURLWithPath: "/Volumes/AVATAR06")
            let steps: [(String, SetupModel.Step, URL?)] = [("choose", .choose, nil), ("disc", .choose, disc), ("copying", .copying, nil), ("done", .done, nil),
                ("failed", .failed("This is a different PlayStation 2 disc (SLUS-21512). The app only works with the European release SLES-54188; other releases have different code."), nil)]
            model.progress = 0.4
            for (name, step, disc) in steps {
                model.step = step
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
                model.disc = disc
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
                guard let frame = window.contentView?.superview, let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { continue }
                frame.cacheDisplay(in: frame.bounds, to: image)
                try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("setup-\(name).png"))
            }
            exit(0)
        }
        // AVATAR_SETUPRUN=source goes through all steps without showing the window, and then starts the game (test).
        if let source = environment["AVATAR_SETUPRUN"] {
            app.setActivationPolicy(.prohibited)
            model.start(URL(fileURLWithPath: source))
            let t = Timer(timeInterval: 0.2, repeats: true) { t in
                MainActor.assumeIsolated {
                    print("setup: \(model.step) \(model.progress)")
                    if model.step == .done { t.invalidate(); model.play() } else if case .failed = model.step { exit(1) }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            app.run()
        }
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        let menu = NSMenu(), item = NSMenuItem()
        item.submenu = NSMenu()
        item.submenu?.addItem(withTitle: "Quit Avatar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(item)
        app.mainMenu = menu
        let window = setupWindow(model)
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }
}
