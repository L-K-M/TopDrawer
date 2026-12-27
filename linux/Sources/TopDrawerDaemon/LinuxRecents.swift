import Foundation
import MacDring
#if os(Linux)
import CShims
#endif

/// One recents/fresh entry as the daemon reports it over `GetRecents`. `date` is Unix
/// epoch seconds (the ranking date: last-used for Recents, date-added for Fresh).
public struct RecentEntry: Codable, Equatable, Sendable {
    public let path: String
    public let name: String
    public let date: Double
}

extension RecentEntry {
    init(_ hit: RecentFileHit) {
        self.init(path: hit.url.path, name: hit.name, date: hit.date.timeIntervalSince1970)
    }
}

// MARK: - recently-used.xbel (the system Recents source)

/// Parses `recently-used.xbel` (the freedesktop/GTK recent-files list). Pure — takes
/// the file's text — so it unit-tests against fixtures on either platform. Each
/// `<bookmark href="file://…" visited="…" …>` becomes a `RecentFileHit` ranked by its
/// `visited` (last-opened) timestamp, falling back to `modified` then `added`.
///
/// It scans the start tags itself (`XMLTagScanner`) because Foundation's `XMLParser`
/// links `libxml2.so.2` into the daemon, and libxml2 2.14 changed that library name:
/// a package built on Ubuntu 24.04 then doesn't install on Ubuntu 26.04 or openSUSE
/// Tumbleweed.
public enum XbelParser {
    public static func parse(_ xml: String) -> [RecentFileHit] {
        var scanner = XMLTagScanner(xml)
        var hits: [RecentFileHit] = []
        while let attributes = scanner.nextStartTag(named: "bookmark") {
            if let hit = recentFile(attributes) { hits.append(hit) }
        }
        return hits
    }

    private static func recentFile(_ attributes: [String: String]) -> RecentFileHit? {
        guard let href = attributes["href"],
              let url = URL(string: href), url.isFileURL else { return nil }
        // Rank by when the file was last opened; older exporters omit `visited`, so fall
        // back to `modified` then `added`.
        guard let stamp = attributes["visited"] ?? attributes["modified"] ?? attributes["added"],
              let date = parseTimestamp(stamp) else { return nil }
        let fileURL = url.standardizedFileURL
        return RecentFileHit(url: fileURL, name: fileURL.lastPathComponent, date: date)
    }

    /// XBEL timestamps are ISO-8601 (`2024-06-03T12:00:00Z`), sometimes with fractional
    /// seconds. Try both.
    private static let isoPlain = ISO8601DateFormatter()
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static func parseTimestamp(_ s: String) -> Date? {
        isoPlain.date(from: s) ?? isoFractional.date(from: s)
    }
}

/// Reads the start tags of an XML document, enough for the flat attributes XBEL uses.
/// Comments, CDATA, processing instructions and the DOCTYPE are skipped, so a tag inside
/// them doesn't count. Malformed markup ends the scan; tags before it were still returned.
struct XMLTagScanner {
    private let bytes: [UInt8]
    private var index = 0

    init(_ xml: String) { bytes = Array(xml.utf8) }

    /// The decoded attributes of the next `<name …>` or `<name …/>`, or nil at the end.
    mutating func nextStartTag(named name: String) -> [String: String]? {
        while let open = bytes[index...].firstIndex(of: UInt8(ascii: "<")) {
            index = open + 1
            if skip("!--") {
                guard skip(past: "-->") else { return nil }
            } else if skip("![CDATA[") {
                guard skip(past: "]]>") else { return nil }
            } else if skip("?") {
                guard skip(past: "?>") else { return nil }
            } else if skip("!") {
                guard skipDeclaration() else { return nil }
            } else if skip("/") {
                guard skip(past: ">") else { return nil }
            } else {
                let tag = readName()
                guard !tag.isEmpty, let attributes = readAttributes() else { return nil }
                if tag == name { return attributes }
            }
        }
        index = bytes.count
        return nil
    }

