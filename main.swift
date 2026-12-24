import AppKit
import SwiftUI
import Carbon.HIToolbox
import ScreenCaptureKit
import ServiceManagement
import Vision

// MARK: - Preferences

enum Prefs {
    static let d = UserDefaults.standard
    static func registerDefaults() {
        d.register(defaults: ["showMenuIcon": true, "joinLines": false,
                              "keyCode": kVK_ANSI_2, "keyMods": cmdKey | shiftKey, "keyLabel": "2"])
    }
    static var shortcut: String {
        let m = d.integer(forKey: "keyMods")
        return (m & controlKey != 0 ? "⌃" : "") + (m & optionKey != 0 ? "⌥" : "")
            + (m & shiftKey != 0 ? "⇧" : "") + (m & cmdKey != 0 ? "⌘" : "") + (d.string(forKey: "keyLabel") ?? "")
    }
}

func art(_ name: String) -> NSImage {
    Bundle.main.url(forResource: name, withExtension: "png").flatMap(NSImage.init(contentsOf:)) ?? NSImage()
}

// MARK: - Global shortcut (needs no special permission)

final class HotKey {
    static let shared = HotKey()
    var action: () -> Void = {}
    private var ref: EventHotKeyRef?
    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.shared.action() }
            return noErr
        }, 1, &spec, nil, nil)
    }
    func disable() { if let ref { UnregisterEventHotKey(ref) }; ref = nil }
    @discardableResult func enable() -> Bool {
        disable()
        let id = EventHotKeyID(signature: OSType(0x33435331), id: 1)
        return RegisterEventHotKey(UInt32(Prefs.d.integer(forKey: "keyCode")), UInt32(Prefs.d.integer(forKey: "keyMods")),
                                   id, GetApplicationEventTarget(), 0, &ref) == noErr
    }
}

// MARK: - Text recognition

func recognize(_ image: CGImage, joinLines: Bool) throws -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.automaticallyDetectsLanguage = true
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: image).perform([request])
    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    return lines.joined(separator: joinLines ? " " : "\n")
}

/// macOS prepares its text model on first use, which can take a while. Reading a scrap of text at launch gets that over with.
func warmUp() {
    guard let c = CGContext(data: nil, width: 400, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 400, height: 100))
    c.textPosition = CGPoint(x: 20, y: 35)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Hello there", attributes: [.font: NSFont.systemFont(ofSize: 40)])), c)
    if let i = c.makeImage() { _ = try? recognize(i, joinLines: false) }
}

// MARK: - Crosshair

