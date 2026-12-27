import XCTest
import MacDring
@testable import TopDrawerDaemon

/// Pure tests for the xbel parser, the recents window/sort, the file location, and the
/// launcher-tab lookup — the LP-18 acceptance's "xbel fixture tests". Cross-platform:
/// no real `recently-used.xbel`, `statx`, or bus is touched.
final class LinuxRecentsTests: XCTestCase {

    private let xbel = """
    <?xml version="1.0" encoding="UTF-8"?>
    <xbel version="1.0">
      <bookmark href="file:///home/alice/Documents/report.pdf" added="2026-08-01T09:00:00Z" modified="2026-08-02T09:00:00Z" visited="2026-08-20T12:00:00Z"/>
      <bookmark href="file:///home/alice/Downloads/pic%20one.png" added="2026-08-01T09:00:00Z" visited="2026-08-25T08:30:00Z"/>
      <bookmark href="http://example.com/not-a-file" visited="2026-08-25T09:00:00Z"/>
      <bookmark href="file:///home/alice/old.txt" visited="2020-01-01T00:00:00Z"/>
    </xbel>
    """

    // MARK: - Parser

    func testParseExtractsFileBookmarksWithVisitedDate() {
        let hits = XbelParser.parse(xbel)
        XCTAssertEqual(hits.count, 3, "three file:// bookmarks; the http one is skipped")
        // reduce(into:) not Dictionary(uniqueKeysWithValues:) — recents routinely hold
        // the same basename in different folders, and the latter traps on a duplicate key.
        let byName = hits.reduce(into: [String: RecentFileHit]()) { $0[$1.name] = $1 }
        XCTAssertNotNil(byName["report.pdf"])
        // %20 decodes back to a space in the path.
        XCTAssertEqual(byName["pic one.png"]?.url.path, "/home/alice/Downloads/pic one.png")
    }

    func testParseSkipsNonFileHrefs() {
        XCTAssertFalse(XbelParser.parse(xbel).contains { $0.url.absoluteString.contains("example.com") })
    }

    func testParseIgnoresGarbage() {
        XCTAssertTrue(XbelParser.parse("not xml at all").isEmpty)
        XCTAssertTrue(XbelParser.parse("").isEmpty)
    }

    /// GTK escapes `&` and quotes in hrefs; GLib writes `'` as `&apos;` or `&#39;`.
    func testParseDecodesEntitiesInHrefs() {
        let xml = """
        <xbel><bookmark href="file:///home/alice/Tom%20&amp;%20Jerry&apos;s%20&#39;95&#x27;.txt" visited="2026-08-20T12:00:00Z"/></xbel>
        """
        XCTAssertEqual(XbelParser.parse(xml).map(\.name), ["Tom & Jerry's '95'.txt"])
    }

