// The settings window (Avatar ▸ Settings…, ⌘,). Every change takes effect at once and is saved.
import AppKit
import SwiftUI

// MARK: - Saved settings

enum Upscaling: Int, CaseIterable {
    case original, pixels, metalFX, ai
    var key: String { ["original", "pixels", "metalfx", "ai"][rawValue] }
    var title: String { ["Original", "Sharp pixels", "MetalFX", "AI upscaling"][rawValue] }
    var symbol: String { ["tv", "squareshape.split.3x3", "wand.and.rays", "sparkles"][rawValue] }
    var detail: String {
        ["The PlayStation 2 picture, smoothly enlarged.",
         "Every original pixel stays a clean, hard square.",
         "Apple’s fast upscaler makes edges crisper.",
         "Apple’s neural network redraws the picture at twice the resolution, then MetalFX fits it to the window."][rawValue]
    }
    var available: Bool { avatarUpscalingAvailable(Int32(rawValue)) }
}

enum Shape: Int, CaseIterable {
    case standard, wide, fill
    var key: String { ["4x3", "16x9", "fill"][rawValue] }
    var title: String { ["4:3 (original)", "16:9 (stretched)", "Fill the window"][rawValue] }
    var ratio: Double? { [4.0 / 3, 16.0 / 9, nil][rawValue] }
}

struct Action: Identifiable {
    let id: Int, name: String, badge: String, color: Color
    static let all: [Action] = {
        let pad = Color.secondary
        let list: [(String, String, Color)] = [
            ("Up", "arrowtriangle.up.fill", pad), ("Down", "arrowtriangle.down.fill", pad), ("Left", "arrowtriangle.left.fill", pad), ("Right", "arrowtriangle.right.fill", pad),
            ("Cross", "xmark", .blue), ("Circle", "circle", .red), ("Square", "square", .pink), ("Triangle", "triangle", .green),
            ("L1", "L1", pad), ("R1", "R1", pad), ("L2", "L2", pad), ("R2", "R2", pad), ("Start", "play.fill", pad), ("Select", "rectangle.fill", pad),
            ("Left stick click", "L3", pad), ("Right stick click", "R3", pad),
            ("Forward", "arrow.up", .orange), ("Back", "arrow.down", .orange), ("Left", "arrow.left", .orange), ("Right", "arrow.right", .orange),
            ("Up", "arrow.up", .teal), ("Down", "arrow.down", .teal), ("Left", "arrow.left", .teal), ("Right", "arrow.right", .teal)]
        return list.enumerated().map { Action(id: $0, name: $1.0, badge: $1.1, color: $1.2) }
    }()
    static let groups: [(String, Range<Int>)] = [("Walk (left stick)", 16..<20), ("Buttons", 4..<8), ("Shoulder buttons", 8..<12),
                                                 ("Menu buttons", 12..<16), ("Directional pad", 0..<4), ("Right stick", 20..<24)]
}

@MainActor final class Settings: ObservableObject {
    static let shared = Settings()
    static let sizes = [480, 720, 960, 1200, 1440]
    private let store = ProcessInfo.processInfo.environment["AVATAR_DEFAULTS"].flatMap { UserDefaults(suiteName: $0) } ?? .standard

    @Published var upscaling = Upscaling.original { didSet { store.set(upscaling.key, forKey: "upscaling"); avatarSetUpscaling(Int32(upscaling.rawValue)) } }
    @Published var shape = Shape.standard { didSet { store.set(shape.key, forKey: "shape"); avatarSetShape(Int32(shape.rawValue)) } }
    @Published var showRate = false { didSet { store.set(showRate, forKey: "showRate"); avatarSetShowRate(showRate) } }
    @Published var startFullScreen = false { didSet { store.set(startFullScreen, forKey: "startFullScreen") } }
    @Published var volume = 1.0 { didSet { store.set(volume, forKey: "volume"); avatarSetVolume(Float(volume)) } }
    @Published var muteAway = false { didSet { store.set(muteAway, forKey: "muteInBackground"); refresh() } }
    @Published var pauseAway = false { didSet { store.set(pauseAway, forKey: "pauseWhenAway"); refresh() } }
    @Published var skipLogos = false { didSet { store.set(skipLogos, forKey: "skipLogos"); avatarSetSkipLogos(skipLogos) } }
    @Published var deadZone = 0.0 { didSet { store.set(deadZone, forKey: "deadZone"); avatarSetDeadZone(Float(deadZone)) } }
    @Published var keys: [[Int32]] = []
    @Published var buttons: [Int32] = []
    // Looked at five times a second
    @Published var windowSize = CGSize(width: 960, height: 720)
    @Published var fullScreen = false
    @Published var controller = ""
    @Published var problem = ""
    var paused = false { didSet { refresh() } }