/// macOS ignores pointer changes from apps that aren't in front, and this app usually isn't.
/// This private setting lifts that limit. If a future macOS drops it, only the crosshair is lost.
func allowCursorInBackground() {
    typealias CidFn = @convention(c) () -> Int32
    typealias SetFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    let all = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    guard let c = dlsym(all, "CGSMainConnectionID"), let f = dlsym(all, "CGSSetConnectionProperty") else { return }
    let id = unsafeBitCast(c, to: CidFn.self)()
    _ = unsafeBitCast(f, to: SetFn.self)(id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
}

/// Holds the crosshair while selecting. Setting it once isn't enough: macOS can put the arrow back when the overlay appears.
enum Crosshair {
    private static var timer: Timer?
    static func hold() {
        timer?.invalidate()
        NSCursor.crosshair.set()
        let t = Timer(timeInterval: 0.05, repeats: true) { _ in NSCursor.crosshair.set() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    static func release() { timer?.invalidate(); timer = nil; NSCursor.arrow.set() }
}

// MARK: - Selection overlay

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// A glass rim around the selection. The middle stays empty, because glass over the text would blur it.
struct GlassFrame: View {
    static let width: CGFloat = 7
    struct Ring: Shape {
        func path(in rect: CGRect) -> Path {
            let w = GlassFrame.width, r = rect.insetBy(dx: w / 2, dy: w / 2), c = min(10 + w / 2, r.width / 2, r.height / 2)
            return Path(roundedRect: r, cornerRadius: max(c, 0)).strokedPath(StrokeStyle(lineWidth: w))
        }
    }
    var body: some View { Color.clear.glass(in: Ring()) }
}

final class SelectionView: NSView {
    let image: CGImage
    var onDone: (CGImage?) -> Void = { _ in }
    private let casing = CAShapeLayer(), edge = CAShapeLayer(), guy = CALayer()
    private var pane: NSView?
    private let top = NSView()
    private var anchor: CGPoint?
    private static let corner: CGFloat = 10
    private let guySize: CGFloat = 44

    init(frame: CGRect, image: CGImage) {
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
        let root = layer!
        root.contents = image
        root.contentsGravity = .resize
        // White line on a dark one, so the outline shows on any background.
        casing.fillColor = nil
        casing.strokeColor = CGColor(gray: 0, alpha: 0.65)
        casing.lineWidth = 3.5
        edge.fillColor = nil
        edge.strokeColor = .white
        edge.lineWidth = 1.5
        guy.contents = art("guy").cgImage(forProposedRect: nil, context: nil, hints: nil)
        guy.contentsGravity = .resizeAspect
        guy.minificationFilter = .trilinear
        guy.bounds = CGRect(x: 0, y: 0, width: guySize, height: guySize)
        guy.isHidden = true
        if #available(macOS 26.0, *) {
            let g = NSHostingView(rootView: GlassFrame())
            g.sizingOptions = []; g.isHidden = true
            addSubview(g); pane = g
        }
        top.frame = bounds; top.wantsLayer = true
        addSubview(top)
        for l in [casing, edge, guy] as [CALayer] { top.layer!.addSublayer(l) }
        update(nil)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .cursorUpdate], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ p: NSPoint) -> NSView? { bounds.contains(p) ? self : nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.crosshair.set() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    func clamp(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height)) }
    func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect { CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)) }

    func begin(_ p: CGPoint) { anchor = clamp(p); update(nil) }
    func update(_ current: CGPoint?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let a = anchor, let c = current.map(clamp) else { return }
        let r = rect(a, c)
        let round = min(Self.corner, r.width / 2, r.height / 2)
        edge.path = CGPath(roundedRect: r, cornerWidth: round, cornerHeight: round, transform: nil)
        pane?.isHidden = false; pane?.frame = r.insetBy(dx: -GlassFrame.width, dy: -GlassFrame.width)
        if pane == nil { casing.path = edge.path }
        // He stays up and left of where the drag began, whichever way it goes. Only his rotation changes.
        let off = guySize * 0.42 + (pane == nil ? 0 : GlassFrame.width), m = guySize / 2
        guy.isHidden = false
        guy.position = CGPoint(x: min(max(a.x - off, m), bounds.width - m),
                               y: min(max(a.y + off, m), bounds.height - m))
        let turn = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : -hypot(c.x - a.x, c.y - a.y) / 140
        guy.setAffineTransform(CGAffineTransform(rotationAngle: turn))
    }
    func crop(to p: CGPoint) -> CGImage? {
        guard let a = anchor else { return nil }
        let r = rect(a, clamp(p))
        guard r.width >= 5, r.height >= 5 else { return nil }
        let kx = CGFloat(image.width) / bounds.width, ky = CGFloat(image.height) / bounds.height
        return image.cropping(to: CGRect(x: r.minX * kx, y: (bounds.height - r.maxY) * ky, width: r.width * kx, height: r.height * ky).integral)
    }

    override func mouseDown(with e: NSEvent) { begin(convert(e.locationInWindow, from: nil)) }
    override func mouseDragged(with e: NSEvent) { update(convert(e.locationInWindow, from: nil)) }
    override func mouseUp(with e: NSEvent) { if anchor != nil { onDone(crop(to: convert(e.locationInWindow, from: nil))) } }
    override func rightMouseDown(with e: NSEvent) { onDone(nil) }
    override func keyDown(with e: NSEvent) { if e.keyCode == UInt16(kVK_Escape) { onDone(nil) } }
}

// MARK: - Liquid Glass (plain material before macOS 26)

extension View {
    @ViewBuilder func glass<S: Shape>(in shape: S) -> some View {
        if #available(macOS 26.0, *) { glassEffect(.regular, in: shape) } else { background(.regularMaterial, in: shape) }
    }
    /// Denser glass, so small text stays readable over any window.
    @ViewBuilder func windowGlass() -> some View {
        if #available(macOS 26.0, *) { glassEffect(.regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.72)), in: Rectangle()) }
        else { background(.regularMaterial, in: Rectangle()) }
    }
    @ViewBuilder func glassButton() -> some View {
        if #available(macOS 26.0, *) { buttonStyle(.glass) } else { self }
    }
}

