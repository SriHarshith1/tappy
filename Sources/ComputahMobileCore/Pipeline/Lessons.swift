import Foundation

/// What went wrong with a tap.
public enum LessonKind: String, Sendable, Codable {
    /// The screen did not change.
    case noEffect
    /// It led somewhere Tappy had to go back from.
    case deadEnd
}

/// Local memory of taps that failed, per app. Code uses it to rank menus; no model, no training, no upload.
/// Only element taps are remembered ("tap “Top Telugu Hits”"); scrolls and other moves are not.
public protocol LessonStore: Sendable {
    func penalty(app: String, summary: String) -> Int
    func record(app: String, summary: String, _ kind: LessonKind)
    /// The tap worked in a finished task: forget its failures.
    func forgive(app: String, summary: String)
}

struct LessonBook: Codable {
    struct Entry: Codable { var noEffect = 0, deadEnd = 0 }
    var entries: [String: Entry] = [:]

    static func key(_ app: String, _ summary: String) -> String { "\(app)|\(summary)" }
    static func remembered(_ summary: String) -> Bool { summary.hasPrefix("tap “") && !Recovery.isDismiss(summary) }

    func penalty(_ app: String, _ summary: String) -> Int {
        guard let e = entries[Self.key(app, summary)] else { return 0 }
        return min(60, 10 * e.noEffect + 25 * e.deadEnd)
    }

    mutating func record(_ app: String, _ summary: String, _ kind: LessonKind) {
        guard Self.remembered(summary) else { return }
        var e = entries[Self.key(app, summary)] ?? Entry()
        switch kind {
        case .noEffect: e.noEffect += 1
        case .deadEnd: e.deadEnd += 1
        }
        entries[Self.key(app, summary)] = e
        if entries.count > 2_000 { entries.removeValue(forKey: entries.keys.first!) }
    }

    mutating func forgive(_ app: String, _ summary: String) { entries.removeValue(forKey: Self.key(app, summary)) }
}

public final class MemoryLessonStore: LessonStore, @unchecked Sendable {
    private let lock = NSLock()
    private var book = LessonBook()
    public init() {}
    public var count: Int { lock.withLock { book.entries.count } }
    public func penalty(app: String, summary: String) -> Int { lock.withLock { book.penalty(app, summary) } }
    public func record(app: String, summary: String, _ kind: LessonKind) { lock.withLock { book.record(app, summary, kind) } }
    public func forgive(app: String, summary: String) { lock.withLock { book.forgive(app, summary) } }
}

/// One JSON file, e.g. in the App Group container.
public final class FileLessonStore: LessonStore, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var book: LessonBook

    public init(url: URL) {
        self.url = url
        book = (try? JSONDecoder().decode(LessonBook.self, from: Data(contentsOf: url))) ?? LessonBook()
    }

    public func penalty(app: String, summary: String) -> Int { lock.withLock { book.penalty(app, summary) } }
    public func record(app: String, summary: String, _ kind: LessonKind) { lock.withLock { book.record(app, summary, kind); save() } }
    public func forgive(app: String, summary: String) { lock.withLock { book.forgive(app, summary); save() } }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(book).write(to: url, options: .atomic)
    }
}

extension Array where Element == MenuItem {
    /// Lessons applied to a menu: failed taps move down, and taps that failed badly drop out while others remain.
    func ranked(by lessons: (any LessonStore)?, app: String) -> [MenuItem] {
        guard let lessons else { return self }
        let scored = enumerated().map { (item: $0.element, order: $0.offset, penalty: lessons.penalty(app: app, summary: $0.element.summary)) }
        let usable = scored.filter { $0.penalty < 25 }
        let pool = usable.contains(where: { $0.item.id != ActionMenu.doneID }) ? usable : scored
        return pool.sorted { ($0.penalty, $0.order) < ($1.penalty, $1.order) }.map(\.item)
    }
}