    /// `name="value"` pairs up to and including the closing `>` or `/>`.
    private mutating func readAttributes() -> [String: String]? {
        var attributes: [String: String] = [:]
        while true {
            skipWhitespace()
            if skip(">") || skip("/>") { return attributes }
            let name = readName()
            skipWhitespace()
            guard !name.isEmpty, skip("=") else { return nil }
            skipWhitespace()
            guard index < bytes.count else { return nil }
            let quote = bytes[index]
            guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'"),
                  let end = bytes[(index + 1)...].firstIndex(of: quote) else { return nil }
            guard let value = Self.decode(bytes[(index + 1)..<end]) else { return nil }
            attributes[name] = value
            index = end + 1
        }
    }

    /// A DOCTYPE: quoted strings and a bracketed internal subset may both contain `>`.
    private mutating func skipDeclaration() -> Bool {
        var depth = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                guard let end = bytes[index...].firstIndex(of: byte) else { return false }
                index = end + 1
            case UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: ">") where depth <= 0: return true
            default: break
            }
        }
        return false
    }

    private mutating func readName() -> String {
        let start = index
        while index < bytes.count, !Self.endsName(bytes[index]) { index += 1 }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func skipWhitespace() {
        while index < bytes.count, Self.isWhitespace(bytes[index]) { index += 1 }
    }

    /// Consumes `literal` if it is next.
    private mutating func skip(_ literal: StaticString) -> Bool {
        let wanted = UnsafeBufferPointer(start: literal.utf8Start, count: literal.utf8CodeUnitCount)
        guard bytes[index...].starts(with: wanted) else { return false }
        index += wanted.count
        return true
    }

    /// Moves behind the next occurrence of `terminator`.
    private mutating func skip(past terminator: StaticString) -> Bool {
        while index < bytes.count {
            if skip(terminator) { return true }
            index += 1
        }
        return false
    }

    /// Replaces the predefined entities and character references. An unknown or
    /// unterminated reference is an error, as in any XML parser without a DTD.
    private static func decode(_ raw: ArraySlice<UInt8>) -> String? {
        guard raw.contains(UInt8(ascii: "&")) else { return String(decoding: raw, as: UTF8.self) }
        var text = ""
        var rest = raw
        while let ampersand = rest.firstIndex(of: UInt8(ascii: "&")) {
            text += String(decoding: rest[..<ampersand], as: UTF8.self)
            guard let end = rest[ampersand...].firstIndex(of: UInt8(ascii: ";")),
                  let character = character(for: String(decoding: rest[(ampersand + 1)..<end], as: UTF8.self))
            else { return nil }
            text.append(character)
            rest = rest[(end + 1)...]
        }
        return text + String(decoding: rest, as: UTF8.self)
    }

    private static func character(for reference: String) -> Character? {
        switch reference {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default: break
        }
        let code: UInt32?
        if reference.hasPrefix("#x") {
            code = UInt32(reference.dropFirst(2), radix: 16)
        } else if reference.hasPrefix("#") {
            code = UInt32(reference.dropFirst())
        } else {
            code = nil
        }
        guard let code, code != 0, let scalar = Unicode.Scalar(code) else { return nil }
        return Character(scalar)
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\n")
            || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
    }

    private static func endsName(_ byte: UInt8) -> Bool {
        isWhitespace(byte) || byte == UInt8(ascii: "=") || byte == UInt8(ascii: ">")
            || byte == UInt8(ascii: "/") || byte == UInt8(ascii: "<")
            || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'")
    }
}

/// The system Recents source: `$XDG_DATA_HOME/recently-used.xbel`, parsed and filtered
/// to the last-used window.
public enum RecentlyUsedFile {
    /// `$XDG_DATA_HOME/recently-used.xbel` (default `~/.local/share/recently-used.xbel`).
    /// A relative `$XDG_DATA_HOME` is treated as unset (XDG spec), matching TrashLocation.
    public static func location(environment: [String: String], home: URL) -> URL {
        let base: URL
        if let xdg = environment["XDG_DATA_HOME"], xdg.hasPrefix("/") {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            base = home.appendingPathComponent(".local/share", isDirectory: true)
        }
        return base.appendingPathComponent("recently-used.xbel")
    }

