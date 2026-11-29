#if os(macOS)
import AppKit
import ApplicationServices
import ComputahMobileCore

/// Tappy's "Hands" on the Mac: reads the front app through the Accessibility API and acts on it.
/// It produces the same `ScreenSnapshot` as the iPhone runner, so playbooks, menus, recovery and lessons work unchanged.
/// Needs Accessibility permission (System Settings › Privacy & Security › Accessibility).
final class MacScreenDriver: ScreenDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var byID: [String: AXUIElement] = [:]
    private var lastTarget: NSRunningApplication?
    private let ownBundleID = Bundle.main.bundleIdentifier ?? "com.example.tappy.mac"
    private var observer: NSObjectProtocol?
    /// Elements read per snapshot, so a huge window cannot stall a step.
    var maxElements = 300

    init() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != self.ownBundleID else { return }
            self.lock.withLock { self.lastTarget = app }
        }
    }

    static var trusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that leads to the Accessibility setting.
    static func requestTrust() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// For tests: read this app instead of the front one (it is not brought to the front).
    var pinned: String?
    /// The app Tappy just opened. Since macOS 14 a background process cannot bring an app to the front, so the
    /// opened app may stay behind another one: Tappy follows it anyway, for two minutes after the last open.
    private var opened: (bundleID: String, at: Date)?

    /// The app Tappy works on: the app it just opened, else the front app, else the last app in front before Tappy.
    func target() -> NSRunningApplication? {
        if let pinned { return NSRunningApplication.runningApplications(withBundleIdentifier: pinned).first }
        if let opened = lock.withLock({ self.opened }), Date().timeIntervalSince(opened.at) < 120,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: opened.bundleID).first {
            return app
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownBundleID { return front }
        return lock.withLock { lastTarget }
    }

    // MARK: Read

    func snapshot() async throws -> ScreenSnapshot {
        let first = try await read()
        // Electron apps build their tree a moment after the accessibility flag is first set: read once more.
        guard first.elements.isEmpty, first.bundleID != ScreenSnapshot.home.bundleID else { return first }
        try await Task.sleep(for: .milliseconds(600))
        return try await read()
    }

    private func read() async throws -> ScreenSnapshot {
        guard Self.trusted, let app = target(), let bundle = app.bundleIdentifier else { return .home }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 1.0)
        // Chromium and Electron apps (Spotify, Chrome, Slack) expose their web content only when an assistive tool asks.
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)   // Chromium browsers

        var roots: [AXUIElement] = []
        if let focused: AXUIElement = Self.element(axApp, kAXFocusedWindowAttribute) { roots.append(focused) }
        for window in Self.elements(axApp, kAXWindowsAttribute) where !roots.contains(where: { CFEqual($0, window) }) {
            roots.append(window)
        }

        // Web pages nest deeply (a YouTube result sits 50+ levels down): browsers get a deeper, longer read.
        let browser = Playbooks.browsers.contains(bundle)
        let maxDepth = browser ? 120 : 40
        let budget = browser ? 12_000 : maxElements * 8
        var found: [(AXUIElement, ScreenElement)] = []
        var queue = roots.map { ($0, 0) }
        var head = 0
        while head < queue.count, found.count < maxElements, head < budget {
            let (node, depth) = queue[head]
            head += 1
            if let element = Self.describe(node, id: "e\(found.count + 1)") { found.append((node, element)) }
            if depth < maxDepth { queue += Self.elements(node, kAXChildrenAttribute).map { ($0, depth + 1) } }
        }
        lock.withLock { byID = Dictionary(uniqueKeysWithValues: found.map { ($0.1.id, $0.0) }) }
        return ScreenSnapshot(bundleID: bundle, appName: app.localizedName ?? bundle, elements: found.map(\.1))
    }

    /// One accessibility node as a Tappy element, or nil for layout-only nodes (their children are still read).
    static func describe(_ node: AXUIElement, id: String) -> ScreenElement? {
        let role: String = value(node, kAXRoleAttribute) ?? ""
        let subrole: String = value(node, kAXSubroleAttribute) ?? ""
        let kind: ScreenElement.Role
        switch role {
        case "AXButton", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle": kind = .button
        case "AXRow", "AXCell", "AXOutlineRow": kind = .cell
        case "AXLink": kind = .link
        case "AXRadioButton", "AXTab": kind = .tab
        case "AXCheckBox": kind = .toggle
        case "AXSlider": kind = .slider
        case "AXTextField", "AXTextArea", "AXComboBox":
            kind = subrole == "AXSearchField" ? .searchField : subrole == "AXSecureTextField" ? .secureTextField : .textField
        case "AXSearchField": kind = .searchField
        case "AXStaticText": kind = .staticText
        case "AXImage": kind = .image
        default: return nil
        }
        let text: String = (value(node, kAXValueAttribute) as String?) ?? ""
        var label = [value(node, kAXTitleAttribute) as String?, value(node, kAXDescriptionAttribute) as String?]
            .compactMap { $0 }.first { !$0.isEmpty } ?? ""
        if label.isEmpty && kind == .staticText { label = text }
        if label.isEmpty && (kind == .cell || kind == .link || kind == .button) { label = firstText(under: node) }
        if label.isEmpty && kind == .image { return nil }
        if label.isEmpty && kind != .textField && kind != .searchField { return nil }

        let frame = Self.frame(node)
        let onScreen = frame.width > 2 && frame.height > 2
            && NSScreen.screens.contains { screen in
                // AX uses top-left origin across all screens; compare in that space.
                let f = screen.frame
                let top = (NSScreen.screens.first?.frame.maxY ?? f.maxY) - f.maxY
                return CGRect(x: f.minX, y: top, width: f.width, height: f.height)
                    .intersects(CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height))
            }
        return ScreenElement(id: id, role: kind, label: String(label.prefix(120)),
                             value: kind == .staticText || kind == .secureTextField ? "" : String(text.prefix(120)),
                             frame: frame, enabled: (value(node, kAXEnabledAttribute) as Bool?) ?? true,
                             selected: (value(node, kAXSelectedAttribute) as Bool?) ?? false, visible: onScreen)
    }

    /// The first text inside a row or link, used as its label ("Telugu Melodies").
    static func firstText(under node: AXUIElement, depth: Int = 0) -> String {
        guard depth < 4 else { return "" }
        for child in elements(node, kAXChildrenAttribute) {
            if (value(child, kAXRoleAttribute) as String?) == "AXStaticText",
               let text: String = value(child, kAXValueAttribute), !text.isEmpty { return text }
            let inner = firstText(under: child, depth: depth + 1)
            if !inner.isEmpty { return inner }
        }
        return ""
    }

    // MARK: Act

    func perform(_ action: ScreenAction) async throws -> ActionReceipt {
        guard Self.trusted else { return ActionReceipt(dispatched: false, detail: "Tappy needs Accessibility permission.") }
        let app = target()
        switch action {
        case .openApp(let bundleID):
            // Web apps (YouTube on the Mac) open their site in the default browser.
            if let site = Self.webApps[bundleID] {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                guard let browserURL = NSWorkspace.shared.urlForApplication(toOpen: site),
                      let launched = try? await NSWorkspace.shared.open([site], withApplicationAt: browserURL, configuration: config) else {
                    return ActionReceipt(dispatched: false, detail: "No browser opened \(site).")
                }
                follow(launched.bundleIdentifier ?? "", launched)
                break
            }
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                return ActionReceipt(dispatched: false, detail: "\(bundleID) is not installed.")
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            let launched = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
            follow(bundleID, launched)
        case .openURL(let url):
            // Open each link in its own app: another app may also claim "spotify:" (a live run opened it in Sonora).
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            if let owner = Self.schemeApps[url.scheme?.lowercased() ?? ""],
               let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: owner) {
                guard let launched = try? await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) else {
                    return ActionReceipt(dispatched: false, detail: "\(owner) did not open the link.")
                }
                follow(owner, launched)
            } else {
                // Web links: the default browser opens them; follow that browser.
                guard let browserURL = NSWorkspace.shared.urlForApplication(toOpen: url),
                      let launched = try? await NSWorkspace.shared.open([url], withApplicationAt: browserURL, configuration: config) else {
                    return ActionReceipt(dispatched: false, detail: "No app opens \(url.scheme ?? "this link").")
                }
                follow(launched.bundleIdentifier ?? "", launched)
            }
        case .tap(let id):
            guard let node = node(id) else { return ActionReceipt(dispatched: false, detail: "That control is gone.") }
            app?.activate()
            if AXUIElementPerformAction(node, kAXPressAction as CFString) != .success {
                if (Self.value(node, kAXRoleAttribute) as String?) == "AXRow" {
                    AXUIElementSetAttributeValue(node, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                }
                Self.click(Self.frame(node))
            }
        case .type(let id, let text):
            guard let node = node(id) else { return ActionReceipt(dispatched: false, detail: "That field is gone.") }
            app?.activate()
            AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            if AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, text as CFString) != .success {
                Self.click(Self.frame(node))
                Self.typeText(text, pid: app?.processIdentifier)
            }
        case .submit(let id):
            if let node = node(id) { AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
            app?.activate()
            Self.key(36, pid: app?.processIdentifier)   // Return
        case .swipe(let direction):
            app?.activate()
            Self.scroll(direction == .up ? -8 : 8, pid: app?.processIdentifier)
        case .back:
            app?.activate()
            Self.key(33, flags: .maskCommand, pid: app?.processIdentifier)   // ⌘[
        case .home:
            return ActionReceipt(dispatched: false, detail: "There is no Home Screen on the Mac.")
        }
        try await Task.sleep(for: .milliseconds(900))   // let the app settle before the next read
        return ActionReceipt(dispatched: true)
    }

    private func node(_ id: String) -> AXUIElement? { lock.withLock { byID[id] } }

    /// Remember the app just opened and ask it to come forward (macOS may refuse; Tappy follows it either way).
    private func follow(_ bundleID: String, _ app: NSRunningApplication?) {
        guard !bundleID.isEmpty else { return }
        lock.withLock { opened = (bundleID, Date()) }
        app?.activate()
    }

    /// The app that must open each link scheme.
    static let schemeApps = ["spotify": "com.spotify.client", "music": "com.apple.Music", "maps": "com.apple.Maps",
                             "shortcuts": "com.apple.shortcuts"]
    /// Catalog "apps" that are websites on the Mac.
    static let webApps = ["youtube.web": URL(string: "https://www.youtube.com")!]

    // MARK: Accessibility helpers

    static func value<T>(_ node: AXUIElement, _ attribute: String) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &raw) == .success, let raw else { return nil }
        return raw as? T
    }

    static func element(_ node: AXUIElement, _ attribute: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &raw) == .success, let raw,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    static func elements(_ node: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &raw) == .success,
              let array = raw as? [AnyObject] else { return [] }
        return array.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        }
    }

    static func frame(_ node: AXUIElement) -> ScreenElement.Frame {
        var point = CGPoint.zero, size = CGSize.zero
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(node, kAXPositionAttribute as CFString, &raw) == .success, let raw,
           CFGetTypeID(raw) == AXValueGetTypeID() { AXValueGetValue(raw as! AXValue, .cgPoint, &point) }
        raw = nil
        if AXUIElementCopyAttributeValue(node, kAXSizeAttribute as CFString, &raw) == .success, let raw,
           CFGetTypeID(raw) == AXValueGetTypeID() { AXValueGetValue(raw as! AXValue, .cgSize, &size) }
        return ScreenElement.Frame(x: point.x, y: point.y, width: size.width, height: size.height)
    }

    // MARK: Events

    static func click(_ frame: ScreenElement.Frame) {
        let point = CGPoint(x: frame.center.x, y: frame.center.y)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
    }

    static func key(_ code: CGKeyCode, flags: CGEventFlags = [], pid: pid_t?) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
        }
    }

    static func typeText(_ text: String, pid: pid_t?) {
        for scalar in text.utf16 {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                var unit = scalar
                event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
            }
        }
    }

    static func scroll(_ lines: Int32, pid: pid_t?) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else { return }
        if let pid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
    }
}
#endif
