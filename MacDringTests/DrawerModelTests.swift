import XCTest
@testable import MacDring

final class DrawerModelTests: XCTestCase {

    // MARK: Type-to-find outside the filter field

    func testTypingInASmallDrawerStartsASearch() {
        let model = DrawerModel()
        model.kind = .items
        model.items = [DrawerItem(kind: .application, displayName: "Finder", slot: 0),
                       DrawerItem(kind: .application, displayName: "Safari", slot: 1)]
        XCTAssertFalse(model.isSearchable, "Two items are below the always-visible threshold")

        XCTAssertTrue(model.continueTypeToFind("s"))
        XCTAssertTrue(model.continueTypeToFind("a"))
        XCTAssertEqual(model.searchQuery, "sa")
        XCTAssertEqual(model.searchResults.map(\.displayName), ["Safari"])
        XCTAssertEqual(model.selectedItemID, model.items[1].id, "Return opens the top match")
        XCTAssertEqual(model.searchFocusRequest, 2, "Each keystroke asks the view to focus the field")
    }

    func testDeleteShortensAQueryWhoseFieldLostFocus() {
        let model = DrawerModel()
        model.kind = .items
        model.items = [DrawerItem(kind: .application, displayName: "Safari", slot: 0)]
        XCTAssertFalse(model.deleteBackwardInTypeToFind(), "Nothing to delete: Delete passes on")

        model.continueTypeToFind("saf")
        XCTAssertTrue(model.deleteBackwardInTypeToFind())
        XCTAssertEqual(model.searchQuery, "sa")
        XCTAssertEqual(model.searchFocusRequest, 2, "and hands editing back to the field")
    }

    func testNotesDrawersNeverTypeToFind() {
        let model = DrawerModel()
        model.kind = .notes
        XCTAssertFalse(model.continueTypeToFind("a"))
        XCTAssertFalse(model.deleteBackwardInTypeToFind())
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertEqual(model.searchFocusRequest, 0)
    }

    // MARK: Clipboard

    func testClipboardSearchMatchesFullTextAndPreservesRecency() {
        let model = DrawerModel()
        model.kind = .clipboard
        let text = String(repeating: "x", count: 200) + " CAFÉ"
        let entries = [ClipboardEntry(id: UUID(), text: text, date: Date()),
                       ClipboardEntry(id: UUID(), text: "café earlier", date: Date()),
                       ClipboardEntry(id: UUID(), text: "unrelated", date: Date())]
        model.clipboardEntries = entries
        model.searchQuery = " cafe "

        XCTAssertTrue(model.isSearchable)
        XCTAssertEqual(model.clipboardSearchResults.map(\.id), Array(entries.prefix(2)).map(\.id))
        // The row shows the match even though it lies past the plain preview.
        XCTAssertEqual(model.clipboardSearchResults.first?.excerpt.matched, "CAFÉ")
        XCTAssertEqual(model.selectedItemID, entries[0].id)
    }

    func testClipboardKeyboardSelectionCopiesWithoutLaunching() {
        let model = DrawerModel()
        model.kind = .clipboard
        model.clipboardEntries = [ClipboardEntry(id: UUID(), text: "match newest", date: Date()),
                                  ClipboardEntry(id: UUID(), text: "match earlier", date: Date())]
        var copied: [UUID] = []
        model.onCopyClipboardEntry = { copied.append($0) }
        model.onLaunch = { _ in XCTFail("Clipboard text must never launch") }
        model.searchQuery = "match"
        model.moveSelection(down: true)
        model.launchSelection()

        XCTAssertEqual(copied, [model.clipboardEntries[1].id])
        model.clipboardEntries.removeLast()
        XCTAssertEqual(model.selectedItemID, model.clipboardEntries.first?.id)
        model.launchSelection()
        XCTAssertEqual(copied.last, model.clipboardEntries.first?.id)

        model.searchQuery = "missing"
        model.launchSelection()
        XCTAssertEqual(copied.count, 2)
        model.clearSearch()
        XCTAssertNil(model.selectedItemID)
        model.launchSelection()
        XCTAssertEqual(copied.count, 3)
    }