// MARK: - Pill

final class PillModel: ObservableObject {
    @Published var title = ""
    @Published var detail = ""
    @Published var busy = false
}

struct PillView: View {
    static let height: CGFloat = 60
    @ObservedObject var model: PillModel
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        HStack(spacing: 12) {
            TimelineView(.animation(paused: !model.busy || still)) { t in
                Image(nsImage: art("guy")).resizable().scaledToFit().frame(width: 38, height: 38)
                    .rotationEffect(.degrees(model.busy && !still ? t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) * 400 : 0))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title).font(.system(size: 13, weight: .semibold))
                if !model.detail.isEmpty { Text(model.detail).font(.system(size: 12)).foregroundStyle(.primary.opacity(0.85)) }
            }
            .lineLimit(1)
        }
        .padding(.leading, 14).padding(.trailing, 22)
        .frame(height: Self.height)
        .glass(in: Capsule())
        // Glass in a background app is drawn without its bright rim, so add one: light from the top left, a glint bottom right.
        .overlay {
            Capsule().strokeBorder(LinearGradient(stops: [.init(color: .white.opacity(0.75), location: 0), .init(color: .white.opacity(0.12), location: 0.35),
                                                          .init(color: .white.opacity(0.08), location: 0.7), .init(color: .white.opacity(0.5), location: 1)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
        }
        .background { Capsule().fill(.black.opacity(0.28)).blur(radius: 9).offset(y: 4).mask { Rectangle().padding(-30).overlay { Capsule().blendMode(.destinationOut) }.compositingGroup() } }
        .padding(.horizontal, 40) // room for the shadow
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Every message uses the same panel in the same place, so the pill never changes height.
@MainActor final class Toast {
    let panel: NSPanel
    private let model = PillModel()
    private var serial = 0
    init() {
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 540, height: PillView.height + 60),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .statusBar; panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: PillView(model: model))
        host.sizingOptions = []
        panel.contentView = host
    }
    func show(_ title: String, _ detail: String = "", busy: Bool = false, on screen: NSScreen?) {
        serial += 1
        let mine = serial
        model.title = title; model.detail = detail; model.busy = busy
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? .zero
        panel.setFrameOrigin(CGPoint(x: area.midX - panel.frame.width / 2, y: area.minY + 30))
        NSAnimationContext.runAnimationGroup { $0.duration = 0; panel.animator().alphaValue = 1 }
        panel.orderFrontRegardless()
        guard !busy else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (detail.count > 40 ? 3.5 : 2)) { [weak self] in
            guard let self, self.serial == mine else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; self.panel.animator().alphaValue = 0 }, completionHandler: {
                MainActor.assumeIsolated { if self.serial == mine { self.model.busy = false; self.panel.orderOut(nil) } }
            })
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @AppStorage("showMenuIcon") private var showMenuIcon = true
    @AppStorage("joinLines") private var joinLines = false
    @State private var shortcut = Prefs.shortcut
    @State private var recording = false
    @State private var monitor: Any?
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var problem = ""
    var body: some View {
        Form {
            Section {
                LabeledContent("Shortcut") {
                    Button(recording ? "Press new keys…" : shortcut) { recording ? stop() : record() }.glassButton()
                }
                Toggle("Join lines into one paragraph", isOn: $joinLines)
            }
            Section {
                Toggle("Show menu bar icon", isOn: $showMenuIcon)
                Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { on in
                    do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; problem = "" }
                    catch { problem = "Couldn't change the login setting: \(error.localizedDescription)" }
                    atLogin = SMAppService.mainApp.status == .enabled
                }))
            } footer: {
                Text(problem.isEmpty ? "With the icon hidden, open 3CS OCR again to get back to this window." : problem)
                    .font(.callout).foregroundStyle(.primary.opacity(0.7))
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollDisabled(true)
        .frame(width: 400, height: 262)
        .background { Color.clear.windowGlass().ignoresSafeArea() }
        .onDisappear { stop() }
    }
    private func record() {
        recording = true; problem = ""
        HotKey.shared.disable()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            let f = e.modifierFlags
            guard !f.isDisjoint(with: [.command, .control, .option]) else { problem = "Include ⌘, ⌃ or ⌥ in the shortcut."; return nil }
            let mods = (f.contains(.command) ? cmdKey : 0) | (f.contains(.shift) ? shiftKey : 0)
                | (f.contains(.option) ? optionKey : 0) | (f.contains(.control) ? controlKey : 0)
            let base = e.characters(byApplyingModifiers: [])?.uppercased() ?? ""
            let printable = base.unicodeScalars.first.map { $0.value > 32 && $0.value < 0xF700 && $0.value != 127 } ?? false
            let label = e.keyCode == UInt16(kVK_Space) ? "Space" : base
            guard printable || label == "Space" else { problem = "Use a letter, number, symbol or Space."; return nil }
            let old = ["keyCode", "keyMods", "keyLabel"].map { ($0, Prefs.d.object(forKey: $0)) }
            Prefs.d.set(Int(e.keyCode), forKey: "keyCode"); Prefs.d.set(mods, forKey: "keyMods"); Prefs.d.set(label, forKey: "keyLabel")
            let ok = HotKey.shared.enable()
            if !ok { old.forEach { Prefs.d.set($0.1, forKey: $0.0) } }
            stop()
            problem = ok ? "" : "Another app already uses that shortcut."
            return nil
        }
    }
    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { HotKey.shared.enable() }
        recording = false
        shortcut = Prefs.shortcut
    }
}