    /// The files GTK writes: a namespace per application, nested metadata, `>` inside a
    /// quoted value, and single quotes.
    func testParseReadsBookmarksWithNestedMetadata() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <xbel version="1.0"
              xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks"
              xmlns:mime="http://www.freedesktop.org/standards/shared-mime-info">
          <bookmark href="file:///home/alice/a.txt" added="2026-08-01T09:00:00.123456Z" modified="2026-08-02T09:00:00.123456Z" visited="2026-08-20T12:00:00.123456Z">
            <info>
              <metadata owner="http://freedesktop.org">
                <mime:mime-type type="text/plain"/>
                <bookmark:applications>
                  <bookmark:application name="gedit" exec="&apos;gedit %u&apos;" modified="2026-08-02T09:00:00.123456Z" count="2"/>
                </bookmark:applications>
              </metadata>
            </info>
          </bookmark>
          <bookmark href='file:///home/alice/b.txt'
                    title="x > y"
                    visited='2026-08-21T12:00:00Z'></bookmark>
        </xbel>
        """
        XCTAssertEqual(XbelParser.parse(xml).map(\.url.path), ["/home/alice/a.txt", "/home/alice/b.txt"])
    }

    func testParseSkipsCommentsCDATAAndDoctype() {
        let hidden = #"<bookmark href="file:///hidden.txt" visited="2026-08-20T12:00:00Z"/>"#
        let xml = """
        <?xml version="1.0"?>
        <!DOCTYPE xbel PUBLIC "+//IDN python.org//DTD XBEL 1.0//EN" "http://example.com/a>b.dtd" [<!ENTITY x "]>">]>
        <xbel><!-- \(hidden) --><title><![CDATA[\(hidden)]]></title>
        <bookmark href="file:///shown.txt" visited="2026-08-20T12:00:00Z"/></xbel>
        """
        XCTAssertEqual(XbelParser.parse(xml).map(\.url.path), ["/shown.txt"])
    }

    /// A file cut off mid-write still yields the bookmarks before the damage.
    func testParseKeepsBookmarksBeforeMalformedMarkup() {
        let good = #"<xbel><bookmark href="file:///a.txt" visited="2026-08-20T12:00:00Z"/>"#
        for tail in [#"<bookmark href="file:///b.t"#, #"<bookmark href=file:///b.txt visited="x"/>"#,
                     #"<bookmark href="file:///b&nope;.txt" visited="2026-08-20T12:00:00Z"/>"#,
                     "<", "<!-- open", "<bookmark", "<![CDATA[", "<!DOCTYPE [", "<?pi", "</xbel"] {
            XCTAssertEqual(XbelParser.parse(good + tail).map(\.url.path), ["/a.txt"], tail)
        }
    }

    // MARK: - Window / sort

    func testHitsAreWithinWindowNewestFirst() {
        // now just after the newest visit; the 2020 entry is outside the 90-day window.
        let now = ISO8601DateFormatter().date(from: "2026-08-25T10:00:00Z")!
        let hits = RecentlyUsedFile.hits(xbel: xbel, limit: 10, now: now)
        XCTAssertEqual(hits.map(\.name), ["pic one.png", "report.pdf"],
                       "newest first, and old.txt (2020) dropped as stale")
    }

    func testHitsRespectLimit() {
        let now = ISO8601DateFormatter().date(from: "2026-08-25T10:00:00Z")!
        XCTAssertEqual(RecentlyUsedFile.hits(xbel: xbel, limit: 1, now: now).map(\.name), ["pic one.png"])
    }

    // MARK: - Location

    func testLocationHonorsXDGDataHome() {
        let url = RecentlyUsedFile.location(environment: ["XDG_DATA_HOME": "/custom"],
                                            home: URL(fileURLWithPath: "/home/alice"))
        XCTAssertEqual(url.path, "/custom/recently-used.xbel")
    }

    func testLocationFallsBackToLocalShare() {
        let url = RecentlyUsedFile.location(environment: [:], home: URL(fileURLWithPath: "/home/alice"))
        XCTAssertEqual(url.path, "/home/alice/.local/share/recently-used.xbel")
    }

    func testLocationIgnoresRelativeXDGDataHome() {
        let url = RecentlyUsedFile.location(environment: ["XDG_DATA_HOME": "rel"],
                                            home: URL(fileURLWithPath: "/home/alice"))
        XCTAssertEqual(url.path, "/home/alice/.local/share/recently-used.xbel")
    }

    // MARK: - Launcher-tab lookup

    func testLauncherTabsFindByID() {
        let json = #"{"version":1,"tabs":[{"id":"A","kind":"recents","recentsSource":"system"},{"id":"B","kind":"fresh"}]}"#
        XCTAssertEqual(LauncherTabs.find(id: "A", in: json)?.kind, "recents")
        XCTAssertEqual(LauncherTabs.find(id: "A", in: json)?.recentsSource, "system")
        XCTAssertEqual(LauncherTabs.find(id: "B", in: json)?.kind, "fresh")
        XCTAssertNil(LauncherTabs.find(id: "B", in: json)?.recentsSource)
        XCTAssertNil(LauncherTabs.find(id: "Z", in: json))
        XCTAssertTrue(LauncherTabs.all(in: "not json").isEmpty)
    }

    // MARK: - GetRecents resolution

    private struct StubRecents: RecentsProviding {
        var systemHits: [RecentFileHit] = []
        var freshHits: [RecentFileHit] = []
        func systemRecents(limit: Int) -> [RecentFileHit] { Array(systemHits.prefix(limit)) }
        func fresh(limit: Int) -> [RecentFileHit] { Array(freshHits.prefix(limit)) }
    }

    func testRecentsHitsFollowsTabKindAndRecentsSource() {
        let now = ISO8601DateFormatter().date(from: "2026-08-25T10:00:00Z")!
        let sys = RecentlyUsedFile.hits(xbel: xbel, limit: 10, now: now)   // 2 within-window
        let stub = StubRecents(systemHits: sys, freshHits: sys)
        // A distinct macDring launch-history hit (LP-19), dated recently like the others so
        // the test isn't secretly relying on macDring hits bypassing any date window.
        let mac = [RecentFileHit(url: URL(fileURLWithPath: "/home/alice/launched.txt"),
                                 name: "launched.txt", date: now.addingTimeInterval(-3600))]
        let json = #"{"version":1,"tabs":[{"id":"R","kind":"recents"},{"id":"S","kind":"recents","recentsSource":"system"},{"id":"B","kind":"recents","recentsSource":"both"},{"id":"F","kind":"fresh"},{"id":"I","kind":"items"}]}"#
        func hits(_ id: String, mac macHits: [RecentFileHit]) -> [RecentFileHit] {
            TopDrawerService.recentsHits(forTab: id, document: json, provider: stub, macDringHits: macHits)
        }
        XCTAssertEqual(hits("R", mac: mac).map(\.name), ["launched.txt"],
                       "the default macDring source now serves the recorded launch history")
        XCTAssertEqual(hits("S", mac: mac).count, 2, "system source only")
        XCTAssertEqual(hits("B", mac: mac).count, 3, "both = system(2) + macDring(1), distinct URLs")
        XCTAssertEqual(hits("F", mac: mac).count, 2, "fresh source")
        XCTAssertTrue(hits("I", mac: mac).isEmpty, "an items tab has no recents")
        XCTAssertTrue(hits("Z", mac: mac).isEmpty, "an unknown tab id is empty")
        // Dedupe path: a macDring hit whose URL is already in the system hits appears once.
        let overlap = [RecentFileHit(url: sys[0].url, name: sys[0].name, date: now)]
        XCTAssertEqual(hits("B", mac: overlap).count, 2, "a file in both sources isn't double-listed")
    }

    // MARK: - CachedRecentsProvider

    private final class CountingRecents: RecentsProviding, @unchecked Sendable {
        private(set) var systemCalls = 0
        private(set) var freshCalls = 0
        var systemHits: [RecentFileHit]
        var freshHits: [RecentFileHit]
        init(system: [RecentFileHit], fresh: [RecentFileHit]) {
            systemHits = system; freshHits = fresh
        }
        func systemRecents(limit: Int) -> [RecentFileHit] {
            systemCalls += 1; return Array(systemHits.prefix(limit))
        }
        func fresh(limit: Int) -> [RecentFileHit] {
            freshCalls += 1; return Array(freshHits.prefix(limit))
        }
    }

    private func hit(_ name: String) -> RecentFileHit {
        RecentFileHit(url: URL(fileURLWithPath: "/home/alice/\(name)"), name: name, date: Date())
    }

    func testCacheServesRepeatCallsWithinTTL() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let inner = CountingRecents(system: [hit("a.txt"), hit("b.txt")], fresh: [hit("f.txt")])
        let cache = CachedRecentsProvider(wrapping: inner, ttl: 2, now: { clock })

        XCTAssertEqual(cache.systemRecents(limit: 10).map(\.name), ["a.txt", "b.txt"])
        XCTAssertEqual(cache.systemRecents(limit: 10).count, 2)
        XCTAssertEqual(inner.systemCalls, 1, "second call inside the TTL is served from cache")
        _ = cache.fresh(limit: 10)
        _ = cache.fresh(limit: 10)
        XCTAssertEqual(inner.freshCalls, 1, "the two buckets cache independently")

        clock = clock.addingTimeInterval(3)   // past the TTL
        _ = cache.systemRecents(limit: 10)
        XCTAssertEqual(inner.systemCalls, 2, "an expired entry refetches")
    }

    func testCacheHonorsTheCachedFetchLimit() {
        let clock = Date(timeIntervalSince1970: 1_000)
        let inner = CountingRecents(system: [hit("a.txt")], fresh: [])
        let cache = CachedRecentsProvider(wrapping: inner, ttl: 60, now: { clock })

        // The cached fetch asked for 10 and got 1 — the true full result. A later
        // call for 5 must not refetch (entry.limit covers it) and returns the one hit.
        XCTAssertEqual(cache.systemRecents(limit: 10).count, 1)
        XCTAssertEqual(cache.systemRecents(limit: 5).count, 1)
        XCTAssertEqual(inner.systemCalls, 1, "a smaller limit is served by the bigger cached fetch")
        _ = cache.systemRecents(limit: 20)
        XCTAssertEqual(inner.systemCalls, 2, "a bigger limit than the cached fetch refetches")
    }

    func testCacheInvalidateForcesRefetch() {
        let clock = Date(timeIntervalSince1970: 1_000)
        let inner = CountingRecents(system: [hit("a.txt")], fresh: [])
        let cache = CachedRecentsProvider(wrapping: inner, ttl: 60, now: { clock })

        _ = cache.systemRecents(limit: 10)
        cache.invalidate()   // the daemon does this before RecentsChanged
        inner.systemHits = [hit("new.txt"), hit("a.txt")]
        XCTAssertEqual(cache.systemRecents(limit: 10).map(\.name), ["new.txt", "a.txt"])
        XCTAssertEqual(inner.systemCalls, 2)
    }

    /// Blocks its first system fetch until released, to interleave an invalidate.
    private final class BlockingRecents: RecentsProviding, @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var calls = 0
        private var hits: [RecentFileHit]
        init(hits: [RecentFileHit]) { self.hits = hits }
        var callCount: Int { lock.lock(); defer { lock.unlock() }; return calls }
        func setHits(_ newHits: [RecentFileHit]) { lock.lock(); hits = newHits; lock.unlock() }
        func systemRecents(limit: Int) -> [RecentFileHit] {
            lock.lock()
            calls += 1
            let isFirst = calls == 1
            let snapshot = hits
            lock.unlock()
            if isFirst {
                entered.signal()
                release.wait()
            }
            return Array(snapshot.prefix(limit))
        }
        func fresh(limit: Int) -> [RecentFileHit] { [] }
    }

    func testFetchThatStartedBeforeAnInvalidateIsNotCached() {
        let clock = Date(timeIntervalSince1970: 1_000)
        let inner = BlockingRecents(hits: [hit("old.txt")])
        let cache = CachedRecentsProvider(wrapping: inner, ttl: 60, now: { clock })
        let finished = expectation(description: "slow fetch returned")
        DispatchQueue.global().async {
            XCTAssertEqual(cache.systemRecents(limit: 10).map(\.name), ["old.txt"])
            finished.fulfill()
        }
        XCTAssertEqual(inner.entered.wait(timeout: .now() + 5), .success)

        // A change lands while the slow fetch is still reading the old state.
        cache.invalidate()
        inner.setHits([hit("new.txt")])
        inner.release.signal()
        wait(for: [finished], timeout: 5)

        XCTAssertEqual(cache.systemRecents(limit: 10).map(\.name), ["new.txt"],
                       "the pre-change result must not be served after the change")
        XCTAssertEqual(inner.callCount, 2)
    }

    func testEncodeRecentsShape() {
        XCTAssertEqual(TopDrawerService.encodeRecents([]), #"{"recents":[]}"#)
        let hit = RecentFileHit(url: URL(fileURLWithPath: "/a/b.txt"), name: "b.txt",
                                date: Date(timeIntervalSince1970: 5))
        let json = TopDrawerService.encodeRecents([hit])
        let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let list = root?["recents"] as? [[String: Any]]
        XCTAssertEqual(list?.first?["path"] as? String, "/a/b.txt")
        XCTAssertEqual(list?.first?["name"] as? String, "b.txt")
        XCTAssertEqual(list?.first?["date"] as? Double, 5)
    }

    #if os(Linux)
    func testBirthTimeIsNilForAMissingFile() {
        XCTAssertNil(linuxDateAdded(URL(fileURLWithPath: "/no/such/file/anywhere")))
    }

    func testLinuxDateAddedReturnsADateForARealFile() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("btime-\(UUID().uuidString).txt")
        try "x".write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Either statx birth time or the mtime fallback must yield a date.
        XCTAssertNotNil(linuxDateAdded(tmp))
    }
    #endif
}
