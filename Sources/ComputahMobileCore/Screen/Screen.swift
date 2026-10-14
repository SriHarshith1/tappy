import Foundation

/// One element of the foreground app's accessibility tree, as Hands reads it.
public struct ScreenElement: Sendable, Equatable, Codable {
    public enum Role: String, Sendable, Codable {
        case button, cell, link, tab, toggle, slider, textField, secureTextField, searchField, staticText, image, other
    }
    public struct Frame: Sendable, Equatable, Codable {
        public var x, y, width, height: Double
        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x; self.y = y; self.width = width; self.height = height
        }
        public var center: (x: Double, y: Double) { (x + width / 2, y + height / 2) }
    }

    public let id: String
    public let role: Role
    public var label: String
    public var value: String
    public var frame: Frame
    public var enabled: Bool
    public var selected: Bool
    /// On screen and large enough to tap.
    public var visible: Bool

    public init(id: String, role: Role, label: String, value: String = "", frame: Frame = .init(x: 0, y: 0, width: 44, height: 44),
                enabled: Bool = true, selected: Bool = false, visible: Bool = true) {
        self.id = id
        self.role = role
        self.label = label
        self.value = value
        self.frame = frame
        self.enabled = enabled
        self.selected = selected
        self.visible = visible
    }

    public var acceptsText: Bool { role == .textField || role == .searchField }
}

public struct ScreenSnapshot: Sendable, Equatable, Codable {
    /// Foreground app bundle ID (`com.apple.springboard` on the Home Screen).
    public let bundleID: String
    public let appName: String
    public let elements: [ScreenElement]
    public var keyboardVisible: Bool

    public init(bundleID: String, appName: String, elements: [ScreenElement], keyboardVisible: Bool = false) {
        self.bundleID = bundleID
        self.appName = appName
        self.elements = elements
        self.keyboardVisible = keyboardVisible
    }

    public static let home = ScreenSnapshot(bundleID: "com.apple.springboard", appName: "Home Screen", elements: [])

    public func element(_ id: String) -> ScreenElement? { elements.first { $0.id == id } }

    /// Short scene summary for the model. Secure field values are never included.
    public var scene: String {
        let texts = elements.filter { $0.role == .staticText && $0.visible && !$0.label.isEmpty }.map(\.label)
        let selected = elements.filter(\.selected).map(\.label).filter { !$0.isEmpty }
        return "app=\(appName) (\(bundleID)); keyboard=\(keyboardVisible); selected=\(selected.joined(separator: ", "))\n"
            + "text: " + String(texts.joined(separator: " | ").prefix(1_500))
    }
}

public enum SwipeDirection: String, Sendable, Codable { case up, down, left, right }

public enum ScreenAction: Sendable, Equatable, Codable {
    case openApp(bundleID: String)
    case openURL(URL)
    case tap(elementID: String)
    case type(elementID: String, text: String)
    case submit(elementID: String)
    /// Finger direction: `.up` reveals content below.
    case swipe(SwipeDirection)
    /// Edge swipe from the left, the iOS back gesture.
    case back
    case home
}

public struct ActionReceipt: Sendable, Equatable, Codable {
    public let dispatched: Bool
    public let detail: String
    public init(dispatched: Bool, detail: String = "") {
        self.dispatched = dispatched
        self.detail = detail
    }
}

/// Reads and drives the phone. On device this is `XCUIScreenDriver` in the Hands runner.
public protocol ScreenDriver: Sendable {
    func snapshot() async throws -> ScreenSnapshot
    func perform(_ action: ScreenAction) async throws -> ActionReceipt
}
