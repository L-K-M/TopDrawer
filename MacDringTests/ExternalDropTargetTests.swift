import XCTest
@testable import MacDring

final class ExternalDropTargetTests: XCTestCase {

    func testFileMovesRequirePermissionFromSource() {
        for (tab, item) in [(TabKind.folder, nil as ItemKind?), (.items, .folder), (.items, .trash)] {
            XCTAssertEqual(DrawerDropOperation.resolve(tab: tab, item: item, hasFiles: true,
                                                      allowsCopy: true, allowsMove: true), .move)
            XCTAssertNil(DrawerDropOperation.resolve(tab: tab, item: item, hasFiles: true,
                                                    allowsCopy: true, allowsMove: false))
            XCTAssertNil(DrawerDropOperation.resolve(tab: tab, item: item, hasFiles: false,
                                                    allowsCopy: true, allowsMove: true))
        }
    }

    func testAddingLinksAndOpeningWithAppsDoesNotMoveFiles() {
        XCTAssertEqual(DrawerDropOperation.resolve(tab: .items, item: nil, hasFiles: false,
                                                  allowsCopy: true, allowsMove: false), .copy)
        XCTAssertEqual(DrawerDropOperation.resolve(tab: .folder, item: .application, hasFiles: true,
                                                  allowsCopy: true, allowsMove: true), .copy)
        XCTAssertNil(DrawerDropOperation.resolve(tab: .items, item: nil, hasFiles: true,
                                                allowsCopy: false, allowsMove: true))
    }

    func testTopLevelPlacementContextIsExplicitAndOptional() {
        let topLevelItem = ExternalDropTarget.occupiedItem(
            id: UUID(), topLevelPlacementSlot: 4)
        let contextLocalItem = ExternalDropTarget.occupiedItem(
            id: UUID(), topLevelPlacementSlot: nil)
        let topLevelEmpty = ExternalDropTarget.emptySlot(
            localSlot: 4, topLevelPlacementSlot: 4)
        let groupEmpty = ExternalDropTarget.emptySlot(
            localSlot: 4, topLevelPlacementSlot: nil)

        XCTAssertEqual(topLevelItem.topLevelPlacementSlot, 4)
        XCTAssertNil(contextLocalItem.topLevelPlacementSlot)
        XCTAssertEqual(topLevelEmpty.topLevelPlacementSlot, 4)
        XCTAssertNil(groupEmpty.topLevelPlacementSlot)
    }

    func testGroupLocalEmptySlotsRemainDistinctFrameTargets() {
        let first = ExternalDropTarget.emptySlot(localSlot: 1, topLevelPlacementSlot: nil)
        let second = ExternalDropTarget.emptySlot(localSlot: 2, topLevelPlacementSlot: nil)

        XCTAssertNotEqual(first, second)
    }
}
