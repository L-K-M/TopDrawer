import Foundation

/// A target reported by the currently displayed drawer content for external drops.
/// Occupied cells use stable item identity. A top-level slot is carried only when it
/// is unambiguous; empty cells also retain their local slot so their frames stay unique.
enum ExternalDropTarget: Hashable {
    case occupiedItem(id: UUID, topLevelPlacementSlot: Int?)
    case emptySlot(localSlot: Int, topLevelPlacementSlot: Int?)

    var topLevelPlacementSlot: Int? {
        switch self {
        case .occupiedItem(_, let slot), .emptySlot(_, let slot):
            return slot
        }
    }
}

/// Drawer destinations perform moves themselves. A copy-only drag must
/// never authorize moving the original file, including a move to Trash.
enum DrawerDropOperation {
    case copy, move

    static func resolve(tab: TabKind, item: ItemKind?, hasFiles: Bool,
                        allowsCopy: Bool, allowsMove: Bool) -> Self? {
        guard tab == .items || tab == .folder else { return nil }
        let moves = item == .trash || item == .folder || (tab == .folder && item != .application)
        if moves { return hasFiles && allowsMove ? .move : nil }
        return allowsCopy ? .copy : nil
    }
}
