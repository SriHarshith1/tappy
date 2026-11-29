import Foundation

/// Finds an element again in a later snapshot. Element IDs change between snapshots; role and label do not.
public struct ElementMatch: Sendable, Equatable, Codable {
    public let role: ScreenElement.Role
    public let label: String

    public init(role: ScreenElement.Role, label: String) {
        self.role = role
        self.label = label
    }

    public init(_ element: ScreenElement) { self.init(role: element.role, label: element.label) }

    public func find(in screen: ScreenSnapshot) -> ScreenElement? {
        screen.elements.first { $0.role == role && $0.label == label && SafetyPolicy.isOffered($0) }
    }
}

/// A value in a recipe step: fixed text, or a slot filled from the request.
public enum RecipeText: Sendable, Equatable, Codable {
    case literal(String)
    case slot(String)

    public func resolve(_ slots: [String: String]) -> String? {
        switch self {
        case .literal(let text): text
        case .slot(let name): slots[name]
        }
    }
}

/// One replayable step. The loop records these with literal values; `Recipe.make` turns values into slots.
public enum RecipeStep: Sendable, Equatable, Codable {
    case openApp(bundleID: String)
    case openLink(id: String, value: RecipeText?)
    case tap(ElementMatch)
    case type(ElementMatch, RecipeText)
    case submit(ElementMatch)
    case swipe(SwipeDirection)
    case back
    case home

    var values: [String] {
        switch self {
        case .openLink(_, .literal(let v)?), .type(_, .literal(let v)): [v]
        default: []
        }
    }

    func slotted(_ slotFor: (String) -> String?) -> RecipeStep {
        func map(_ text: RecipeText) -> RecipeText {
            if case .literal(let v) = text, let name = slotFor(v) { return .slot(name) }
            return text
        }
        switch self {
        case .openLink(let id, let value?): return .openLink(id: id, value: map(value))
        case .type(let match, let value): return .type(match, map(value))
        default: return self
        }
    }
}

/// Request words, normalized for matching but kept in original form for slot values.
struct RequestWords: Equatable {
    let normalized: [String]
    let original: [String]

    init(_ text: String) {
        let trim = CharacterSet.punctuationCharacters.union(.symbols).subtracting(CharacterSet(charactersIn: "{}"))
        var normalized: [String] = [], original: [String] = []
        for raw in text.split(whereSeparator: \.isWhitespace) {
            let word = raw.lowercased().trimmingCharacters(in: trim)
            guard !word.isEmpty else { continue }
            normalized.append(word)
            original.append(String(raw))
        }
        self.normalized = normalized
        self.original = original
    }
}

/// The navigation of a task that worked, with request values replaced by slots.
public struct Recipe: Sendable, Equatable, Codable {
    /// Normalized request with slots, e.g. `play {s0} on spotify`.
    public let template: String
    public let steps: [RecipeStep]
    public let taskClass: TaskClass
    public var uses: Int

    public init(template: String, steps: [RecipeStep], taskClass: TaskClass, uses: Int = 0) {
        self.template = template
        self.steps = steps
        self.taskClass = taskClass
        self.uses = uses
    }

    /// Builds a recipe from a request and the literal steps that completed it.
    public static func make(command: String, steps: [RecipeStep], taskClass: TaskClass) -> Recipe {
        var words = RequestWords(command).normalized
        var slots: [String: String] = [:] // literal value → slot name
        for value in steps.flatMap(\.values) where slots[value] == nil {
            let target = RequestWords(value).normalized
            guard !target.isEmpty, target.count <= words.count else { continue }
            for start in 0...(words.count - target.count) where Array(words[start..<start + target.count]) == target {
                let name = "s\(slots.count)"
                slots[value] = name
                words.replaceSubrange(start..<start + target.count, with: ["{\(name)}"])
                break
            }
        }
        return Recipe(template: words.joined(separator: " "), steps: steps.map { $0.slotted { slots[$0] } }, taskClass: taskClass)
    }