    func testClearingClipboardHistoryClearsSelection() {
        let model = DrawerModel()
        model.kind = .clipboard
        model.clipboardEntries = [ClipboardEntry(id: UUID(), text: "copy", date: Date())]
        model.searchQuery = "copy"
        XCTAssertNotNil(model.selectedItemID)
        model.clipboardEntries = []
        XCTAssertNil(model.selectedItemID)
        XCTAssertTrue(model.isSearchable)
    }

    func testHistoryChangesClearStaleCopyErrors() {
        let model = DrawerModel()
        model.kind = .clipboard
        model.clipboardEntries = [ClipboardEntry(id: UUID(), text: "copy", date: Date())]
        model.clipboardError = "Copy failed"
        model.clipboardEntries = []
        XCTAssertNil(model.clipboardError)
    }

    // MARK: Search

    func testActiveSearchStaysEditableWhenLiveListingShrinks() {
        let model = DrawerModel()
        model.kind = .folder
        XCTAssertFalse(model.isSearchable)
        model.items = (0..<DrawerSearch.minItemsToShow).map {
            DrawerItem(kind: .file, displayName: "Match \($0)", slot: $0)
        }
        XCTAssertTrue(model.isSearchable)
        model.searchQuery = "match"

        model.items.removeLast()
        XCTAssertTrue(model.isSearching)
        XCTAssertTrue(model.isSearchable, "An active filter must keep its field visible")
        XCTAssertEqual(model.searchResults.count, model.items.count)

        model.items = []
        XCTAssertTrue(model.isSearchable, "No matches must still allow editing the filter")
        XCTAssertEqual(model.searchQuery, "match")
        XCTAssertTrue(model.searchResults.isEmpty)

        model.clearSearch()
        XCTAssertFalse(model.isSearching)
        XCTAssertFalse(model.isSearchable)
    }

    func testNotesDoNotOfferSearchWithAnActiveQuery() {
        let model = DrawerModel()
        model.kind = .notes
        model.searchQuery = "stale query"

        XCTAssertFalse(model.isSearchable)
    }

    func testItemAtSlotFindsByGridSlotIncludingGaps() {
        let model = DrawerModel()
        let a = DrawerItem(kind: .file, displayName: "A", slot: 0)
        let b = DrawerItem(kind: .file, displayName: "B", slot: 3)   // gap at 1, 2
        model.items = [a, b]

        XCTAssertEqual(model.item(atSlot: 0)?.id, a.id)
        XCTAssertEqual(model.item(atSlot: 3)?.id, b.id)
        XCTAssertNil(model.item(atSlot: 1))
        XCTAssertNil(model.item(atSlot: 2))
    }

    // MARK: External drop targets

    func testExternalDropTargetResolvesIdentityOnlyInVisibleContext() {
        let model = DrawerModel()
        let topLevel = DrawerItem(kind: .application, displayName: "Top", slot: 0)
        let child = DrawerItem(kind: .folder, displayName: "Child", slot: 0)
        let group = DrawerItem(kind: .group, displayName: "Group", slot: 1, children: [child])
        model.items = [topLevel, group]

        XCTAssertEqual(model.item(forExternalDropTarget: .occupiedItem(
            id: topLevel.id, topLevelPlacementSlot: topLevel.slot))?.id,
                       topLevel.id)
        XCTAssertNil(model.item(forExternalDropTarget: .occupiedItem(
            id: child.id, topLevelPlacementSlot: nil)))
        XCTAssertNil(model.item(forExternalDropTarget: .emptySlot(
            localSlot: 2, topLevelPlacementSlot: 2)))
        XCTAssertNil(model.item(forExternalDropTarget: nil))

        model.openGroupID = group.id
        XCTAssertEqual(model.item(forExternalDropTarget: .occupiedItem(
            id: child.id, topLevelPlacementSlot: nil))?.id,
                       child.id)
        XCTAssertNil(model.item(forExternalDropTarget: .occupiedItem(
            id: topLevel.id, topLevelPlacementSlot: topLevel.slot)))
    }

