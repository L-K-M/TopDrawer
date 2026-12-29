#if canImport(Combine)
import Combine
#endif
import XCTest
@testable import MacDring

final class TabStoreTests: XCTestCase {

    private var storeURL: URL!

    override func setUp() {
        super.setUp()
        storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macdring-store-\(UUID().uuidString)")
            .appendingPathComponent("launcher.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent())
        storeURL = nil
        super.tearDown()
    }

    private func makeTab(_ title: String = "T") -> Tab {
        Tab(title: title,
            colorHex: "#0A84FF",
            anchor: ScreenAnchor(displayUUID: "D1", edge: .right, position: 0.5))
    }

    func testFreshStoreIsEmpty() {
        let store = TabStore(storeURL: storeURL)
        XCTAssertFalse(store.loadedFromDisk)
        XCTAssertTrue(store.tabs.isEmpty)
    }

    func testAddSaveAndReload() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab("Work")
        store.addTab(tab)
        store.saveNow()

        let reloaded = TabStore(storeURL: storeURL)
        XCTAssertTrue(reloaded.loadedFromDisk)
        XCTAssertEqual(reloaded.tabs.count, 1)
        XCTAssertEqual(reloaded.tabs.first?.title, "Work")
        XCTAssertEqual(reloaded.tabs.first?.id, tab.id)
    }

    func testLoadDissolvesGroupsAfterLenientChildFiltering() throws {
        let json = """
        {
          "version": 1,
          "tabs": [ {
            "title": "T",
            "anchor": { "displayUUID": "D1", "edge": "right", "position": 0.5 },
            "items": [
              { "kind": "group", "displayName": "Promote", "slot": 4,
                "children": [
                  { "kind": "file", "displayName": "Survivor", "slot": 0 },
                  { "id": 1, "kind": "file", "displayName": "Bad", "slot": 1 }
                ] },
              { "kind": "group", "displayName": "Remove", "slot": 5,
                "children": [
                  { "id": 2, "kind": "file", "displayName": "Bad" },
                  { "id": 3, "kind": "folder", "displayName": "Also Bad" }
                ] },
              { "kind": "group", "displayName": "Keep Grouped", "slot": 6,
                "children": [
                  { "kind": "file", "displayName": "A", "slot": 0 },
                  { "kind": "folder", "displayName": "B", "slot": 1 }
                ] }
            ]
          } ]
        }
        """
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(json.utf8).write(to: storeURL)

        let store = TabStore(storeURL: storeURL)

        XCTAssertTrue(store.loadedFromDisk)
        let items = try XCTUnwrap(store.tabs.first?.items)
        XCTAssertEqual(items.count, 2)
        let survivor = try XCTUnwrap(items.first { $0.displayName == "Survivor" })
        XCTAssertEqual(survivor.kind, .file)
        XCTAssertEqual(survivor.slot, 4)
        XCTAssertFalse(items.contains { $0.displayName == "Remove" })
        let group = try XCTUnwrap(items.first { $0.displayName == "Keep Grouped" })
        XCTAssertEqual(group.kind, .group)
        XCTAssertEqual(group.slot, 6)
        XCTAssertEqual(group.children.map(\.displayName), ["A", "B"])
    }