    /// Slot values when the request fits this recipe's template, or nil.
    public func match(_ command: String) -> [String: String]? {
        let pattern = template.split(separator: " ").map(String.init)
        let request = RequestWords(command)
        var slots: [String: String] = [:]
        func isSlot(_ word: String) -> String? {
            word.hasPrefix("{") && word.hasSuffix("}") && word.count > 2 ? String(word.dropFirst().dropLast()) : nil
        }
        func walk(_ p: Int, _ r: Int) -> Bool {
            if p == pattern.count { return r == request.normalized.count }
            guard let name = isSlot(pattern[p]) else {
                return r < request.normalized.count && request.normalized[r] == pattern[p] && walk(p + 1, r + 1)
            }
            // A slot takes one or more words; try the shortest first.
            var end = r + 1
            while end <= request.normalized.count {
                let value = Self.unquote(request.original[r..<end].joined(separator: " "))
                if let earlier = slots[name], earlier != value { end += 1; continue }
                let had = slots[name]
                slots[name] = value
                if walk(p + 1, end) { return true }
                slots[name] = had
                end += 1
            }
            return false
        }
        return walk(0, 0) ? slots : nil
    }

    static func unquote(_ text: String) -> String {
        var text = text
        let quotes: Set<Character> = ["\"", "'", "“", "”", "‘", "’"]
        while let f = text.first, let l = text.last, text.count >= 2, quotes.contains(f), quotes.contains(l) {
            text = String(text.dropFirst().dropLast())
        }
        while let l = text.last, ",.!?;:".contains(l) { text.removeLast() }
        return text
    }

    /// Short plan for the review question, e.g. `open Spotify, type “x” into “Search”`.
    public func plan(slots: [String: String], catalog: Catalog) -> String {
        steps.map { step -> String in
            switch step {
            case .openApp(let id): "open \(catalog.apps.first { $0.bundleID == id }?.name ?? id)"
            case .openLink(let id, let value): "open \(id)" + (value?.resolve(slots).map { " for “\($0)”" } ?? "")
            case .tap(let m): "tap “\(m.label)”"
            case .type(let m, let value): "type “\(value.resolve(slots) ?? "")” into “\(m.label)”"
            case .submit(let m): "press Return in “\(m.label)”"
            case .swipe(let d): d == .up ? "scroll down" : "scroll"
            case .back: "go back"
            case .home: "go to the Home Screen"
            }
        }.joined(separator: ", ")
    }
}

/// A recipe that fits a request, with its slot values.
public struct RecipeMatch: Sendable, Equatable {
    public let recipe: Recipe
    public let slots: [String: String]
}

/// The recipe cache.
public protocol RecipeStore: Sendable {
    func lookup(_ command: String) -> RecipeMatch?
    func save(_ recipe: Recipe)
}

/// Shared logic: most-used recipe wins; saving the same template replaces it and keeps its use count.
struct RecipeBook: Codable {
    var recipes: [Recipe] = []

    func lookup(_ command: String) -> RecipeMatch? {
        recipes.sorted { $0.uses > $1.uses }.lazy.compactMap { r in r.match(command).map { RecipeMatch(recipe: r, slots: $0) } }.first
    }

    mutating func save(_ recipe: Recipe) {
        var recipe = recipe
        if let i = recipes.firstIndex(where: { $0.template == recipe.template }) {
            recipe.uses = max(recipe.uses, recipes[i].uses) + 1
            recipes[i] = recipe
        } else {
            recipe.uses = max(recipe.uses, 1)
            recipes.append(recipe)
        }
    }
}

public final class MemoryRecipeStore: RecipeStore, @unchecked Sendable {
    private let lock = NSLock()
    private var book = RecipeBook()
    public init(_ recipes: [Recipe] = []) { book.recipes = recipes }
    public var recipes: [Recipe] { lock.withLock { book.recipes } }
    public func lookup(_ command: String) -> RecipeMatch? { lock.withLock { book.lookup(command) } }
    public func save(_ recipe: Recipe) { lock.withLock { book.save(recipe) } }
}

/// One JSON file, e.g. in the App Group container so the app and Hands share it.
public final class FileRecipeStore: RecipeStore, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var book: RecipeBook

    public init(url: URL) {
        self.url = url
        book = (try? JSONDecoder().decode(RecipeBook.self, from: Data(contentsOf: url))) ?? RecipeBook()
    }

    public func lookup(_ command: String) -> RecipeMatch? { lock.withLock { book.lookup(command) } }

    public func save(_ recipe: Recipe) {
        lock.withLock {
            book.save(recipe)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(book).write(to: url, options: .atomic)
        }
    }
}
