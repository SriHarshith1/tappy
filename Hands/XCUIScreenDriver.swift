import XCTest
import ComputahMobileCore

/// `ScreenDriver` over XCUITest: reads the foreground app's accessibility tree and sends taps, typing and gestures.
/// XCUITest may drive any app on the device, which is what lets Computah act beyond Siri.
final class XCUIScreenDriver: ScreenDriver, @unchecked Sendable {
    private static let springboard = "com.apple.springboard"
    private let catalog: Catalog
    /// Touched only on the main actor.
    private var currentID = XCUIScreenDriver.springboard
    private var frames: [String: CGRect] = [:]
    private var lastValues: [String: String] = [:]
    /// Elements per snapshot; deeper trees are truncated rather than slowing every step.
    private let maxElements = 400

    init(catalog: Catalog) { self.catalog = catalog }

    nonisolated func snapshot() async throws -> ScreenSnapshot {
        try await Task.sleep(for: .milliseconds(400)) // let animations settle
        return try await MainActor.run { try self.read() }
    }

    nonisolated func perform(_ action: ScreenAction) async throws -> ActionReceipt {
        try await MainActor.run { try self.act(action) }
    }

    // MARK: Read

    @MainActor private func foreground() -> XCUIApplication {
        let current = XCUIApplication(bundleIdentifier: currentID)
        if current.state == .runningForeground { return current }
        for entry in catalog.apps where entry.bundleID != Self.springboard {
            let app = XCUIApplication(bundleIdentifier: entry.bundleID)
            if app.state == .runningForeground {
                currentID = entry.bundleID
                return app
            }
        }
        currentID = Self.springboard
        return XCUIApplication(bundleIdentifier: Self.springboard)
    }

    @MainActor private func read() throws -> ScreenSnapshot {
        let app = foreground()
        let root = try app.snapshot()
        let screen = root.frame
        var elements: [ScreenElement] = []
        var keyboard = false
        frames = [:]
        lastValues = [:]

        func walk(_ node: XCUIElementSnapshot) {
            guard elements.count < maxElements else { return }
            if node.elementType == .keyboard { keyboard = true; return }
            if let role = Self.role(node.elementType, label: node.label) {
                let frame = node.frame
                let visible = frame.width >= 4 && frame.height >= 4 && frame.intersects(screen)
                let label = node.label.isEmpty ? (node.placeholderValue ?? node.identifier) : node.label
                if visible || role != .staticText {
                    let id = "e\(elements.count + 1)"
                    let value = role == .secureTextField ? "" : ((node.value as? String) ?? (node.value as? NSNumber)?.stringValue ?? "")
                    elements.append(ScreenElement(id: id, role: role, label: String(label.prefix(120)), value: String(value.prefix(200)),
                        frame: .init(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
                        enabled: node.isEnabled, selected: node.isSelected, visible: visible))
                    frames[id] = frame
                    lastValues[id] = value
                }
            }
            node.children.forEach(walk)
        }
        walk(root)
        let name = catalog.apps.first { $0.bundleID == currentID }?.name ?? currentID
        return ScreenSnapshot(bundleID: currentID, appName: name, elements: elements, keyboardVisible: keyboard)
    }

    static func role(_ type: XCUIElement.ElementType, label: String) -> ScreenElement.Role? {
        switch type {
        case .button: .button
        case .cell: .cell
        case .link: .link
        case .tab: .tab
        case .switch, .toggle: .toggle
        case .slider: .slider
        case .textField, .textView: .textField
        case .secureTextField: .secureTextField
        case .searchField: .searchField
        case .staticText: label.isEmpty ? nil : .staticText
        case .image, .icon: label.isEmpty ? nil : .image
        // Custom controls (React Native, Flutter, SwiftUI) often appear as labelled "other" elements.
        case .other: label.isEmpty ? nil : .other
        default: nil
        }
    }

    // MARK: Act

    @MainActor private func act(_ action: ScreenAction) throws -> ActionReceipt {
        switch action {
        case .openApp(let bundleID):
            XCUIApplication(bundleIdentifier: bundleID).activate()
            currentID = bundleID
        case .openURL(let url):
            XCUIDevice.shared.system.open(url)
        case .home:
            XCUIDevice.shared.press(.home)
            currentID = Self.springboard
        case .tap(let id):
            guard let point = center(id) else { return ActionReceipt(dispatched: false, detail: "element \(id) is no longer on screen") }
            point.tap()
        case .type(let id, let text):
            guard let point = center(id) else { return ActionReceipt(dispatched: false, detail: "field \(id) is no longer on screen") }
            point.tap()
            let app = foreground()
            let existing = lastValues[id] ?? ""
            if !existing.isEmpty {
                app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count))
            }
            app.typeText(text)
        case .submit(let id):
            if let point = center(id), !(lastValues[id] ?? "").isEmpty { point.tap() }
            foreground().typeText("\n")
        case .swipe(let direction):
            let app = foreground()
            switch direction {
            case .up: app.swipeUp()
            case .down: app.swipeDown()
            case .left: app.swipeLeft()
            case .right: app.swipeRight()
            }
        case .back:
            let app = foreground()
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)))
        }
        return ActionReceipt(dispatched: true)
    }

    @MainActor private func center(_ id: String) -> XCUICoordinate? {
        guard let frame = frames[id] else { return nil }
        let app = foreground()
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY))
    }
}