    func testUpdateTabMutationAssignsSlotsToNewlyAppendedItems() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)

        store.updateTab(id: tab.id) {
            $0.items.append(DrawerItem.trash())               // slot defaults to -1
            $0.items.append(DrawerItem(kind: .url, displayName: "Site", url: URL(string: "https://example.com")))
        }

        let saved = store.tab(id: tab.id)!
        XCTAssertTrue(saved.items.allSatisfy { $0.slot >= 0 }, "every item should get a real slot")
        XCTAssertEqual(Set(saved.items.map(\.slot)).count, saved.items.count, "slots should be distinct")
    }

    func testSettingsFieldMutationPreservesConcurrentFieldAndItem() throws {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab("Before")
        store.addTab(tab)
        let originalItem = DrawerItem.trash()
        store.addItem(originalItem, toTab: tab.id)
        let settingsSnapshot = try XCTUnwrap(store.tab(id: tab.id))

        let concurrentItem = DrawerItem(kind: .url, displayName: "Concurrent", url: URL(string: "https://example.com"))
        store.setLocked(true, forTab: tab.id)
        store.addItem(concurrentItem, toTab: tab.id)
        store.removeItem(id: originalItem.id, fromTab: tab.id)
        store.updateTab(id: tab.id) { $0.title = settingsSnapshot.title + " edited" }

        let saved = try XCTUnwrap(store.tab(id: tab.id))
        XCTAssertEqual(saved.title, "Before edited")
        XCTAssertTrue(saved.locked)
        XCTAssertEqual(saved.items.map(\.id), [concurrentItem.id])
    }

    func testSettingsFolderMutationPreservesConcurrentTabData() throws {
        let store = TabStore(storeURL: storeURL)
        var tab = makeTab()
        tab.kind = .folder
        store.addTab(tab)

        let concurrentAnchor = ScreenAnchor(displayUUID: "D2", edge: .left, position: 0.25, order: 3)
        let concurrentItem = DrawerItem(kind: .file, displayName: "Concurrent")
        store.setAnchor(concurrentAnchor, forTab: tab.id)
        store.addItem(concurrentItem, toTab: tab.id)

        let folderURL = URL(fileURLWithPath: "/tmp/Chosen")
        let bookmark = Data([1, 2, 3])
        store.updateTab(id: tab.id) {
            $0.folderURL = folderURL
            $0.folderBookmark = bookmark
        }

        let saved = try XCTUnwrap(store.tab(id: tab.id))
        XCTAssertEqual(saved.folderURL, folderURL)
        XCTAssertEqual(saved.folderBookmark, bookmark)
        XCTAssertEqual(saved.anchor, concurrentAnchor)
        XCTAssertEqual(saved.items.map(\.id), [concurrentItem.id])
    }

    func testReplaceTabsNormalizesItemSlots() {
        let store = TabStore(storeURL: storeURL)
        var tab = makeTab()
        tab.items = [
            DrawerItem(kind: .file, displayName: "A", slot: -1),
            DrawerItem(kind: .file, displayName: "B", slot: 0),
            DrawerItem(kind: .file, displayName: "C", slot: 0),
        ]

        store.replaceTabs([tab])

        let saved = store.tab(id: tab.id)!
        XCTAssertTrue(saved.items.allSatisfy { $0.slot >= 0 })
        XCTAssertEqual(Set(saved.items.map(\.slot)).count, saved.items.count)
    }

    func testUpdateAllBehaviorsAppliesToEveryTab() {
        let store = TabStore(storeURL: storeURL)
        var a = makeTab("A"); a.behavior = TabBehavior(openOnHover: false, autoHide: true)
        var b = makeTab("B"); b.behavior = TabBehavior(openOnHover: true, autoHide: true)
        store.addTab(a)
        store.addTab(b)

        store.updateAllBehaviors { $0.autoHide = false }

        XCTAssertTrue(store.tabs.allSatisfy { !$0.behavior.autoHide })
        // Only the targeted field changes; others are untouched.
        XCTAssertFalse(store.tab(id: a.id)?.behavior.openOnHover ?? true)
        XCTAssertTrue(store.tab(id: b.id)?.behavior.openOnHover ?? false)
    }

    func testItemMutations() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)

        let item = DrawerItem(kind: .url, displayName: "Site", url: URL(string: "https://example.com"))
        store.addItem(item, toTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.count, 1)

        store.removeItem(id: item.id, fromTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.count, 0)
    }

    /// "Delete Group" must not destroy the launchers inside: the container dissolves
    /// and its children return to the top level.
    func testDissolveGroupPromotesChildrenToTopLevel() throws {
        let store = TabStore(storeURL: storeURL)
        var tab = makeTab()
        let a = DrawerItem(kind: .application, displayName: "A", slot: 0)
        let b = DrawerItem(kind: .application, displayName: "B", slot: 1)
        let group = DrawerItem(kind: .group, displayName: "G", slot: 0, children: [a, b])
        tab.items = [group]
        store.addTab(tab)

        store.dissolveGroup(id: group.id, fromTab: tab.id)

        let items = try XCTUnwrap(store.tab(id: tab.id)?.items)
        XCTAssertFalse(items.contains { $0.kind == .group })
        XCTAssertEqual(Set(items.map(\.id)), [a.id, b.id])
    }

    /// A locked child makes the whole group editing-locked: dissolving would move it.
    func testDissolveGroupIsDeniedWhenAChildIsLocked() throws {
        let store = TabStore(storeURL: storeURL)
        var tab = makeTab()
        var b = DrawerItem(kind: .application, displayName: "B", slot: 1)
        b.isLocked = true
        let a = DrawerItem(kind: .application, displayName: "A", slot: 0)
        let group = DrawerItem(kind: .group, displayName: "G", slot: 0, children: [a, b])
        tab.items = [group]
        store.addTab(tab)

        store.dissolveGroup(id: group.id, fromTab: tab.id)

        let items = try XCTUnwrap(store.tab(id: tab.id)?.items)
        XCTAssertEqual(items.map(\.id), [group.id], "a group with a locked child stays put")
    }

    /// A locked group can't be dissolved either: its children would move.
    func testDissolveGroupIsDeniedWhenTheGroupIsLocked() throws {
        let store = TabStore(storeURL: storeURL)
        var tab = makeTab()
        let a = DrawerItem(kind: .application, displayName: "A", slot: 0)
        let b = DrawerItem(kind: .application, displayName: "B", slot: 1)
        var group = DrawerItem(kind: .group, displayName: "G", slot: 0, children: [a, b])
        group.isLocked = true
        tab.items = [group]
        store.addTab(tab)

        store.dissolveGroup(id: group.id, fromTab: tab.id)

        let items = try XCTUnwrap(store.tab(id: tab.id)?.items)
        XCTAssertEqual(items.map(\.id), [group.id], "a locked group stays put")
    }

    func testSettingCustomIconBookmarkClearsGeneratedStyle() throws {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        let item = DrawerItem(kind: .file, displayName: "File",
                              customIconBookmark: Data([1]),
                              iconStyle: IconStyle(base: .folder, colorHex: "#112233", symbol: nil))
        store.addTab(tab)
        store.addItem(item, toTab: tab.id)

        let bookmark = Data([2, 3])
        store.setCustomIconBookmark(bookmark, forItem: item.id, inTab: tab.id)

        let saved = try XCTUnwrap(store.tab(id: tab.id)?.items.first)
        XCTAssertEqual(saved.customIconBookmark, bookmark)
        XCTAssertNil(saved.iconStyle)
    }

    func testSettingGeneratedIconStyleClearsImageBookmark() throws {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        let item = DrawerItem(kind: .file, displayName: "File", customIconBookmark: Data([1]))
        let style = IconStyle(base: .tile, colorHex: "#445566", symbol: "star.fill")
        store.addTab(tab)
        store.addItem(item, toTab: tab.id)

        store.setIconStyle(style, forItem: item.id, inTab: tab.id)

        let saved = try XCTUnwrap(store.tab(id: tab.id)?.items.first)
        XCTAssertEqual(saved.iconStyle, style)
        XCTAssertNil(saved.customIconBookmark)
    }

    func testClearingGeneratedIconStyleClearsBothOverrides() throws {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        let item = DrawerItem(kind: .file, displayName: "File",
                              customIconBookmark: Data([1]),
                              iconStyle: IconStyle(base: .folder, colorHex: "#112233", symbol: nil))
        store.addTab(tab)
        store.addItem(item, toTab: tab.id)

        store.setIconStyle(nil, forItem: item.id, inTab: tab.id)

        let saved = try XCTUnwrap(store.tab(id: tab.id)?.items.first)
        XCTAssertNil(saved.iconStyle)
        XCTAssertNil(saved.customIconBookmark)
    }

    func testBookmarkRepairTraversesGroupChildrenAndRefreshesEveryBookmarkKind() throws {
        let folder = Data([1]), target = Data([2]), icon = Data([3])
        let childTarget = Data([4]), childIcon = Data([5])
        let replacements = [
            folder: Data([11]), target: Data([12]), icon: Data([13]),
            childTarget: Data([14]), childIcon: Data([15]),
        ]
        let top = DrawerItem(kind: .file, displayName: "Top", bookmark: target,
                             customIconBookmark: icon)
        let child = DrawerItem(kind: .folder, displayName: "Child", bookmark: childTarget,
                               customIconBookmark: childIcon)
        let group = DrawerItem(kind: .group, displayName: "Group",
                               children: [child, DrawerItem(kind: .file, displayName: "Other")])
        var tab = makeTab()
        tab.folderBookmark = folder
        tab.items = [top, group]
        var document = LauncherDocument(tabs: [tab])

        let repairs = TabStore.makeBookmarkRepairs(in: document.tabs) { replacements[$0] }
        TabStore.applyBookmarkRepairs(repairs, to: &document)

        let repairedTab = try XCTUnwrap(document.tabs.first)
        XCTAssertEqual(repairedTab.folderBookmark, replacements[folder])
        XCTAssertEqual(repairedTab.items[0].bookmark, replacements[target])
        XCTAssertEqual(repairedTab.items[0].customIconBookmark, replacements[icon])
        let repairedChild = try XCTUnwrap(repairedTab.items[1].children.first { $0.id == child.id })
        XCTAssertEqual(repairedChild.bookmark, replacements[childTarget])
        XCTAssertEqual(repairedChild.customIconBookmark, replacements[childIcon])
    }

    func testBookmarkRepairCompareAndSwapPreservesNewChoicesAndRefreshesUnchangedFields() throws {
        let folder = Data([1]), target = Data([2]), icon = Data([3])
        let childTarget = Data([4]), childIcon = Data([5])
        let replacements = [
            folder: Data([11]), target: Data([12]), icon: Data([13]),
            childTarget: Data([14]), childIcon: Data([15]),
        ]
        let top = DrawerItem(kind: .file, displayName: "Top", bookmark: target,
                             customIconBookmark: icon)
        let child = DrawerItem(kind: .folder, displayName: "Child", bookmark: childTarget,
                               customIconBookmark: childIcon)
        let group = DrawerItem(kind: .group, displayName: "Group",
                               children: [child, DrawerItem(kind: .file, displayName: "Other")])
        var tab = makeTab()
        tab.folderBookmark = folder
        tab.items = [top, group]
        let snapshot = LauncherDocument(tabs: [tab])
        let repairs = TabStore.makeBookmarkRepairs(in: snapshot.tabs) { replacements[$0] }

        let newFolder = Data([21]), newTarget = Data([22]), newChildIcon = Data([25])
        var current = snapshot
        current.tabs[0].folderBookmark = newFolder
        current.tabs[0].items[0].bookmark = newTarget
        current.tabs[0].items[1].children[0].customIconBookmark = newChildIcon

        TabStore.applyBookmarkRepairs(repairs, to: &current)

        XCTAssertEqual(current.tabs[0].folderBookmark, newFolder)
        XCTAssertEqual(current.tabs[0].items[0].bookmark, newTarget)
        XCTAssertEqual(current.tabs[0].items[0].customIconBookmark, replacements[icon])
        XCTAssertEqual(current.tabs[0].items[1].children[0].bookmark, replacements[childTarget])
        XCTAssertEqual(current.tabs[0].items[1].children[0].customIconBookmark, newChildIcon)
    }

    func testSetAnchor() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)

        let newAnchor = ScreenAnchor(displayUUID: "D2", edge: .bottom, position: 0.2, order: 1)
        store.setAnchor(newAnchor, forTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.anchor, newAnchor)
    }

    func testSetAnchorDefaultFiresOnChange() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)

        var changes = 0
        store.onChange = { changes += 1 }
        store.setAnchor(ScreenAnchor(displayUUID: "D2", edge: .bottom, position: 0.2, order: 1), forTab: tab.id)
        XCTAssertEqual(changes, 1)   // a normal reposition reconciles
    }

    func testSetAnchorWithoutNotifyMutatesButDoesNotFireOnChange() {
        // The de-overlap pass persists settled positions mid-reconcile with notify:false.
        // It must still write the anchor, but must NOT fire onChange — that would
        // re-enter reconcile (which has no re-entrancy guard) from inside itself.
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)

        var changes = 0
        store.onChange = { changes += 1 }
        let newAnchor = ScreenAnchor(displayUUID: "D2", edge: .bottom, position: 0.2, order: 1)
        store.setAnchor(newAnchor, forTab: tab.id, notify: false)
        XCTAssertEqual(store.tab(id: tab.id)?.anchor, newAnchor)   // persisted
        XCTAssertEqual(changes, 0)                                 // but no reconcile-triggering notify
    }

    func testAddItemAssignsSequentialSlots() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)
        store.addItem(DrawerItem(kind: .file, displayName: "A"), toTab: tab.id)
        store.addItem(DrawerItem(kind: .file, displayName: "B"), toTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.map(\.slot).sorted(), [0, 1])
    }

    func testAddItemSkipsDuplicateTarget() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)
        let url = URL(fileURLWithPath: "/Applications/Safari.app")
        store.addItem(DrawerItem(kind: .application, displayName: "Safari", url: url), toTab: tab.id)
        // Same target, different display name / id — should not be added again.
        store.addItem(DrawerItem(kind: .application, displayName: "Safari again", url: url), toTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.count, 1)
    }

    func testAddItemAllowsDistinctTargets() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)
        store.addItem(DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example")), toTab: tab.id)
        store.addItem(DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example")), toTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.count, 2)
    }

    func testPlaceItemMovesToEmptySlotLeavingGap() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)
        let a = DrawerItem(kind: .file, displayName: "A")
        store.addItem(a, toTab: tab.id)        // slot 0

        store.placeItem(a.id, atSlot: 5, inTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.first { $0.id == a.id }?.slot, 5)
        XCTAssertNil(store.tab(id: tab.id)?.items.first { $0.slot == 0 })   // gap left behind
    }

    func testPlaceItemSwapsWhenSlotOccupied() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)
        let a = DrawerItem(kind: .file, displayName: "A")
        let b = DrawerItem(kind: .file, displayName: "B")
        store.addItem(a, toTab: tab.id)        // slot 0
        store.addItem(b, toTab: tab.id)        // slot 1

        store.placeItem(a.id, atSlot: 1, inTab: tab.id)
        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(items.first { $0.id == a.id }?.slot, 1)
        XCTAssertEqual(items.first { $0.id == b.id }?.slot, 0)
    }

    // MARK: Slot-drop edge cases (I4)

    func testAddItemReturnsNewItemID() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let item = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        XCTAssertEqual(store.addItem(item, toTab: tab.id), item.id)
    }

    func testAddItemReturnsExistingIDOnDuplicate() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let url = URL(fileURLWithPath: "/Applications/Safari.app")
        let first = DrawerItem(kind: .application, displayName: "Safari", url: url)
        XCTAssertEqual(store.addItem(first, toTab: tab.id), first.id)
        // A second add of the same target returns the *existing* id, not the new one.
        let dup = DrawerItem(kind: .application, displayName: "Safari again", url: url)
        XCTAssertEqual(store.addItem(dup, toTab: tab.id), first.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.count, 1)
    }

    func testPlaceItemsLandConsecutivelyFromTarget() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let a = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        let b = DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example"))
        let c = DrawerItem(kind: .url, displayName: "C", url: URL(string: "https://c.example"))
        [a, b, c].forEach { store.addItem($0, toTab: tab.id) }

        store.placeItems([a.id, b.id, c.id], startingAt: 5, inTab: tab.id)
        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(items.first { $0.id == a.id }?.slot, 5)
        XCTAssertEqual(items.first { $0.id == b.id }?.slot, 6)
        XCTAssertEqual(items.first { $0.id == c.id }?.slot, 7)
    }

    func testPlaceItemsSkipSlotsHeldByOtherItems() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let keep = DrawerItem(kind: .url, displayName: "K", url: URL(string: "https://k.example"))
        let a = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        let b = DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example"))
        [keep, a, b].forEach { store.addItem($0, toTab: tab.id) }
        store.placeItem(keep.id, atSlot: 3, inTab: tab.id)   // keep now occupies slot 3

        store.placeItems([a.id, b.id], startingAt: 3, inTab: tab.id)
        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(items.first { $0.id == keep.id }?.slot, 3)   // untouched
        XCTAssertEqual(items.first { $0.id == a.id }?.slot, 4)      // skipped the blocked 3
        XCTAssertEqual(items.first { $0.id == b.id }?.slot, 5)
    }

    func testDuplicateDropMovesExistingItemToTarget() {
        // The drop flow: addItem returns the existing id on a dup, placeItems moves it.
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let url = URL(fileURLWithPath: "/Applications/Safari.app")
        store.addItem(DrawerItem(kind: .application, displayName: "Safari", url: url), toTab: tab.id)  // slot 0
        let resolved = store.addItem(DrawerItem(kind: .application, displayName: "Safari", url: url), toTab: tab.id)
        store.placeItems([resolved].compactMap { $0 }, startingAt: 4, inTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.count, 1)        // still one item (deduped)
        XCTAssertEqual(store.tab(id: tab.id)?.items.first?.slot, 4)  // existing item moved to the target
    }

    // MARK: Ordered bulk drops

    func testAddItemsPublishesAndNotifiesOnce() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let items = [
            DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example")),
            DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example")),
            DrawerItem(kind: .url, displayName: "C", url: URL(string: "https://c.example")),
        ]
        var publications = 0
        var changes = 0
        let cancellable = store.objectWillChange.sink { publications += 1 }
        store.onChange = { changes += 1 }

        withExtendedLifetime(cancellable) {
            _ = store.addItems(items, toTab: tab.id, startingAt: 5)
        }

        XCTAssertEqual(publications, 1)
        XCTAssertEqual(changes, 1)
    }

    func testAddItemsPreservesFirstSeenOrder() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let c = DrawerItem(kind: .url, displayName: "C", url: URL(string: "https://c.example"))
        let a = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        let b = DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example"))

        let ids = store.addItems([c, a, b], toTab: tab.id)

        XCTAssertEqual(ids, [c.id, a.id, b.id])
        XCTAssertEqual(store.tab(id: tab.id)?.items.map(\.id), [c.id, a.id, b.id])
    }

    func testAddItemsReusesExistingAndEarlierBatchDuplicates() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let existing = DrawerItem(kind: .url, displayName: "Existing", url: URL(string: "https://existing.example"))
        store.addItem(existing, toTab: tab.id)
        let existingDuplicate = DrawerItem(kind: .url, displayName: "Existing again", url: existing.url)
        let new = DrawerItem(kind: .url, displayName: "New", url: URL(string: "https://new.example"))
        let newDuplicate = DrawerItem(kind: .url, displayName: "New again", url: new.url)

        let ids = store.addItems([existingDuplicate, new, newDuplicate], toTab: tab.id)

        XCTAssertEqual(ids, [existing.id, new.id])
        XCTAssertEqual(store.tab(id: tab.id)?.items.map(\.id), [existing.id, new.id])
    }

    func testAddItemsReusesDuplicateInsideGroup() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let a = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        let b = DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example"))
        store.addItem(a, toTab: tab.id)
        store.addItem(b, toTab: tab.id)
        store.groupItems(draggedID: a.id, ontoTargetID: b.id, inTab: tab.id)

        let duplicate = DrawerItem(kind: .url, displayName: "A again", url: a.url)
        let new = DrawerItem(kind: .url, displayName: "New", url: URL(string: "https://new.example"))
        let ids = store.addItems([duplicate, new], toTab: tab.id, startingAt: 1)
        let saved = store.tab(id: tab.id)!.items

        XCTAssertEqual(ids, [a.id, new.id])
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.first { $0.kind == .group }?.children.count, 2)
        XCTAssertEqual(saved.first { $0.id == new.id }?.slot, 2)
    }

    func testAddItemsIndexesNewGroupChildrenInInsertionOrder() throws {
        let store = TabStore(storeURL: storeURL)
        var tab = makeTab()
        let first = DrawerItem(kind: .url, displayName: "First", url: URL(string: "https://first.example"))
        let repeated = DrawerItem(kind: .url, displayName: "Repeated", url: first.url)
        let child = DrawerItem(kind: .url, displayName: "New child", url: URL(string: "https://new.example"))
        let group = DrawerItem(kind: .group, displayName: "Group", children: [repeated, child])
        tab.items = [first]
        store.addTab(tab)

        let firstDrop = DrawerItem(kind: .url, displayName: "First drop", url: first.url)
        let childDrop = DrawerItem(kind: .url, displayName: "Child drop", url: child.url)
        let ids = store.addItems([group, firstDrop, childDrop], toTab: tab.id)

        XCTAssertEqual(ids, [group.id, first.id, child.id])
        let saved = try XCTUnwrap(store.tab(id: tab.id))
        XCTAssertEqual(saved.items.map(\.id), [first.id, group.id])
        XCTAssertEqual(saved.items.last?.children.map(\.id), [repeated.id, child.id])
    }

    func testAddItemsPlacesExistingAndNewItemsFromTarget() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let existing = DrawerItem(kind: .url, displayName: "Existing", url: URL(string: "https://existing.example"))
        store.addItem(existing, toTab: tab.id)
        let duplicate = DrawerItem(kind: .url, displayName: "Existing again", url: existing.url)
        let a = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        let b = DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example"))

        let ids = store.addItems([duplicate, a, b], toTab: tab.id, startingAt: 4)
        let saved = store.tab(id: tab.id)!.items

        XCTAssertEqual(ids, [existing.id, a.id, b.id])
        XCTAssertEqual(saved.first { $0.id == existing.id }?.slot, 4)
        XCTAssertEqual(saved.first { $0.id == a.id }?.slot, 5)
        XCTAssertEqual(saved.first { $0.id == b.id }?.slot, 6)
    }

    func testAddItemsPlacementSkipsBlockers() {
        let store = TabStore(storeURL: storeURL)
        var tab = makeTab()
        let firstBlocker = DrawerItem(kind: .url, displayName: "K1", url: URL(string: "https://k1.example"), slot: 3)
        let secondBlocker = DrawerItem(kind: .url, displayName: "K2", url: URL(string: "https://k2.example"), slot: 5)
        tab.items = [firstBlocker, secondBlocker]
        store.addTab(tab)
        let a = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        let b = DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example"))

        store.addItems([a, b], toTab: tab.id, startingAt: 3)
        let saved = store.tab(id: tab.id)!.items

        XCTAssertEqual(saved.first { $0.id == firstBlocker.id }?.slot, 3)
        XCTAssertEqual(saved.first { $0.id == secondBlocker.id }?.slot, 5)
        XCTAssertEqual(saved.first { $0.id == a.id }?.slot, 4)
        XCTAssertEqual(saved.first { $0.id == b.id }?.slot, 6)
    }

    func testAddItemsKeepsNewItemsWhenPlacementWouldOverflow() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let a = DrawerItem(kind: .url, displayName: "A", url: URL(string: "https://a.example"))
        let b = DrawerItem(kind: .url, displayName: "B", url: URL(string: "https://b.example"))

        store.addItems([a, b], toTab: tab.id,
                       startingAt: PersistedLayoutBounds.maximumSlotOrOrder)

        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(items.map(\.id), [a.id, b.id])
        XCTAssertEqual(items.map(\.slot), [0, 1])
    }

    func testAddItemsCompleteDuplicateWithoutPlacementDoesNotMutate() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let existing = DrawerItem(kind: .url, displayName: "Existing", url: URL(string: "https://existing.example"))
        store.addItem(existing, toTab: tab.id)
        let before = store.document
        var publications = 0
        var changes = 0
        let cancellable = store.objectWillChange.sink { publications += 1 }
        store.onChange = { changes += 1 }

        let duplicate = DrawerItem(kind: .url, displayName: "Existing again", url: existing.url)
        let ids = withExtendedLifetime(cancellable) {
            store.addItems([duplicate], toTab: tab.id)
        }

        XCTAssertEqual(ids, [existing.id])
        XCTAssertEqual(store.document, before)
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(changes, 0)
    }

    func testPlaceItemAcceptsMaximumAndRejectsInvalidSlots() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let item = DrawerItem(kind: .file, displayName: "A")
        store.addItem(item, toTab: tab.id)

        let maximum = PersistedLayoutBounds.maximumSlotOrOrder
        store.placeItem(item.id, atSlot: maximum, inTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.first?.slot, maximum)

        store.placeItem(item.id, atSlot: Int.max, inTab: tab.id)
        store.placeItem(item.id, atSlot: -2, inTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.first?.slot, maximum)
    }

    func testPlaceItemsStopsAtMaximumWithoutOverflow() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let a = DrawerItem(kind: .file, displayName: "A")
        let b = DrawerItem(kind: .file, displayName: "B")
        store.addItem(a, toTab: tab.id)
        store.addItem(b, toTab: tab.id)

        let maximum = PersistedLayoutBounds.maximumSlotOrOrder
        store.placeItems([a.id, b.id], startingAt: maximum - 1, inTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)?.items.map(\.slot), [maximum - 1, maximum])

        store.placeItems([a.id, b.id], startingAt: Int.max, inTab: tab.id)

        let items = try! XCTUnwrap(store.tab(id: tab.id)?.items)
        XCTAssertEqual(items.first { $0.id == a.id }?.slot, maximum - 1)
        XCTAssertEqual(items.first { $0.id == b.id }?.slot, maximum)
        XCTAssertTrue(items.allSatisfy { $0.slot <= maximum })
    }

    func testAssigningMissingSlotsFillsGapsAndKeepsValidSlots() {
        let items = [
            DrawerItem(kind: .file, displayName: "A", slot: -1),
            DrawerItem(kind: .file, displayName: "B", slot: 2),    // keep; leaves a gap at 1
            DrawerItem(kind: .file, displayName: "C", slot: -1),
        ].assigningMissingSlots()
        let bySlot = Dictionary(uniqueKeysWithValues: items.map { ($0.displayName, $0.slot) })
        XCTAssertEqual(bySlot["B"], 2)
        XCTAssertEqual(Set([bySlot["A"], bySlot["C"]]), Set([0, 1]))
    }

    func testAssigningMissingSlotsResolvesDuplicates() {
        let items = [
            DrawerItem(kind: .file, displayName: "A", slot: 0),
            DrawerItem(kind: .file, displayName: "B", slot: 0),
        ].assigningMissingSlots()
        XCTAssertEqual(Set(items.map(\.slot)), Set([0, 1]))
    }

    func testAssigningMissingSlotsLeavesOverflowUnassigned() {
        let maximum = PersistedLayoutBounds.maximumSlotOrOrder
        var items = (0...maximum).map { DrawerItem(kind: .file, displayName: "Item", slot: $0) }
        items.append(DrawerItem(kind: .file, displayName: "Overflow"))

        let normalized = items.assigningMissingSlots()

        XCTAssertEqual(normalized[maximum].slot, maximum)
        XCTAssertEqual(normalized.last?.slot, -1)
    }

    func testRemoveTab() {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab()
        store.addTab(tab)
        store.removeTab(id: tab.id)
        XCTAssertTrue(store.tabs.isEmpty)
    }

    func testOnChangeFires() {
        let store = TabStore(storeURL: storeURL)
        var changes = 0
        store.onChange = { changes += 1 }
        store.addTab(makeTab())
        store.addItem(DrawerItem(kind: .file, displayName: "x"), toTab: store.tabs[0].id)
        XCTAssertEqual(changes, 2)
    }

    func testThrowingExportWritesCurrentDocument() throws {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab("Exported")
        store.addTab(tab)
        let exportURL = storeURL.deletingLastPathComponent().appendingPathComponent("export.json")

        try store.export(to: exportURL)

        let exported = try JSONDecoder().decode(
            LauncherDocument.self,
            from: Data(contentsOf: exportURL)
        )
        XCTAssertEqual(exported.tabs.map(\.id), [tab.id])
        XCTAssertEqual(exported.tabs.map(\.title), ["Exported"])
    }

    func testRecoversFromBackupWhenPrimaryCorrupt() throws {
        // Write a good document, then corrupt the primary file; the .bak should load.
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Backed"))
        store.saveNow()                                   // creates launcher.json
        store.addTab(makeTab("Second"))
        store.saveNow()                                   // copies prior -> .bak, writes new

        try "{ not valid json".data(using: .utf8)!.write(to: storeURL)
        let reloaded = TabStore(storeURL: storeURL)
        XCTAssertTrue(reloaded.loadedFromDisk)            // recovered from .bak
        XCTAssertFalse(reloaded.tabs.isEmpty)
    }

    private var bakURL: URL {
        storeURL.deletingPathExtension().appendingPathExtension("bak.json")
    }

    private func quarantineFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: storeURL.deletingLastPathComponent(),
                                                    includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("launcher.corrupt-") }
    }

    private func assertRecoversFromBackupAndQuarantines(_ corruptJSON: String) throws {
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Backed"))
        store.saveNow()
        store.addTab(makeTab("Second"))
        store.saveNow()

        try Data(corruptJSON.utf8).write(to: storeURL)

        let recovered = TabStore(storeURL: storeURL)

        XCTAssertTrue(recovered.loadedFromDisk)
        XCTAssertEqual(recovered.tabs.map(\.title), ["Backed"])
        let quarantined = try quarantineFiles()
        XCTAssertEqual(quarantined.count, 1)
        let preserved = try XCTUnwrap(quarantined.first)
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), corruptJSON)
    }

    private func loadLayout(_ tabs: String, fromBackup: Bool = false) throws -> (TabStore, Data) {
        let data = Data(#"{ "version": 1, "tabs": [ \#(tabs) ] }"#.utf8)
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: fromBackup ? bakURL : storeURL)
        return (TabStore(storeURL: storeURL), data)
    }

    private let anchor = #""anchor":{"displayUUID":"D1","edge":"right","position":0.5}"#

    func testPartiallyReadableTabsSurviveBackupRotation() throws {
        let (store, original) = try loadLayout("""
        {"title":"First",\(anchor)}, {"title":"Missing anchor"}, {"title":"Third",\(anchor)}
        """)
        XCTAssertEqual(store.tabs.map(\.title), ["First", "Third"])
        store.addTab(makeTab("Fourth"))
        store.saveNow()
        store.addTab(makeTab("Fifth"))
        store.saveNow()

        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(try quarantineFiles().map { try Data(contentsOf: $0) }, [original])
        XCTAssertEqual(TabStore(storeURL: storeURL).tabs.map(\.title), ["First", "Third", "Fourth", "Fifth"])
        let backup = try JSONDecoder().decode(LauncherDocument.self, from: Data(contentsOf: bakURL))
        XCTAssertEqual(backup.tabs.map(\.title), ["First", "Third", "Fourth"])
    }

    func testPartialBackupKeepsOriginalNestedItemsAfterTwoSaves() throws {
        let (store, original) = try loadLayout("""
        {\(anchor),"items":[{"kind":"group","children":[{"displayName":"Good"},{"id":123}]}]}
        """, fromBackup: true)
        XCTAssertEqual(store.tabs.first?.items.map(\.displayName), ["Good"])
        store.saveNow()
        store.saveNow()
        XCTAssertEqual(try quarantineFiles().map { try Data(contentsOf: $0) }, [original])
    }

    func testMalformedItemListIsPreserved() throws {
        let (store, original) = try loadLayout(#"{\#(anchor),"items":{"id":"unreadable"}}"#)
        XCTAssertTrue(store.loadedFromDisk)
        store.saveNow()
        store.saveNow()
        XCTAssertEqual(try quarantineFiles().map { try Data(contentsOf: $0) }, [original])
    }

    func testRecoveryRetriesAfterTheContainingFolderReturns() throws {
        let (store, original) = try loadLayout(#"{\#(anchor),"items":[{"id":123}]}"#)
        let directory = storeURL.deletingLastPathComponent()
        let moved = directory.appendingPathExtension("unavailable")
        try FileManager.default.moveItem(at: directory, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }

        store.saveNow()
        XCTAssertNotNil(store.persistenceError)
        try FileManager.default.moveItem(at: moved, to: directory)
        XCTAssertEqual(try Data(contentsOf: storeURL), original)

        store.saveNow()
        store.saveNow()
        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(try quarantineFiles().map { try Data(contentsOf: $0) }, [original])
    }

    func testOptionalFieldDefaultsDoNotQuarantineAReadableLayout() throws {
        let (store, _) = try loadLayout(#"{\#(anchor),"kind":"future","title":123}"#)
        XCTAssertEqual(store.tabs.count, 1)
        store.saveNow()
        store.saveNow()
        XCTAssertTrue(try quarantineFiles().isEmpty)
    }

    func testRecoversFromBackupWhenLenientDecodingDropsEveryPrimaryTab() throws {
        let corruptJSON = """
        { "version": 1,
          "tabs": [ { "title": "Missing Anchor" } ] }
        """

        try assertRecoversFromBackupAndQuarantines(corruptJSON)
    }

    func testMissingTabsPrimaryIsQuarantinedAndRecoversFromBackup() throws {
        try assertRecoversFromBackupAndQuarantines(#"{ "version": 1 }"#)
    }

    func testNullTabsPrimaryIsQuarantinedAndRecoversFromBackup() throws {
        try assertRecoversFromBackupAndQuarantines(#"{ "version": 1, "tabs": null }"#)
    }

    func testBackupHoldsPreviousVersionAfterSave() throws {
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("First"))
        store.saveNow()
        store.addTab(makeTab("Second"))
        store.saveNow()

        let backup = try JSONDecoder().decode(LauncherDocument.self, from: Data(contentsOf: bakURL))
        XCTAssertEqual(backup.tabs.map(\.title), ["First"])
    }

    func testFirstSaveAfterBackupRecoveryPreservesTheGoodBackup() throws {
        // Build a good .bak (one tab) and a newer primary (two tabs)…
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Backed"))
        store.saveNow()
        store.addTab(makeTab("Second"))
        store.saveNow()

        // …then corrupt the primary and recover from the backup.
        try "{ not valid json".data(using: .utf8)!.write(to: storeURL)
        let recovered = TabStore(storeURL: storeURL)
        XCTAssertEqual(recovered.tabs.map(\.title), ["Backed"])

        // The first save after recovery must not rotate the (corrupt) primary
        // over the good backup — the old failure mode that could leave *both*
        // copies unreadable.
        recovered.saveNow()
        let backup = try JSONDecoder().decode(LauncherDocument.self, from: Data(contentsOf: bakURL))
        XCTAssertEqual(backup.tabs.map(\.title), ["Backed"])
        // And the corrupt original is preserved for inspection, not destroyed.
        XCTAssertEqual(try quarantineFiles().count, 1)
    }

    func testCorruptDocumentIsQuarantinedNotOverwritten() throws {
        let garbage = "{ definitely not json"
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(garbage.utf8).write(to: storeURL)

        let store = TabStore(storeURL: storeURL)   // no .bak to recover from
        XCTAssertFalse(store.loadedFromDisk)
        XCTAssertTrue(store.tabs.isEmpty)

        // Simulate the first-run seeding that would previously overwrite the file.
        store.addTab(makeTab("Starter"))
        store.saveNow()

        let preserved = try XCTUnwrap(quarantineFiles().first)
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), garbage)
    }

    func testRefusesToSaveDocumentFromANewerVersion() throws {
        let futureJSON = """
        { "version": 99,
          "tabs": [ { "title": "Future",
                      "anchor": { "displayUUID": "D1", "edge": "right", "position": 0.5 } } ] }
        """
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(futureJSON.utf8).write(to: storeURL)

        let store = TabStore(storeURL: storeURL)
        XCTAssertTrue(store.loadedFromDisk)               // best-effort load still works
        store.addTab(makeTab("Local Change"))
        store.saveNow()                                   // must refuse

        let onDisk = try String(contentsOf: storeURL, encoding: .utf8)
        XCTAssertEqual(onDisk, futureJSON, "a newer-versioned document must never be rewritten by an older build")
    }

    private func layoutData(_ tabs: [Tab]) throws -> Data {
        try JSONEncoder().encode(LauncherDocument(tabs: tabs))
    }

    func testDuplicateTabIDsCannotReplaceTheCurrentLayout() throws {
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Existing"))
        let before = store.document
        let tab = makeTab("One")
        var other = makeTab("Two")
        other.id = tab.id
        XCTAssertFalse(store.importData(try layoutData([tab, other])))
        XCTAssertEqual(store.document, before)
    }

    func testItemIDsMustBeUniqueAcrossAWholeTabIncludingGroups() throws {
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Existing"))
        let before = store.document
        let child = DrawerItem(kind: .file, displayName: "Child")
        func group() -> DrawerItem {
            DrawerItem(kind: .group, displayName: "Group",
                       children: [child, DrawerItem(kind: .file, displayName: "Other")])
        }
        let first = group()
        let sameAsGroup = DrawerItem(id: first.id, kind: .file, displayName: "Duplicate")
        for items in [[child, child], [first, child], [first, group()], [first, sameAsGroup]] {
            var tab = makeTab()
            tab.items = items
            XCTAssertFalse(store.importData(try layoutData([tab])))
            XCTAssertEqual(store.document, before)
        }
    }

    func testSameItemIDInSeparateTabsCanBeEditedIndependently() throws {
        let store = TabStore(storeURL: storeURL)
        let item = DrawerItem(kind: .file, displayName: "Shared")
        var one = makeTab("One")
        var two = makeTab("Two")
        one.items = [item]
        two.items = [item]
        XCTAssertTrue(store.importData(try layoutData([one, two])))
        store.removeItem(id: item.id, fromTab: two.id)
        XCTAssertEqual(store.tab(id: one.id)?.items.map(\.id), [item.id])
        XCTAssertEqual(store.tab(id: two.id)?.items.count, 0)
    }

    func testDuplicateIDsInPrimaryRecoverFromBackupAndKeepOriginal() throws {
        let tab = makeTab()
        let data = try layoutData([tab, tab])
        try assertRecoversFromBackupAndQuarantines(String(decoding: data, as: UTF8.self))
    }

    func testDuplicateIDsInOnlyBackupSurviveLaterSaves() throws {
        let tab = makeTab()
        let data = try layoutData([tab, tab])
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: bakURL)
        let store = TabStore(storeURL: storeURL)
        XCTAssertFalse(store.loadedFromDisk)
        store.addTab(makeTab("Fresh"))
        store.saveNow()
        store.saveNow()
        XCTAssertEqual(try quarantineFiles().map { try Data(contentsOf: $0) }, [data])
    }

    func testImportRejectsDocumentFromANewerVersion() throws {
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Existing"))

        let futureJSON = """
        { "version": 99,
          "tabs": [ { "title": "Future",
                      "anchor": { "displayUUID": "D1", "edge": "right", "position": 0.5 } } ] }
        """

        XCTAssertFalse(store.importData(Data(futureJSON.utf8)))
        XCTAssertEqual(store.tabs.map(\.title), ["Existing"])
    }

    private func assertImportRejectedWithoutReplacingState(_ corruptJSON: String) {
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Existing"))
        let original = store.document

        XCTAssertFalse(store.importData(Data(corruptJSON.utf8)))
        XCTAssertEqual(store.document, original)
    }

    func testImportRejectsWhenLenientDecodingDropsEveryRawTab() {
        let corruptJSON = """
        { "version": 1,
          "tabs": [ { "title": "Missing Anchor" } ] }
        """

        assertImportRejectedWithoutReplacingState(corruptJSON)
    }

    func testImportRejectsMissingTabsWithoutReplacingState() {
        assertImportRejectedWithoutReplacingState(#"{ "version": 1 }"#)
    }

    func testImportRejectsNullTabsWithoutReplacingState() {
        assertImportRejectedWithoutReplacingState(#"{ "version": 1, "tabs": null }"#)
    }

    func testRealEmptyTabsArrayLoadsAndImportsAsAnIntentionalEmptyLayout() throws {
        let emptyJSON = """
        { "version": 1, "tabs": [] }
        """
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(emptyJSON.utf8).write(to: storeURL)

        let store = TabStore(storeURL: storeURL)
        XCTAssertTrue(store.loadedFromDisk)
        XCTAssertTrue(store.tabs.isEmpty)
        XCTAssertTrue(try quarantineFiles().isEmpty)

        store.addTab(makeTab("Existing"))
        XCTAssertTrue(store.importData(Data(emptyJSON.utf8)))
        XCTAssertTrue(store.tabs.isEmpty)
    }

    func testImportAdoptsTheImportedVersionSoTheLayoutCanPersistAgain() throws {
        // Load a document written by a "newer" build — saves are (rightly) disabled…
        let futureJSON = """
        { "version": 99,
          "tabs": [ { "title": "Future",
                      "anchor": { "displayUUID": "D1", "edge": "right", "position": 0.5 } } ] }
        """
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(futureJSON.utf8).write(to: storeURL)
        let store = TabStore(storeURL: storeURL)

        // …then importing a current-version layout must adopt its version too,
        // so the imported tabs aren't silently unpersistable.
        let importedJSON = """
        { "version": 1,
          "tabs": [ { "title": "Imported",
                      "anchor": { "displayUUID": "D1", "edge": "right", "position": 0.5 } } ] }
        """
        XCTAssertTrue(store.importData(Data(importedJSON.utf8)))
        store.saveNow()

        let onDisk = try JSONDecoder().decode(LauncherDocument.self, from: Data(contentsOf: storeURL))
        XCTAssertEqual(onDisk.version, 1)
        XCTAssertEqual(onDisk.tabs.map(\.title), ["Imported"])
    }

    // MARK: Groups (iOS-folder-like)

    /// Adds a tab holding two loose file items (A at slot 0, B at slot 1) and returns
    /// their ids for the group tests.
    private func tabWithTwoItems() -> (tab: Tab, a: UUID, b: UUID) {
        let store = TabStore(storeURL: storeURL)
        let tab = makeTab(); store.addTab(tab)
        let a = DrawerItem(kind: .file, displayName: "A")
        let b = DrawerItem(kind: .file, displayName: "B")
        store.addItem(a, toTab: tab.id)   // slot 0
        store.addItem(b, toTab: tab.id)   // slot 1
        self.groupStore = store
        return (tab, a.id, b.id)
    }
    /// Retains the store built by `tabWithTwoItems` for the duration of a test.
    private var groupStore: TabStore!

    func testGroupItemsFormsAGroupAtTheTargetSlot() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)

        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(items.count, 1)                       // A + B collapsed into one group
        let group = items.first!
        XCTAssertEqual(group.kind, .group)
        XCTAssertEqual(group.slot, 1)                        // takes the target's slot
        XCTAssertEqual(Set(group.children.map(\.id)), [a, b])
        XCTAssertEqual(Set(group.children.map(\.slot)), [0, 1])
    }

    func testGroupItemsIntoExistingGroupAppendsChild() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        let c = DrawerItem(kind: .file, displayName: "C")
        store.addItem(c, toTab: tab.id)                      // slot 2
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)   // group A+B
        let groupID = store.tab(id: tab.id)!.items.first { $0.kind == .group }!.id

        store.groupItems(draggedID: c.id, ontoTargetID: groupID, inTab: tab.id)   // drop C into it
        let group = store.tab(id: tab.id)!.items.first { $0.kind == .group }!
        XCTAssertEqual(Set(group.children.map(\.id)), [a, b, c.id])
        XCTAssertEqual(store.tab(id: tab.id)!.items.count, 1)   // only the group remains
    }

    func testRenameGroup() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)
        let groupID = store.tab(id: tab.id)!.items.first { $0.kind == .group }!.id

        store.renameGroup(groupID: groupID, to: "Work", inTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)!.items.first!.displayName, "Work")
    }

    func testRemoveFromGroupDissolvesWhenBelowTwo() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)
        let groupID = store.tab(id: tab.id)!.items.first { $0.kind == .group }!.id

        // Popping one child leaves a single item, so the group dissolves back to loose
        // items — both A and B at the top level, none a group.
        store.removeFromGroup(childID: a, groupID: groupID, inTab: tab.id)
        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(Set(items.map(\.id)), [a, b])
        XCTAssertTrue(items.allSatisfy { $0.kind != .group })
    }

    func testRemoveFromGroupKeepsGroupWhenTwoRemain() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        let c = DrawerItem(kind: .file, displayName: "C")
        store.addItem(c, toTab: tab.id)
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)
        let groupID = store.tab(id: tab.id)!.items.first { $0.kind == .group }!.id
        store.groupItems(draggedID: c.id, ontoTargetID: groupID, inTab: tab.id)   // group of 3

        store.removeFromGroup(childID: c.id, groupID: groupID, inTab: tab.id)     // → group of 2
        let items = store.tab(id: tab.id)!.items
        let group = items.first { $0.kind == .group }
        XCTAssertNotNil(group)
        XCTAssertEqual(Set(group!.children.map(\.id)), [a, b])
        XCTAssertTrue(items.contains { $0.id == c.id && $0.kind != .group })      // C back at top level
    }

    func testUpdateItemUpdatesAGroupChild() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)
        let group = store.tab(id: tab.id)!.items[0]
        var child = group.children.first { $0.id == a }!
        child.displayName = "Updated"

        store.updateItem(child, inTab: tab.id)

        let updatedGroup = store.tab(id: tab.id)!.items[0]
        XCTAssertEqual(updatedGroup.children.first { $0.id == a }?.displayName, "Updated")
        XCTAssertEqual(updatedGroup.children.first { $0.id == b }?.displayName, "B")
    }

    func testRemoveItemDeletesAGroupChildAndDissolvesThePair() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)

        store.removeItem(id: a, fromTab: tab.id)

        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(items.map(\.id), [b])
        XCTAssertTrue(items.allSatisfy { $0.kind != .group })
    }

    func testRemoveItemDeletesAGroupChildAndKeepsTwoChildGroup() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        let c = DrawerItem(kind: .file, displayName: "C")
        store.addItem(c, toTab: tab.id)
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)
        let groupID = store.tab(id: tab.id)!.items.first { $0.kind == .group }!.id
        store.groupItems(draggedID: c.id, ontoTargetID: groupID, inTab: tab.id)

        store.removeItem(id: c.id, fromTab: tab.id)

        let items = store.tab(id: tab.id)!.items
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .group)
        XCTAssertEqual(Set(items[0].children.map(\.id)), [a, b])
    }

    func testPlaceItemInGroupSwapsChildSlots() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)
        let group = store.tab(id: tab.id)!.items.first { $0.kind == .group }!
        // B is slot 0 (the target came first), A is slot 1.
        let bSlot0 = group.children.first { $0.slot == 0 }!.id

        store.placeItemInGroup(bSlot0, atSlot: 1, groupID: group.id, inTab: tab.id)
        let after = store.tab(id: tab.id)!.items.first { $0.kind == .group }!
        XCTAssertEqual(after.children.first { $0.id == bSlot0 }?.slot, 1)      // moved
        XCTAssertEqual(after.children.first { $0.id != bSlot0 }?.slot, 0)      // the other swapped in
    }

    func testGroupingAGroupIsRejected() {
        let (tab, a, b) = tabWithTwoItems()
        let store = groupStore!
        let c = DrawerItem(kind: .file, displayName: "C")
        store.addItem(c, toTab: tab.id)
        store.groupItems(draggedID: a, ontoTargetID: b, inTab: tab.id)
        let groupID = store.tab(id: tab.id)!.items.first { $0.kind == .group }!.id

        // Dragging a group onto another item must not nest — a no-op.
        store.groupItems(draggedID: groupID, ontoTargetID: c.id, inTab: tab.id)
        XCTAssertEqual(store.tab(id: tab.id)!.items.count, 2)   // group + C, unchanged
        XCTAssertTrue(store.tab(id: tab.id)!.items.contains { $0.id == c.id && $0.kind != .group })
    }

    // MARK: Notes drawer size

    private func makeNotesTab(_ title: String = "Scratch") -> Tab {
        Tab(title: title,
            colorHex: "#FFD60A",
            anchor: ScreenAnchor(displayUUID: "D1", edge: .left, position: 0.4),
            gridColumns: 6, gridRows: 3,
            kind: .notes, notes: "remember the milk")
    }

    func testSetNotesSizePersistsAndReloadsPreservingTab() throws {
        let store = TabStore(storeURL: storeURL)
        let tab = makeNotesTab()
        store.addTab(tab)
        let size = try XCTUnwrap(NotesDrawerSize(width: 620, height: 430, tabPosition: 0.25))
        store.setNotesSize(size, forTab: tab.id)
        store.saveNow()

        let reloaded = TabStore(storeURL: storeURL)
        let saved = try XCTUnwrap(reloaded.tabs.first { $0.id == tab.id })
        XCTAssertEqual(saved.notesSize, size)
        XCTAssertEqual(saved.notes, "remember the milk")
        XCTAssertEqual(saved.anchor, tab.anchor)
        XCTAssertEqual(saved.gridColumns, 6)
        XCTAssertEqual(saved.gridRows, 3)
        XCTAssertEqual(saved.kind, .notes)
    }

    func testSetNotesSizeDoesNotFireOnChange() throws {
        let store = TabStore(storeURL: storeURL)
        let tab = makeNotesTab()
        store.addTab(tab)

        var changes = 0
        store.onChange = { changes += 1 }
        let size = try XCTUnwrap(NotesDrawerSize(width: 620, height: 430))
        store.setNotesSize(size, forTab: tab.id)

        XCTAssertEqual(store.tab(id: tab.id)?.notesSize, size)
        XCTAssertEqual(changes, 0)
    }

    func testSetNotesSizeIgnoresUnknownNonNotesAndNoOpWrites() throws {
        let store = TabStore(storeURL: storeURL)
        let notes = makeNotesTab("Scratch")
        let plain = makeTab("Plain")
        store.addTab(notes)
        store.addTab(plain)

        var changes = 0
        store.onChange = { changes += 1 }
        let size = try XCTUnwrap(NotesDrawerSize(width: 620, height: 430, tabPosition: 0.25))
        let before = store.document

        store.setNotesSize(size, forTab: UUID())
        store.setNotesSize(size, forTab: plain.id)
        store.setNotesSize(nil, forTab: notes.id)
        XCTAssertEqual(store.document, before)
        XCTAssertNil(store.tab(id: notes.id)?.notesSize)
        XCTAssertNil(store.tab(id: plain.id)?.notesSize)

        store.setNotesSize(size, forTab: notes.id)
        XCTAssertEqual(store.tab(id: notes.id)?.notesSize, size)
        let written = store.document

        store.setNotesSize(size, forTab: notes.id)
        XCTAssertEqual(store.document, written)
        XCTAssertEqual(changes, 0)

        store.setNotesSize(nil, forTab: notes.id)
        XCTAssertNil(store.tab(id: notes.id)?.notesSize)
        XCTAssertEqual(store.tab(id: notes.id)?.notes, "remember the milk")
    }

    // MARK: Persistence health

    /// Spins the run loop until `condition` holds or the deadline passes.
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func testDebouncedAutosaveWritesWithoutSaveNow() throws {
        // The autosave now runs on a background queue; pin that it still completes
        // on its own after a mutation (the synchronous saveNow path is pinned by
        // testAddSaveAndReload) and writes this mutation's content, not a stale
        // snapshot.
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Work"))

        waitUntil { FileManager.default.fileExists(atPath: self.storeURL.path) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path),
                      "a mutation must reach disk without an explicit saveNow")
        XCTAssertNil(store.persistenceError)
        let onDisk = try JSONDecoder().decode(LauncherDocument.self, from: Data(contentsOf: storeURL))
        XCTAssertEqual(onDisk.tabs.map(\.title), ["Work"])
    }

    func testFailedAutosavePublishesPersistenceError() throws {
        // The async save path must publish its outcome too — the error is how the
        // user learns a mutation never reached disk.
        let store = TabStore(storeURL: storeURL)
        try blockStorePath()

        store.addTab(makeTab("Work"))

        waitUntil { store.persistenceError != nil }
        XCTAssertNotNil(store.persistenceError)
    }

    /// Blocks `storeURL` with a directory of the same name, so `Data.write` fails.
    private func blockStorePath() throws {
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
    }

    func testFailedSaveSurfacesPersistenceError() throws {
        let store = TabStore(storeURL: storeURL)
        XCTAssertNil(store.persistenceError)
        // Block before mutating: `addTab` schedules a debounced save, and a block
        // installed afterwards could race it into a real file write.
        try blockStorePath()

        store.addTab(makeTab("Work"))
        store.saveNow()

        XCTAssertNotNil(store.persistenceError,
                        "a save that can't reach disk must be visible to the user, not just logged")
    }

    func testSuccessfulSaveClearsPersistenceError() throws {
        let store = TabStore(storeURL: storeURL)
        store.addTab(makeTab("Work"))
        try blockStorePath()
        store.saveNow()
        XCTAssertNotNil(store.persistenceError)

        try FileManager.default.removeItem(at: storeURL)
        store.saveNow()

        XCTAssertNil(store.persistenceError)
        // The document must actually be on disk (not merely "some assertion passed").
        let onDisk = try JSONDecoder().decode(LauncherDocument.self, from: Data(contentsOf: storeURL))
        XCTAssertEqual(onDisk.version, LauncherDocument.currentVersion)
        XCTAssertEqual(onDisk.tabs.map(\.title), ["Work"])
    }

    func testNewerSchemaDocumentRefusesSaveAndSurfacesPersistenceError() throws {
        // A document written by a future build must not be rewritten by this one…
        let future = LauncherDocument(version: LauncherDocument.currentVersion + 1, tabs: [makeTab("Future")])
        let futureData = try JSONEncoder().encode(future)
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try futureData.write(to: storeURL)

        let store = TabStore(storeURL: storeURL)
        XCTAssertTrue(store.loadedFromDisk)
        // …and the refusal must be surfaced at load, so the session's edits being
        // unsaved is never a surprise at quit.
        XCTAssertNotNil(store.persistenceError)

        store.addTab(makeTab("Edits still work in memory"))
        store.saveNow()

        XCTAssertNotNil(store.persistenceError)
        XCTAssertEqual(try Data(contentsOf: storeURL), futureData,
                       "the future document must be left byte-for-byte alone")
    }
}