// MARK: - App

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem?
    fileprivate(set) var settings: NSWindow?
    private var overlays: [OverlayPanel] = []
    private var busy = false
    private var job = 0
    private static let patience = 6.0
    private let toast = Toast()
    private var observer: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        allowCursorInBackground()
        HotKey.shared.action = { [weak self] in self?.capture() }
        let ok = HotKey.shared.enable()
        syncMenuIcon()
        Task.detached(priority: .utility) { warmUp() }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { self?.syncMenuIcon() }
        }
        if !Prefs.d.bool(forKey: "launchedBefore") || !ok {
            Prefs.d.set(true, forKey: "launchedBefore")
            openSettings()
        }
    }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { openSettings(); return false }

    private func syncMenuIcon() {
        if Prefs.d.bool(forKey: "showMenuIcon") {
            guard item == nil else { return }
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let img = art("menu"); img.size = NSSize(width: 19, height: 19); img.isTemplate = true
            i.button?.image = img
            i.button?.setAccessibilityLabel("3CS OCR")
            let menu = NSMenu(); menu.delegate = self; i.menu = menu
            item = i
        } else if let i = item { NSStatusBar.system.removeStatusItem(i); item = nil }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let label = Prefs.d.string(forKey: "keyLabel") ?? "", m = Prefs.d.integer(forKey: "keyMods")
        let grab = menu.addItem(withTitle: "Capture Text", action: #selector(capture), keyEquivalent: label == "Space" ? " " : label.lowercased())
        grab.target = self
        grab.keyEquivalentModifierMask = NSEvent.ModifierFlags([(cmdKey, .command), (shiftKey, .shift), (optionKey, .option), (controlKey, .control)]
            .compactMap { (bit: Int, flag: NSEvent.ModifierFlags) in m & bit != 0 ? flag : nil })
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Quit 3CS OCR", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }
    @objc func openSettings() {
        if settings == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "3CS OCR"; w.styleMask = [.titled, .closable, .fullSizeContentView]; w.titlebarAppearsTransparent = true
            w.isOpaque = false; w.backgroundColor = .clear; w.isReleasedWhenClosed = false; w.center()
            settings = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    @objc func capture() {
        guard !busy else { return }
        guard CGPreflightScreenCaptureAccess() else { askForAccess(); return }
        busy = true
        Task {
            do {
                // Freeze every screen first, so menus and videos stay put while selecting.
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                var shots: [(NSScreen, CGImage)] = []
                for screen in NSScreen.screens {
                    let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                    guard let display = content.displays.first(where: { $0.displayID == id }) else { continue }
                    let cfg = SCStreamConfiguration()
                    cfg.width = Int(screen.frame.width * screen.backingScaleFactor)
                    cfg.height = Int(screen.frame.height * screen.backingScaleFactor)
                    cfg.showsCursor = false
                    shots.append((screen, try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)))
                }
                guard !shots.isEmpty else { throw CocoaError(.featureUnsupported) }
                showOverlays(shots)
            } catch {
                busy = false
                toast.show("Couldn't capture the screen", error.localizedDescription, on: nil)
            }
        }
    }
    private func showOverlays(_ shots: [(NSScreen, CGImage)]) {
        for (screen, image) in shots {
            let p = OverlayPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .screenSaver; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false; p.animationBehavior = .none
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let v = SelectionView(frame: CGRect(origin: .zero, size: screen.frame.size), image: image)
            v.onDone = { [weak self] crop in self?.finish(crop, on: screen) }
            p.contentView = v
            p.setFrame(screen.frame, display: true)
            p.orderFrontRegardless()
            overlays.append(p)
        }
        let under = overlays.first { $0.frame.contains(NSEvent.mouseLocation) } ?? overlays.first
        under?.makeKey()
        under?.makeFirstResponder(under?.contentView)
        Crosshair.hold()
    }
    private func finish(_ crop: CGImage?, on screen: NSScreen) {
        overlays.forEach { $0.orderOut(nil) }
        overlays = []
        Crosshair.release()
        guard let crop else { busy = false; return }
        toast.show("Reading…", busy: true, on: screen)
        let join = Prefs.d.bool(forKey: "joinLines")
        job += 1
        let mine = job
        // The first read in a new language can take macOS a minute to prepare. Stop waiting, but let it finish
        // preparing in the background. A late result is dropped so it can't replace something copied since.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { [weak self] in
            guard let self, self.busy, self.job == mine else { return }
            self.job += 1; self.busy = false
            self.toast.show("Not ready for this yet", "macOS may be setting up the language. Try again soon.", on: screen)
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try recognize(crop, joinLines: join) } }.value
            guard job == mine else { return }
            busy = false
            switch result {
            case .success(let text) where !text.isEmpty:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                toast.show("Copied", text.replacingOccurrences(of: "\n", with: " "), on: screen)
            case .success: toast.show("No text found", "Your clipboard hasn't changed.", on: screen)
            case .failure(let e): toast.show("Couldn't read that", e.localizedDescription, on: screen)
            }
        }
    }
    private func askForAccess() {
        if !Prefs.d.bool(forKey: "askedForScreen") {
            Prefs.d.set(true, forKey: "askedForScreen")
            CGRequestScreenCaptureAccess()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Allow 3CS OCR to see your screen"
        a.informativeText = "Turn on 3CS OCR in the screen recording settings, then quit and reopen it."
        a.addButton(withTitle: "Open System Settings"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }
}

// MARK: - Entry point, with two command-line checks used for testing

let args = CommandLine.arguments
Prefs.registerDefaults()
func loadCG(_ p: String) -> CGImage? { NSImage(contentsOfFile: p)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
func writePNG(_ rep: NSBitmapImageRep, _ p: String) { try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: p)) }

