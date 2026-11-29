import Foundation

/// An app Tappy may open. iOS cannot list installed apps, so the catalog is curated and user-extendable.
public struct AppEntry: Sendable, Equatable, Codable {
    public let bundleID: String
    public let name: String
    public var aliases: [String]
    public init(_ bundleID: String, _ name: String, aliases: [String] = []) {
        self.bundleID = bundleID
        self.name = name
        self.aliases = aliases
    }
}

/// A deep link that jumps past several taps. `{q}` is replaced by a percent-encoded value from the request.
public struct LinkTemplate: Sendable, Equatable, Codable {
    public let id: String
    public let summary: String
    public let template: String
    /// The app this link opens, so the menu can say "Search Spotify for …".
    public var appID: String?
    public init(_ id: String, _ summary: String, _ template: String, app appID: String? = nil) {
        self.id = id
        self.summary = summary
        self.template = template
        self.appID = appID
    }

    public var takesValue: Bool { template.contains("{q}") }

    public func url(value: String?) -> URL? {
        guard takesValue else { return URL(string: template) }
        guard let value, !value.isEmpty,
              let encoded = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=?#+:/")))
        else { return nil }
        return URL(string: template.replacingOccurrences(of: "{q}", with: encoded))
    }
}

public struct Catalog: Sendable, Equatable, Codable {
    public var apps: [AppEntry]
    public var links: [LinkTemplate]
    public init(apps: [AppEntry], links: [LinkTemplate]) {
        precondition(Set(apps.map(\.bundleID)).count == apps.count && Set(links.map(\.id)).count == links.count, "Duplicate catalog IDs")
        self.apps = apps
        self.links = links
    }

    public static let standard = Catalog(apps: [
        AppEntry("com.apple.springboard", "Home Screen", aliases: ["home"]),
        AppEntry("com.apple.Preferences", "Settings"),
        AppEntry("com.apple.mobilesafari", "Safari", aliases: ["browser"]),
        AppEntry("com.apple.MobileSMS", "Messages", aliases: ["iMessage", "texts"]),
        AppEntry("com.apple.mobilephone", "Phone"),
        AppEntry("com.apple.mobilemail", "Mail"),
        AppEntry("com.apple.mobilecal", "Calendar"),
        AppEntry("com.apple.reminders", "Reminders"),
        AppEntry("com.apple.mobilenotes", "Notes"),
        AppEntry("com.apple.Maps", "Maps", aliases: ["Apple Maps"]),
        AppEntry("com.apple.Music", "Music", aliases: ["Apple Music"]),
        AppEntry("com.apple.camera", "Camera"),
        AppEntry("com.apple.mobileslideshow", "Photos"),
        AppEntry("com.apple.shortcuts", "Shortcuts"),
        AppEntry("com.spotify.client", "Spotify"),
        AppEntry("com.google.ios.youtube", "YouTube"),
        AppEntry("net.whatsapp.WhatsApp", "WhatsApp"),
        AppEntry("com.burbn.instagram", "Instagram"),
        AppEntry("com.ubercab.UberClient", "Uber"),
        AppEntry("com.google.Maps", "Google Maps"),
        AppEntry("com.netflix.Netflix", "Netflix"),
    ], links: [
        LinkTemplate("spotify_search", "Open Spotify search results for words from the request.", "spotify:search:{q}", app: "com.spotify.client"),
        LinkTemplate("youtube_search", "Open YouTube search results for words from the request.", "youtube://results?search_query={q}", app: "com.google.ios.youtube"),
        LinkTemplate("music_search", "Open Apple Music search for words from the request.", "music://music.apple.com/search?term={q}", app: "com.apple.Music"),
        LinkTemplate("maps_search", "Search Apple Maps for a place from the request.", "maps://?q={q}", app: "com.apple.Maps"),
        LinkTemplate("maps_directions", "Start Apple Maps directions to a place from the request.", "maps://?daddr={q}", app: "com.apple.Maps"),
        LinkTemplate("web_search", "Search the web in Safari for words from the request.", "https://duckduckgo.com/?q={q}", app: "com.apple.mobilesafari"),
        LinkTemplate("run_shortcut", "Run the user's Shortcut whose name is in the request.", "shortcuts://run-shortcut?name={q}", app: "com.apple.shortcuts"),
        LinkTemplate("sms_compose", "Start a new text message with a body from the request.", "sms:&body={q}", app: "com.apple.MobileSMS"),
    ])

    /// macOS apps for Tappy on the Mac. Spotify and Apple Music keep their iOS bundle IDs, so the play playbook works
    /// the same. YouTube has no Mac app: it is a web search in the default browser.
    public static let mac = Catalog(apps: [
        AppEntry("com.apple.finder", "Finder", aliases: ["files"]),
        AppEntry("com.apple.systempreferences", "System Settings", aliases: ["settings", "system preferences"]),
        AppEntry("com.apple.Safari", "Safari", aliases: ["browser"]),
        AppEntry("com.apple.MobileSMS", "Messages", aliases: ["imessage", "texts"]),
        AppEntry("com.apple.mail", "Mail"),
        AppEntry("com.apple.iCal", "Calendar"),
        AppEntry("com.apple.reminders", "Reminders"),
        AppEntry("com.apple.Notes", "Notes"),
        AppEntry("com.apple.Maps", "Maps", aliases: ["Apple Maps"]),
        AppEntry("com.apple.Music", "Music", aliases: ["Apple Music"]),
        AppEntry("com.apple.Photos", "Photos"),
        AppEntry("com.apple.shortcuts", "Shortcuts"),
        AppEntry("com.spotify.client", "Spotify"),
        AppEntry("com.apple.Terminal", "Terminal"),
        AppEntry("com.google.Chrome", "Google Chrome", aliases: ["chrome"]),
        AppEntry("youtube.web", "YouTube"),   // a website on the Mac: opens in the default browser
    ], links: [
        LinkTemplate("spotify_search", "Open Spotify search results for words from the request.", "spotify:search:{q}", app: "com.spotify.client"),
        LinkTemplate("music_search", "Open Apple Music search for words from the request.", "music://music.apple.com/search?term={q}", app: "com.apple.Music"),
        LinkTemplate("maps_search", "Search Apple Maps for a place from the request.", "maps://?q={q}", app: "com.apple.Maps"),
        LinkTemplate("maps_directions", "Start Apple Maps directions to a place from the request.", "maps://?daddr={q}", app: "com.apple.Maps"),
        LinkTemplate("web_search", "Search the web for words from the request.", "https://duckduckgo.com/?q={q}", app: "com.apple.Safari"),
        LinkTemplate("youtube_web", "Search YouTube on the web for words from the request.", "https://www.youtube.com/results?search_query={q}", app: "youtube.web"),
        LinkTemplate("run_shortcut", "Run the user's Shortcut whose name is in the request.", "shortcuts://run-shortcut?name={q}", app: "com.apple.shortcuts"),
    ])
}