    static let defaultKeys = (0..<avatarActionCount).map { a in (0..<avatarKeySlots).map { avatarDefaultKey(Int32(a), Int32($0)) } }
    static let defaultButtons = (0..<16).map { avatarDefaultButton(Int32($0)) }

    func load() {
        store.register(defaults: ["volume": 1.0])
        upscaling = Upscaling.allCases.first { $0.key == store.string(forKey: "upscaling") && $0.available } ?? .original
        shape = Shape.allCases.first { $0.key == store.string(forKey: "shape") } ?? .standard
        showRate = store.bool(forKey: "showRate")
        startFullScreen = store.bool(forKey: "startFullScreen")
        volume = min(max(store.double(forKey: "volume"), 0), 1)
        muteAway = store.bool(forKey: "muteInBackground")
        pauseAway = store.bool(forKey: "pauseWhenAway")
        skipLogos = store.bool(forKey: "skipLogos")
        deadZone = min(max(store.double(forKey: "deadZone"), 0), 0.5)
        // One string each, for example "87 0,83 0,…" and "1,3,…"
        let savedKeys = (store.string(forKey: "keys") ?? "").split(separator: ",").map { $0.split(separator: " ").compactMap { Int32($0) } }
        keys = savedKeys.count == avatarActionCount && savedKeys.allSatisfy { $0.count == 2 && $0.allSatisfy { (0..<349).contains($0) } } ? savedKeys : Self.defaultKeys
        let savedButtons = (store.string(forKey: "buttons") ?? "").split(separator: ",").compactMap { Int32($0) }
        buttons = savedButtons.count == 16 && savedButtons.allSatisfy { (0..<18).contains($0) } ? savedButtons : Self.defaultButtons
        applyControls()
        if let w = store.object(forKey: "windowWidth") as? Int, let h = store.object(forKey: "windowHeight") as? Int, w >= 320, h >= 240 { avatarSetWindowSize(Int32(w), Int32(h)) }
        if startFullScreen && !avatarIsTest() { avatarSetFullScreen(true) }
    }

    private func applyControls() {
        for (a, slots) in keys.enumerated() { for (s, key) in slots.enumerated() { avatarSetKey(Int32(a), Int32(s), key) } }
        for (a, b) in buttons.enumerated() { avatarSetButton(Int32(a), b) }
    }
    private func saveControls() {
        applyControls()
        store.set(keys.map { $0.map(String.init).joined(separator: " ") }.joined(separator: ","), forKey: "keys")
        store.set(buttons.map(String.init).joined(separator: ","), forKey: "buttons")
    }
    /// A key does one thing only: it is taken away from the action that had it.
    func set(key: Int32, action: Int, slot: Int) {
        if key != 0 { for a in keys.indices { for s in keys[a].indices where keys[a][s] == key { keys[a][s] = 0 } } }
        keys[action][slot] = key
        saveControls()
    }
    /// The action that had this controller button gets the old one in exchange, so nothing is lost.
    func set(button: Int32, action: Int) {
        if let other = buttons.firstIndex(of: button), other != action { buttons[other] = buttons[action] }
        buttons[action] = button
        saveControls()
    }
    func resetControls() {
        keys = Self.defaultKeys
        buttons = Self.defaultButtons
        deadZone = 0
        saveControls()
    }
    func resetAll() {
        upscaling = .original; shape = .standard; showRate = false; startFullScreen = false
        volume = 1; muteAway = false; pauseAway = false; skipLogos = false
        resetControls()
        setWindow(height: 720)
    }

    func setWindow(height: Int) {
        let ratio = shape.ratio ?? windowSize.width / max(windowSize.height, 1)
        avatarSetWindowSize(Int32((Double(height) * ratio).rounded()), Int32(height))
        refresh()
    }
    func maximizeWindow() {
        var w: Int32 = 0, h: Int32 = 0
        avatarGetScreenSize(&w, &h)
        if let r = shape.ratio { avatarSetWindowSize(Int32(min(Double(w), Double(h) * r)), Int32(min(Double(h), Double(w) / r))) } else { avatarSetWindowSize(w, h) }
        refresh()
    }