if args.count == 3, args[1] == "--ocr" {
    guard let i = loadCG(args[2]) else { print("can't read image"); exit(1) }
    do { print(try recognize(i, joinLines: false)); exit(0) } catch { print(error); exit(1) }
}
if args.count == 2, args[1] == "--warmup" { let t = Date(); warmUp(); print("warm-up", Date().timeIntervalSince(t)); exit(0) }
if args.count == 9, args[1] == "--render", let i = loadCG(args[2]) { // image out.png crop.png x0 y0 x1 y1 (points at 2x)
    let n = args[5...8].compactMap(Double.init), size = CGSize(width: i.width / 2, height: i.height / 2)
    let v = SelectionView(frame: CGRect(origin: .zero, size: size), image: i)
    let end = CGPoint(x: n[2], y: n[3])
    v.begin(CGPoint(x: n[0], y: n[1])); v.update(end); v.layoutSubtreeIfNeeded(); CATransaction.flush()
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: i.width, pixelsHigh: i.height, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let g = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    g.scaleBy(x: 2, y: 2); v.layer!.render(in: g)
    writePNG(rep, args[3])
    if let c = v.crop(to: end) { writePNG(NSBitmapImageRep(cgImage: c), args[4]) }
    exit(0)
}

if args.count >= 2, args[1] == "--cursor-test" { // small boxes under the pointer, while another app is in front
    let a = NSApplication.shared
    a.setActivationPolicy(.accessory); a.finishLaunching()
    if !args.contains("nofix") { allowCursorInBackground() }
    func wait(_ t: Double) { let end = Date().addingTimeInterval(t); while Date() < end { if let e = a.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { a.sendEvent(e) } } }
    func sys() -> String { NSCursor.currentSystem.map { "\($0.image.size.width)x\($0.image.size.height)@\($0.hotSpot.x),\($0.hotSpot.y)" } ?? "nil" }
    let x = NSCursor.crosshair
    print("crosshair is \(x.image.size.width)x\(x.image.size.height)@\(x.hotSpot.x),\(x.hotSpot.y)")
    let c = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let want = "\(x.image.size.width)x\(x.image.size.height)@\(x.hotSpot.x),\(x.hotSpot.y)", hold = !args.contains("nohold")
    wait(0.3); a.deactivate(); wait(0.2)
    var good = 0, back = 0, active = 0
    for _ in 1...10 {
        let m = NSEvent.mouseLocation
        let p = OverlayPanel(contentRect: CGRect(x: m.x - 60, y: m.y - 60, width: 120, height: 120), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .screenSaver; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
        p.contentView = SelectionView(frame: CGRect(x: 0, y: 0, width: 120, height: 120), image: c.makeImage()!)
        p.orderFrontRegardless(); p.makeKey()
        if hold { Crosshair.hold() } else { NSCursor.crosshair.set() }
        wait(0.2); let one = sys(); wait(0.2); let two = sys()
        if one == want && two == want { good += 1 }
        if a.isActive { active += 1 }
        p.orderOut(nil)
        if hold { Crosshair.release() } else { NSCursor.arrow.set() }
        wait(0.25); if sys() != want { back += 1 }
    }
    print("crosshair shown \(good)/10, pointer restored \(back)/10, app in front \(active)/10")
    exit(0)
}

if args.count == 4, args[1] == "--shots", let page = loadCG(args[2]) { // photographs only this app's own windows over a mock page
    let dir = args[3], a = NSApplication.shared
    a.setActivationPolicy(.accessory)
    let screen = NSScreen.main!, area = CGRect(x: screen.frame.midX - 450, y: screen.visibleFrame.minY, width: 900, height: 525)
    let back = NSWindow(contentRect: area, styleMask: .borderless, backing: .buffered, defer: false)
    back.level = .floating; back.contentView = NSImageView(image: NSImage(cgImage: page, size: area.size))
    func snap(_ name: String) async {
        do {
            try await Task.sleep(nanoseconds: 700_000_000)
            let c = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
            let mine = c.windows.filter { $0.owningApplication?.processID == getpid() }
            let cfg = SCStreamConfiguration(); cfg.width = 1800; cfg.height = 1050; cfg.showsCursor = false
            cfg.sourceRect = CGRect(x: area.minX - screen.frame.minX, y: screen.frame.maxY - area.maxY, width: area.width, height: area.height)
            let i = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: c.displays.first { $0.displayID == id }!, including: mine), configuration: cfg)
            writePNG(NSBitmapImageRep(cgImage: i), "\(dir)/\(name).png")
        } catch { try? "\(name): \(error)\n".write(toFile: "\(dir)/error.txt", atomically: true, encoding: .utf8) }
    }
    Task { @MainActor in
        back.orderFrontRegardless()
        let v = SelectionView(frame: CGRect(origin: .zero, size: area.size), image: page), p = OverlayPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar; p.isReleasedWhenClosed = false; p.contentView = v; p.orderFrontRegardless()
        v.begin(CGPoint(x: 140, y: 425)); v.update(CGPoint(x: 500, y: 325)); await snap("select-light")
        v.begin(CGPoint(x: 140, y: 130)); v.update(CGPoint(x: 500, y: 60)); await snap("select-dark")
        p.orderOut(nil)
        let t = Toast()
        t.show("Reading…", busy: true, on: screen); await snap("pill-reading")
        t.show("Copied", "Meeting moved to Thursday at 14:30, bring the invoice and your laptop", on: screen); await snap("pill-copied")
        t.show("No text found", "Your clipboard hasn't changed.", on: screen); await snap("pill-none")
        t.show("Not ready for this yet", "macOS may be setting up the language. Try again soon.", on: screen); await snap("pill-slow")
        t.panel.orderOut(nil)
        let d = AppDelegate(); d.openSettings(); d.settings?.level = .statusBar
        d.settings?.setFrameOrigin(CGPoint(x: area.midX - 200, y: area.minY + 100)); await snap("settings")
        exit(0)
    }
    a.run()
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