    func testErasingFilterClearsSelectionOfHiddenGroupChild() {
        let model = DrawerModel()
        let child = DrawerItem(kind: .file, displayName: "Needle", slot: 0)
        let sibling = DrawerItem(kind: .file, displayName: "Other", slot: 1)
        let group = DrawerItem(kind: .group, displayName: "Projects", slot: 0, children: [child, sibling])
        let others = (1..<DrawerSearch.minItemsToShow).map {
            DrawerItem(kind: .file, displayName: "File \($0)", slot: $0)
        }
        model.items = [group] + others
        XCTAssertTrue(model.isSearchable)
        model.searchQuery = "needle"
        XCTAssertEqual(model.selectedItemID, child.id)

        // Backspace updates the field binding directly.
        model.searchQuery = ""
        XCTAssertNil(model.selectedItemID)
        // Return with no selection opens the first visible item.
        model.launchSelection()
        XCTAssertEqual(model.openGroupID, group.id)
        model.moveSelection(.right)
        XCTAssertEqual(model.selectedItemID, child.id)
    }

    func testExternalDropTargetResolvesFlattenedSearchResult() {
        let model = DrawerModel()
        let topLevel = DrawerItem(kind: .file, displayName: "Unrelated", slot: 0)
        let child = DrawerItem(kind: .application, displayName: "Needle App", slot: 0)
        let group = DrawerItem(kind: .group, displayName: "Group", slot: 1, children: [child])
        model.items = [topLevel, group]
        model.searchQuery = "needle"

        XCTAssertEqual(model.displayedItems.map(\.id), [child.id])
        XCTAssertEqual(model.item(forExternalDropTarget: .occupiedItem(
            id: child.id, topLevelPlacementSlot: nil))?.id,
                       child.id)
        XCTAssertNil(model.item(forExternalDropTarget: .occupiedItem(
            id: topLevel.id, topLevelPlacementSlot: nil)))
    }

    func testExternalDropTargetPlacementContextFollowsDisplayedContext() {
        let model = DrawerModel()
        let topLevel = DrawerItem(kind: .file, displayName: "Top", slot: 3)
        let child = DrawerItem(kind: .file, displayName: "Nested", slot: 3)
        let group = DrawerItem(kind: .group, displayName: "Group", slot: 0, children: [child])
        model.items = [topLevel, group]

        XCTAssertEqual(model.externalDropTarget(for: topLevel, atLocalSlot: 3),
                       .occupiedItem(id: topLevel.id, topLevelPlacementSlot: 3))
        XCTAssertEqual(model.externalDropTarget(for: nil, atLocalSlot: 4),
                       .emptySlot(localSlot: 4, topLevelPlacementSlot: 4))

        model.openGroupID = group.id
        XCTAssertEqual(model.externalDropTarget(for: child, atLocalSlot: 3),
                       .occupiedItem(id: child.id, topLevelPlacementSlot: nil))
        XCTAssertEqual(model.externalDropTarget(for: nil, atLocalSlot: 4),
                       .emptySlot(localSlot: 4, topLevelPlacementSlot: nil))

        model.openGroupID = nil
        model.searchQuery = "top"
        XCTAssertEqual(model.externalDropTarget(for: topLevel, atLocalSlot: 3),
                       .occupiedItem(id: topLevel.id, topLevelPlacementSlot: nil))
    }

    // MARK: Notes

    /// Records what `onNotesChanged` was called with, which is what `TabController`
    /// persists against.
    private func recordingModel() -> (DrawerModel, () -> [(String, UUID)]) {
        let model = DrawerModel()
        var persisted: [(String, UUID)] = []
        model.onNotesChanged = { text, id in persisted.append((text, id)) }
        return (model, { persisted })
    }

    /// `notes` is the editor's input on every update pass, so an edit that is only
    /// persisted is handed straight back to the editor as the pre-edit text.
    /// `NotesEditorHostSessionTests.testARefreshAfterAnEditSendsNothingWhenTheDrawerMirrorsIt`
    /// runs the same call through the reconciler and shows what the miss costs.
    func testNotesEditForTheOpenDocumentIsMirroredAndPersisted() {
        let (model, persisted) = recordingModel()
        let note = UUID()
        model.documentID = note
        model.notes = "# a"

        model.handleNotesEdit("# a typed", forDocument: note)

        XCTAssertEqual(model.notes, "# a typed")
        XCTAssertEqual(persisted().map(\.0), ["# a typed"])
        XCTAssertEqual(persisted().map(\.1), [note])
    }