    /// Follows the window, the controller and whether the game is in front.
    func refresh() {
        var w: Int32 = 0, h: Int32 = 0
        avatarGetWindowSize(&w, &h)
        let size = CGSize(width: Int(w), height: Int(h)), full = avatarIsFullScreen()
        if full != fullScreen { fullScreen = full }
        if size != windowSize && !full {
            windowSize = size
            store.set(Int(w), forKey: "windowWidth")
            store.set(Int(h), forKey: "windowHeight")
        }
        let name = String(cString: avatarControllerName()), text = String(cString: avatarUpscalingProblem())
        if name != controller { controller = name }
        if text != problem { problem = text }
        let active = NSApp.isActive || avatarIsTest(), inSettings = NSApp.isActive && SettingsWindow.shared.isKey
        avatarSetPadEnabled(!inSettings)
        if paused { avatarSetPaused("Press ⌘P to continue") }
        else if inSettings { avatarSetPaused("Close the settings to continue") }
        else if pauseAway && !active { avatarSetPaused("Click here to continue") }
        else { avatarSetPaused(nil) }
        avatarSetMuted(muteAway && !NSApp.isActive && !avatarIsTest())
    }
}

// MARK: - Pages

struct PicturePage: View {
    @ObservedObject var s = Settings.shared
    var body: some View {
        Form {
            Section {
                ForEach(Upscaling.allCases, id: \.self) { u in
                    Button { s.upscaling = u } label: {
                        HStack(spacing: 12) {
                            Image(systemName: u.symbol).font(.title2).frame(width: 30).foregroundStyle(s.upscaling == u ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(u.title)
                                Text(u.available ? u.detail : "Not available on this Mac.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor).opacity(s.upscaling == u ? 1 : 0)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!u.available)
                    .accessibilityAddTraits(s.upscaling == u ? .isSelected : [])
                }
                if !s.problem.isEmpty { Label(s.problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            } header: { Text("Upscaling") }
            Section {
                Picker("Picture shape", selection: $s.shape) { ForEach(Shape.allCases, id: \.self) { Text($0.title).tag($0) } }
                Toggle("Show frame rate", isOn: $s.showRate)
            } footer: { Text("The game was made for 4:3 televisions. The other shapes stretch the picture.").foregroundStyle(.secondary) }
        }
    }
}

struct WindowPage: View {
    @ObservedObject var s = Settings.shared
    private var current: Binding<Int> {
        Binding(get: { Settings.sizes.contains(Int(s.windowSize.height)) ? Int(s.windowSize.height) : 0 }, set: { if $0 > 0 { s.setWindow(height: $0) } })
    }
    private func label(_ h: Int) -> String { "\(Int((Double(h) * (s.shape.ratio ?? s.windowSize.width / max(s.windowSize.height, 1))).rounded())) × \(h)" }
    private var fitting: [Int] {
        var w: Int32 = 0, h: Int32 = 0
        avatarGetScreenSize(&w, &h)
        return Settings.sizes.filter { $0 <= Int(h) && Double($0) * (s.shape.ratio ?? 1) <= Double(w) }
    }
    var body: some View {
        Form {
            Section {
                Picker("Window size", selection: current) {
                    if current.wrappedValue == 0 { Text("Custom (\(Int(s.windowSize.width)) × \(Int(s.windowSize.height)))").tag(0) }
                    ForEach(fitting, id: \.self) { Text(label($0)).tag($0) }
                }
                LabeledContent("As large as possible") { Button("Maximize") { s.maximizeWindow() } }
            } footer: { Text("You can also drag the window’s edges. The size is remembered.").foregroundStyle(.secondary) }
            .disabled(s.fullScreen)
            Section {
                Toggle("Full screen", isOn: Binding(get: { s.fullScreen }, set: { avatarSetFullScreen($0) }))
                Toggle("Start in full screen", isOn: $s.startFullScreen)
            } footer: { Text("⌃⌘F or the green window button switches at any time.").foregroundStyle(.secondary) }
        }
    }
}

struct SoundPage: View {
    @ObservedObject var s = Settings.shared
    var body: some View {
        Form {
            Section {
                LabeledContent("Volume") {
                    HStack {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $s.volume, in: 0...1) { editing in
                            guard !editing, let tick = NSSound(named: "Tink") else { return }
                            tick.volume = Float(s.volume) // the game is silent while it is paused
                            tick.play()
                        }.accessibilityLabel("Volume")
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                        Text("\(Int((s.volume * 100).rounded())) %").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }.frame(width: 300)
                }
                Toggle("Mute while another app is in front", isOn: $s.muteAway)
            } footer: { Text("Music, effects and voices can be balanced in the game’s own options.").foregroundStyle(.secondary) }
        }
    }
}

struct KeyName {
    static let special: [Int32: String] = [
        32: "Space", 256: "Esc", 257: "Return ↩", 258: "Tab ⇥", 259: "Delete ⌫", 260: "Insert", 261: "Forward ⌦", 262: "→", 263: "←", 264: "↓", 265: "↑",
        266: "Page Up", 267: "Page Down", 268: "Home", 269: "End", 280: "Caps Lock", 281: "Scroll", 282: "Clear", 283: "Print", 284: "Pause", 335: "Enter ⌅",
        340: "Shift ⇧", 341: "Control ⌃", 342: "Option ⌥", 343: "Command ⌘", 344: "Right ⇧", 345: "Right ⌃", 346: "Right ⌥", 347: "Right ⌘", 348: "Menu"]
    static func text(_ key: Int32) -> String {
        if key == 0 { return "–" }
        if let s = special[key] { return s }
        if (290...314).contains(key) { return "F\(key - 289)" }
        let s = String(cString: avatarKeyLabel(key)).uppercased()
        return s.isEmpty ? "Key \(key)" : (320...336).contains(key) ? "Num \(s)" : s
    }
    static let buttons = ["–", "↑", "→", "↓", "←", "△ / Y", "○ / B", "✕ / A", "□ / X", "L1", "L2", "R1", "R2", "Select", "Home", "Start", "L3", "R3"]
}

/// Waits for the next key or controller button after a field was clicked.
@MainActor final class Recorder: ObservableObject {
    enum Target: Equatable { case key(Int, Int), button(Int) }
    @Published var target: Target?
    private var monitor: Any?, timer: Timer?, released = false

    func toggle(_ t: Target) {
        let again = target == t
        stop()
        if again { return }
        target = t
        switch t {
        case .key(let action, let slot):
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
                if e.type == .keyDown && e.modifierFlags.contains(.command) { return e } // ⌘ shortcuts keep working
                let key = avatarKeyFromMac(e.keyCode)
                guard key != 0, key != 343, key != 347 else { return e }
                Settings.shared.set(key: key, action: action, slot: slot)
                self?.stop()
                return nil
            }
        case .button(let action):
            released = false
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let b = avatarPressedButton()
                    if b == 0 { self.released = true } else if self.released { Settings.shared.set(button: b, action: action); self.stop() }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }
    func stop() {
        target = nil
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        timer?.invalidate()
        timer = nil
    }
}

struct Badge: View {
    let action: Action
    var body: some View {
        Group {
            if action.badge.count == 2 { Text(action.badge).font(.system(size: 11, weight: .bold, design: .rounded)) } else { Image(systemName: action.badge).font(.system(size: 11, weight: .bold)) }
        }
        .foregroundStyle(.white).frame(width: 26, height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(action.color.gradient))
        .accessibilityHidden(true)
    }
}

struct Field: View {
    let text: String, recording: Bool, label: String
    let click: () -> Void, clear: (() -> Void)?
    var body: some View {
        Button(action: click) {
            Text(recording ? "Press…" : text).lineLimit(1).frame(width: 84, height: 20)
                .foregroundStyle(recording ? Color.accentColor : text == "–" ? .secondary : .primary)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(recording ? Color.accentColor : .primary.opacity(0.12), lineWidth: recording ? 2 : 1))
        }
        .buttonStyle(.plain).accessibilityLabel(label).accessibilityValue(text)
        .contextMenu { if let clear { Button("Clear", action: clear) } }
    }
}

struct ControlsPage: View {
    @ObservedObject var s = Settings.shared
    @StateObject private var recorder = Recorder()
    var body: some View {
        Form {
            Section {
                LabeledContent { Text(s.controller.isEmpty ? "None connected" : s.controller).foregroundStyle(.secondary) } label: { Label("Controller", systemImage: "gamecontroller.fill") }
                LabeledContent("Stick dead zone") {
                    HStack {
                        Slider(value: $s.deadZone, in: 0...0.5).frame(width: 180).accessibilityLabel("Stick dead zone")
                        Text("\(Int((s.deadZone * 100).rounded())) %").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                }
                LabeledContent("Keys and buttons") { Button("Restore Defaults") { recorder.stop(); s.resetControls() } }
            } footer: { Text("Click a field, then press the new key or controller button. Control-click a key to clear it.").foregroundStyle(.secondary) }
            ForEach(Action.groups, id: \.0) { title, range in
                Section {
                    ForEach(Action.all[range]) { a in row(a) }
                } header: {
                    HStack(spacing: 8) {
                        Text(title)
                        Spacer()
                        Text("Key").frame(width: 84)
                        Text("Second key").frame(width: 84)
                        Text(range.lowerBound < 16 ? "Controller" : "").frame(width: 84)
                    }.font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .onDisappear { recorder.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in recorder.stop() }
    }
    private func row(_ a: Action) -> some View {
        HStack(spacing: 8) {
            Badge(action: a)
            Text(a.name)
            Spacer()
            ForEach(0..<2, id: \.self) { slot in
                Field(text: KeyName.text(s.keys[a.id][slot]), recording: recorder.target == .key(a.id, slot), label: "\(a.name), key \(slot + 1)",
                      click: { recorder.toggle(.key(a.id, slot)) }, clear: { recorder.stop(); s.set(key: 0, action: a.id, slot: slot) })
            }
            if a.id < 16 {
                Field(text: KeyName.buttons[Int(s.buttons[a.id])], recording: recorder.target == .button(a.id), label: "\(a.name), controller button",
                      click: { recorder.toggle(.button(a.id)) }, clear: nil).disabled(s.controller.isEmpty)
            } else { Text("Stick").foregroundStyle(.secondary).frame(width: 84) }
        }
    }
}

struct GamePage: View {
    @ObservedObject var s = Settings.shared
    @State private var asking = false
    var body: some View {
        Form {
            Section {
                Toggle("Pause while another app is in front", isOn: $s.pauseAway)
                Toggle("Skip the company logos at the start", isOn: $s.skipLogos)
            } footer: { Text("The game always pauses while you use this window. ⌘P pauses at any time.").foregroundStyle(.secondary) }
            Section {
                LabeledContent("Memory cards") { Button("Show in Finder") { showSaves() } }
                LabeledContent("All settings") {
                    Button("Restore Defaults…") { asking = true }
                        .confirmationDialog("Restore all settings, including keys, to their defaults?", isPresented: $asking) { Button("Restore Defaults", role: .destructive) { s.resetAll() } }
                }
            } footer: { Text("Saved games are not touched.").foregroundStyle(.secondary) }
        }
    }
}

@MainActor func showSaves() { NSWorkspace.shared.open(URL(fileURLWithPath: String(cString: avatarSaveFolder()), isDirectory: true)) }

// MARK: - Window and menus

@MainActor final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    var isKey: Bool { window?.isKeyWindow ?? false }
    private var pauseItem: NSMenuItem?

    private static let pages: [(String, String, CGFloat, AnyView)] = [
        ("Picture", "display", 455, AnyView(PicturePage())), ("Window", "macwindow", 300, AnyView(WindowPage())), ("Sound", "speaker.wave.2.fill", 160, AnyView(SoundPage())),
        ("Controls", "gamecontroller.fill", 560, AnyView(ControlsPage())), ("Game", "gearshape", 290, AnyView(GamePage()))]

    func make() -> (NSWindow, NSTabViewController) {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for (title, symbol, height, page) in Self.pages {
            let host = NSHostingController(rootView: page.formStyle(.grouped).frame(width: 580, height: height))
            host.title = title
            host.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: host)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            tabs.addTabViewItem(item)
        }
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        w.isReleasedWhenClosed = false
        w.title = Self.pages[0].0
        return (w, tabs)
    }

    @objc func show(_ sender: Any?) {
        if window == nil {
            window = make().0
            window?.delegate = self
            window?.center()
        }
        Settings.shared.refresh()
        window?.makeKeyAndOrderFront(nil)
    }
    /// Tests: outside the visible desktop, without taking the keyboard.
    func showForTest() {
        let (w, tabs) = make()
        window = w
        w.setFrameOrigin(NSPoint(x: -6000, y: -3000))
        w.orderBack(nil)
        w.setFrameOrigin(NSPoint(x: -6000, y: -3000))
        tabs.selectedTabViewItemIndex = Int(ProcessInfo.processInfo.environment["AVATAR_SETTINGSOPEN"] ?? "") ?? 0
    }
    func windowWillClose(_ notification: Notification) { DispatchQueue.main.async { NSApp.windows.first { $0 !== self.window && $0.isVisible && $0.canBecomeKey }?.makeKey() } }
    @objc func togglePause(_ sender: Any?) {
        Settings.shared.paused.toggle()
        pauseItem?.title = Settings.shared.paused ? "Resume" : "Pause"
    }
    @objc func openSaves(_ sender: Any?) { showSaves() }

    func addMenus() {
        if NSApp.mainMenu == nil { // hidden test runs have no menu bar of their own
            let app = NSMenuItem()
            app.submenu = NSMenu()
            NSApp.mainMenu = NSMenu()
            NSApp.mainMenu?.addItem(app)
        }
        guard let bar = NSApp.mainMenu, let appMenu = bar.items.first?.submenu else { return }
        let settings = NSMenuItem(title: "Settings…", action: #selector(show(_:)), keyEquivalent: ",")
        settings.target = self
        settings.image = NSImage(systemSymbolName: "gear", accessibilityDescription: nil)
        appMenu.insertItem(settings, at: min(2, appMenu.items.count))
        appMenu.insertItem(.separator(), at: min(3, appMenu.items.count))

        let game = NSMenu(title: "Game")
        let pause = game.addItem(withTitle: "Pause", action: #selector(togglePause(_:)), keyEquivalent: "p")
        pause.target = self
        pauseItem = pause
        game.addItem(.separator())
        game.addItem(withTitle: "Show Memory Cards in Finder", action: #selector(openSaves(_:)), keyEquivalent: "").target = self
        let item = NSMenuItem()
        item.submenu = game
        bar.insertItem(item, at: 1)

        // ⌘W closes the settings, never the game.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let w = self?.window, e.window === w, e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "w" else { return e }
            w.performClose(nil)
            return nil
        }
    }
}

@_cdecl("avatarSettingsStart") public func avatarSettingsStart() {
    MainActor.assumeIsolated {
        Settings.shared.load()
        SettingsWindow.shared.addMenus()
        Settings.shared.refresh()
        let t = Timer(timeInterval: 0.2, repeats: true) { _ in MainActor.assumeIsolated { Settings.shared.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        if ProcessInfo.processInfo.environment["AVATAR_SETTINGSOPEN"] != nil { SettingsWindow.shared.showForTest() }
    }
}

@_cdecl("avatarSettingsSnapshot") public func avatarSettingsSnapshot(_ folder: UnsafePointer<CChar>) {
    let folder = URL(fileURLWithPath: String(cString: folder))
    MainActor.assumeIsolated {
        for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let (window, tabs) = SettingsWindow.shared.make()
            window.appearance = NSAppearance(named: look)
            for (i, item) in tabs.tabViewItems.enumerated() {
                tabs.selectedTabViewItemIndex = i
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
                window.layoutIfNeeded()
                guard let frame = window.contentView?.superview, let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { continue }
                frame.cacheDisplay(in: frame.bounds, to: image)
                try? image.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(item.label)-\(name).png"))
            }
        }
        // Records a key the way a click and a key press would, and saves it.
        let s = Settings.shared, recorder = Recorder()
        print("settings: cross is \(s.keys[4]), circle is \(s.keys[5]), volume \(s.volume)")
        recorder.toggle(.key(4, 0))
        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                    characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37) { NSApp.sendEvent(e) }
        s.volume = 0.5
        print("settings: cross is \(s.keys[4]), circle is \(s.keys[5]), volume \(s.volume), recording \(recorder.target != nil), labels \(KeyName.text(76)) \(KeyName.text(90)) \(KeyName.text(340))")
    }
}