    /// The most-recently-used files from `xbel`, within the last-used window, newest
    /// first, capped to `limit`. Pure over an injected clock + file text.
    public static func hits(xbel: String, limit: Int, now: Date = Date()) -> [RecentFileHit] {
        let cutoff = now.addingTimeInterval(-RecentQueryMode.lastUsed.window)
        return Array(XbelParser.parse(xbel)
            .filter { $0.date >= cutoff }
            .sorted { $0.date > $1.date }
            .prefix(limit))
    }
}

// MARK: - Birth time (Fresh dateAdded)

#if os(Linux)
/// The Linux `dateAdded` for `FreshScanner`: the file's birth time via `statx`
/// (`CShims.topdrawer_file_btime`), falling back to its modification time when the
/// filesystem doesn't record a birth time — FreshScanner's ladder, minus the macOS
/// Date-Added attribute Linux doesn't have.
public func linuxDateAdded(_ url: URL) -> Date? {
    if let nanos = birthTimeNanos(ofPath: url.path) {
        return Date(timeIntervalSince1970: TimeInterval(nanos) / 1e9)
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attrs?[.modificationDate] as? Date
}

private func birthTimeNanos(ofPath path: String) -> Int64? {
    let value = path.withCString { topdrawer_file_btime($0) }
    return value >= 0 ? value : nil
}
#endif

/// The Fresh source: `FreshScanner`'s ranking over the standard landing zones, with the
/// Linux birth-time `dateAdded`. (Empty off Linux, where there's no birth-time shim.)
public enum LinuxFresh {
    public static func hits(scopes: [URL] = FreshLister.scopes(), limit: Int, now: Date = Date()) -> [RecentFileHit] {
        #if os(Linux)
        return FreshScanner.results(scopes: scopes, limit: limit, now: now, dateAdded: linuxDateAdded)
        #else
        return []
        #endif
    }
}

// MARK: - Provider seam

/// The daemon's source of Recents/Fresh hits: `LinuxRecentsProvider` reads the real
/// `recently-used.xbel` and runs the fresh scan in production; a fake drives the D-Bus
/// tests deterministically.
public protocol RecentsProviding: Sendable {
    /// System recents (from `recently-used.xbel`), newest first, capped to `limit`.
    func systemRecents(limit: Int) -> [RecentFileHit]
    /// Freshly-arrived files (birth-time ranked), newest first, capped to `limit`.
    func fresh(limit: Int) -> [RecentFileHit]
}

public struct LinuxRecentsProvider: RecentsProviding {
    private let xbelURL: URL
    private let freshScopes: [URL]

    public init(xbelURL: URL, freshScopes: [URL] = FreshLister.scopes()) {
        self.xbelURL = xbelURL
        self.freshScopes = freshScopes
    }

    public func systemRecents(limit: Int) -> [RecentFileHit] {
        guard let xml = try? String(contentsOf: xbelURL, encoding: .utf8) else { return [] }
        // The xbel keeps entries for files long since moved or trashed; macOS recents
        // (Spotlight-backed) only ever list live files. Filter here — the impure
        // boundary — so `RecentlyUsedFile.hits` stays pure/testable; over-fetch so dead
        // entries don't starve the result below `limit`.
        return Array(RecentlyUsedFile.hits(xbel: xml, limit: limit * 4)
            .filter { FileManager.default.fileExists(atPath: $0.url.path) }
            .prefix(limit))
    }

    public func fresh(limit: Int) -> [RecentFileHit] {
        LinuxFresh.hits(scopes: freshScopes, limit: limit)
    }
}

/// A `RecentsProviding` decorator that serves the wrapped provider's last result for
/// `ttl` seconds. `GetRecents` is served per tab, so a frontend holding several
/// recents/fresh tabs would otherwise pay the full xbel parse + the fresh statx sweep
/// once per tab per refresh.
///
/// `invalidate()` drops both buckets; the daemon calls it before every `RecentsChanged`
/// signal, so a cached snapshot never survives a change the watchers saw. Changes the
/// daemon can't see (an xbel rewrite preserving mtime) age out within `ttl` anyway.
public final class CachedRecentsProvider: RecentsProviding, @unchecked Sendable {
    private enum Bucket { case system, fresh }

    private let wrapped: RecentsProviding
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: [Bucket: (at: Date, limit: Int, hits: [RecentFileHit])] = [:]
    /// Bumped by `invalidate()`. A fetch that started under an older generation may
    /// have read pre-change state, so its result is returned but never cached.
    private var generation: UInt64 = 0

    public init(wrapping wrapped: RecentsProviding, ttl: TimeInterval = 2,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.wrapped = wrapped
        self.ttl = ttl
        self.now = now
    }

    public func systemRecents(limit: Int) -> [RecentFileHit] {
        serve(.system, limit: limit) { wrapped.systemRecents(limit: $0) }
    }

    public func fresh(limit: Int) -> [RecentFileHit] {
        serve(.fresh, limit: limit) { wrapped.fresh(limit: $0) }
    }

    public func invalidate() {
        lock.lock()
        cached = [:]
        generation &+= 1
        lock.unlock()
    }

    private func serve(_ bucket: Bucket, limit: Int,
                       fetch: (Int) -> [RecentFileHit]) -> [RecentFileHit] {
        lock.lock()
        // A cached fetch whose requested limit covers this call is complete for it,
        // even when the provider returned fewer hits than asked.
        if let entry = cached[bucket], entry.limit >= limit,
           now().timeIntervalSince(entry.at) < ttl {
            lock.unlock()
            return Array(entry.hits.prefix(limit))
        }
        let startedGeneration = generation
        lock.unlock()
        // Fetch outside the lock — a slow provider (the statx sweep) must not serialize
        // unrelated buckets. Concurrent misses may both fetch; last writer wins, which
        // is fine: same inputs, same result. An `invalidate()` during the fetch means
        // the inputs changed, so that result must not outlive the call.
        let hits = fetch(limit)
        lock.lock()
        if generation == startedGeneration { cached[bucket] = (now(), limit, hits) }
        lock.unlock()
        return hits
    }
}

// MARK: - Tab lookup (raw launcher JSON)

/// The bits of a tab the daemon needs to answer `GetRecents`, read straight from the
/// launcher JSON so the daemon doesn't depend on MacDring's (module-internal) `Tab`
/// type — the same raw-JSON approach `LauncherDocumentSource` uses.
public struct TabInfo: Equatable {
    public let id: String
    public let kind: String
    public let recentsSource: String?   // "macDring" / "system" / "both" for a recents tab

    /// Whether this recents tab draws (in part) from the system source
    /// (`recently-used.xbel`) — recentsSource `system` or `both`. The single predicate
    /// both `recentsHits` and the `RecentsChanged` fan-out use, so they can't drift
    /// (a macDring-only tab neither serves xbel data nor should be signalled on an xbel
    /// change).
    public var servesSystemRecents: Bool {
        let source = recentsSource ?? "macDring"
        return source == "system" || source == "both"
    }

    /// Whether this recents tab draws (in part) from Top Drawer's own launch history
    /// (`RecentsStore`) — recentsSource `macDring` (the default) or `both`. Populated by
    /// `Launch` recording into the recorder (LP-19).
    public var servesMacDringRecents: Bool {
        let source = recentsSource ?? "macDring"
        return source == "macDring" || source == "both"
    }
}

public enum LauncherTabs {
    /// Every tab in the launcher JSON, as `TabInfo`. Tolerant of a malformed document
    /// (returns an empty list).
    public static func all(in json: String) -> [TabInfo] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tabs = root["tabs"] as? [[String: Any]] else { return [] }
        return tabs.compactMap { tab in
            guard let id = tab["id"] as? String else { return nil }
            return TabInfo(id: id,
                           kind: tab["kind"] as? String ?? "items",
                           recentsSource: tab["recentsSource"] as? String)
        }
    }

    public static func find(id: String, in json: String) -> TabInfo? {
        all(in: json).first { $0.id == id }
    }
}