    /// An edit the editor reported for the note the drawer has already left: still
    /// persisted, against that note, but it is not this drawer's text any more.
    func testNotesEditForAnotherDocumentIsPersistedButNotMirrored() {
        let (model, persisted) = recordingModel()
        model.documentID = UUID()
        model.notes = "# b"
        let left = UUID()

        model.handleNotesEdit("# a, edited just before the switch", forDocument: left)

        XCTAssertEqual(model.notes, "# b", "the open note's text must not be overwritten")
        XCTAssertEqual(persisted().map(\.0), ["# a, edited just before the switch"],
                       "the edit carries its own text, not the open note's")
        XCTAssertEqual(persisted().map(\.1), [left], "the edit still belongs to the note it names")
    }

    /// With no notes tab open there is nothing to mirror into — but the edit is not
    /// dropped, because the store is the last word on whether its note still exists.
    func testNotesEditWithNoOpenDocumentIsStillPersisted() {
        let (model, persisted) = recordingModel()

        let orphan = UUID()
        model.handleNotesEdit("# stray", forDocument: orphan)

        XCTAssertEqual(model.notes, "")
        XCTAssertEqual(persisted().map(\.0), ["# stray"])
        XCTAssertEqual(persisted().map(\.1), [orphan])
    }

    /// An edit that matches the text already shown still reaches the controller: a
    /// pending quit is waiting on this callback to end its wait, and a flush that
    /// reported no net change would otherwise hold the quit to its full timeout.
    func testUnchangedNotesEditIsStillPersisted() {
        let (model, persisted) = recordingModel()
        let note = UUID()
        model.documentID = note
        model.notes = "# a"

        model.handleNotesEdit("# a", forDocument: note)

        XCTAssertEqual(model.notes, "# a")
        XCTAssertEqual(persisted().map(\.0), ["# a"], "the flush reply must still be acknowledged")
        XCTAssertEqual(persisted().map(\.1), [note])
    }

    // MARK: Groups

    func testVisibleItemsFollowsTheOpenGroup() {
        let model = DrawerModel()
        let a = DrawerItem(kind: .file, displayName: "A", slot: 0)
        let b = DrawerItem(kind: .file, displayName: "B", slot: 1)
        let group = DrawerItem(kind: .group, displayName: "G", slot: 0, children: [a, b])
        model.items = [group]

        XCTAssertEqual(model.visibleItems.map(\.id), [group.id])   // top level
        model.openGroupID = group.id
        XCTAssertEqual(Set(model.visibleItems.map(\.id)), [a.id, b.id])   // inside the group
        XCTAssertEqual(model.visibleItem(atSlot: 1)?.id, b.id)
    }

    func testOpenGroupIDClearsWhenTheGroupDisappears() {
        // Popping a child until the group dissolves reassigns `items`; the open-group id
        // must not linger pointing at a group that's gone (else reorder/dwell misroute).
        let model = DrawerModel()
        let a = DrawerItem(kind: .file, displayName: "A", slot: 0)
        let b = DrawerItem(kind: .file, displayName: "B", slot: 1)
        let group = DrawerItem(kind: .group, displayName: "G", slot: 0, children: [a, b])
        model.items = [group]
        model.openGroupID = group.id

        // Simulate the dissolve: the store replaces items with two loose ones.
        model.items = [a, b]
        XCTAssertNil(model.openGroupID)
        XCTAssertNil(model.openGroup)
        XCTAssertEqual(Set(model.visibleItems.map(\.id)), [a.id, b.id])   // back at the top level
    }

    func testOpenGroupIDSurvivesAReorderWithinTheGroup() {
        // A reorder inside the group replaces `items` but the group still exists — the
        // user must stay inside it.
        let model = DrawerModel()
        let a = DrawerItem(kind: .file, displayName: "A", slot: 0)
        let b = DrawerItem(kind: .file, displayName: "B", slot: 1)
        let group = DrawerItem(kind: .group, displayName: "G", slot: 0, children: [a, b])
        model.items = [group]
        model.openGroupID = group.id

        // Same group id, children reordered.
        var reordered = group
        reordered.children = [b, a]
        model.items = [reordered]
        XCTAssertEqual(model.openGroupID, group.id)
        XCTAssertNotNil(model.openGroup)
    }

    // MARK: Preview

    func testSpacePreviewsTopResultWithNoSelection() {
        let model = DrawerModel()
        model.kind = .folder
        let items = (0..<3).map { DrawerItem(kind: .file, displayName: "File \($0)", slot: $0) }
        model.items = items
        XCTAssertNil(model.selectedItemID)

        var previewed: DrawerItem?
        model.onPreviewItem = { previewed = $0 }
        model.previewSelection()
        XCTAssertEqual(previewed?.id, items[0].id)
    }

    func testSpaceAndReturnUseSlotOrderAfterRearrangingFiles() {
        let model = DrawerModel()
        let later = DrawerItem(kind: .file, displayName: "Later", slot: 8)
        let first = DrawerItem(kind: .file, displayName: "First", slot: 2)
        model.items = [later, first]
        XCTAssertNil(model.selectedItemID)

        var previewed: UUID?
        var launched: UUID?
        model.onPreviewItem = { previewed = $0.id }
        model.onLaunch = { launched = $0.id }
        XCTAssertTrue(model.previewSelection())
        model.launchSelection()
        XCTAssertEqual(launched, first.id)
        XCTAssertEqual(previewed, launched)

        model.selectedItemID = later.id
        XCTAssertTrue(model.previewSelection())
        model.launchSelection()
        XCTAssertEqual(launched, later.id)
        XCTAssertEqual(previewed, launched)
    }

    func testSpaceDoesNotSkipAnEarlierGroupToPreviewALaterFile() {
        let model = DrawerModel()
        let file = DrawerItem(kind: .file, displayName: "File", slot: 3)
        let group = DrawerItem(kind: .group, displayName: "Group", slot: 0)
        model.items = [file, group]
        model.onPreviewItem = { _ in XCTFail("The file is below the group") }
        XCTAssertFalse(model.previewSelection())
        model.launchSelection()
        XCTAssertEqual(model.openGroupID, group.id)
    }

    func testPreviewFallsBackToTopSearchResultWithNoSelection() {
        let model = DrawerModel()
        model.kind = .folder
        let items = (0..<5).map { DrawerItem(kind: .file, displayName: "File \($0)", slot: $0) }
        model.items = items
        model.searchQuery = "file 3"
        // Pin the filter result first so a failure points at filtering vs. the fallback.
        XCTAssertEqual(model.displayedItems.map(\.id), [items[3].id])

        var previewed: DrawerItem?
        model.onPreviewItem = { previewed = $0 }
        model.previewSelection()
        XCTAssertEqual(previewed?.id, items[3].id)
    }

    func testSpacePreviewsSelectedItemWhenSelectionExists() {
        let model = DrawerModel()
        model.kind = .folder
        let items = (0..<3).map { DrawerItem(kind: .file, displayName: "File \($0)", slot: $0) }
        model.items = items
        model.selectedItemID = items[1].id

        var previewed: DrawerItem?
        model.onPreviewItem = { previewed = $0 }
        model.previewSelection()
        XCTAssertEqual(previewed?.id, items[1].id)
    }

    func testSpaceDoesNotConsumeWhenTheTopItemIsNotPreviewable() {
        let model = DrawerModel()
        let group = DrawerItem(kind: .group, displayName: "Group", slot: 0, children: [
            DrawerItem(kind: .file, displayName: "Child", slot: 0)
        ])
        model.items = [group]
        var previews = 0
        model.onPreviewItem = { _ in previews += 1 }

        XCTAssertFalse(model.previewSelection())
        XCTAssertEqual(previews, 0)
    }

    func testLaunchFallsBackToTheTopVisibleItemLikePreview() {
        let model = DrawerModel()
        let items = (0..<3).map { DrawerItem(kind: .file, displayName: "File \($0)", slot: $0) }
        model.items = items
        var launched: [UUID] = []
        model.onLaunch = { launched.append($0.id) }

        model.launchSelection()
        XCTAssertEqual(launched, [items[0].id])
    }

    func testOnlyDeliberateOpensTakeKeyboardFocus() {
        // A hover- or spring-load-opened drawer must not pull keystrokes out of
        // whatever the user is doing; click/hotkey opens may.
        XCTAssertTrue(DrawerOpenReason.click.takesKeyFocus)
        XCTAssertTrue(DrawerOpenReason.hotkey.takesKeyFocus)
        XCTAssertFalse(DrawerOpenReason.hover.takesKeyFocus)
        XCTAssertFalse(DrawerOpenReason.springLoad.takesKeyFocus)
        XCTAssertFalse(DrawerOpenReason.drop.takesKeyFocus)
    }
}
