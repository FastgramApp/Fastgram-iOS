import XCTest

final class CarPlayFolderLayoutTests: XCTestCase {
    func testNoFoldersKeepsAllChatsAsTheOnlyDestination() {
        let layout = CarPlayFolderLayout(orderedIds: [0], maximumTabCount: 4, selectedId: nil)
        XCTAssertEqual(layout.directIds, [0])
        XCTAssertTrue(layout.overflowIds.isEmpty)
        XCTAssertEqual(layout.selectedId, 0)
    }

    func testAllAvailableTabsAreUsedBeforeAddingOverflow() {
        let fitting = CarPlayFolderLayout(orderedIds: [0, 10, 20, 30], maximumTabCount: 4, selectedId: 30)
        XCTAssertEqual(fitting.directIds, [0, 10, 20, 30])
        XCTAssertTrue(fitting.overflowIds.isEmpty)

        let overflowing = CarPlayFolderLayout(orderedIds: [0, 10, 20, 30, 40], maximumTabCount: 4, selectedId: 30)
        XCTAssertEqual(overflowing.directIds, [0, 10, 20])
        XCTAssertEqual(overflowing.overflowIds, [30, 40])
        XCTAssertEqual(overflowing.selectedId, 30)
    }

    func testEveryFolderRemainsReachableWithinRuntimeLimits() {
        for capacity in 2 ... 6 {
            for count in 0 ... 25 {
                let ids = (0 ..< count).map(Int32.init)
                let layout = CarPlayFolderLayout(orderedIds: ids, maximumTabCount: capacity, selectedId: ids.last)
                let displayedTabCount = layout.directIds.count + (layout.overflowIds.isEmpty ? 0 : 1)
                XCTAssertLessThanOrEqual(displayedTabCount, capacity)
                XCTAssertEqual(layout.directIds + layout.overflowIds, ids)
                XCTAssertEqual(Set(layout.directIds).intersection(layout.overflowIds), [])
                XCTAssertEqual(layout.selectedId, ids.last)
            }
        }
    }

    func testSelectionUsesIdentityAcrossRenameAndReorder() {
        // Names are deliberately absent from the layout: a renamed folder has
        // the same identity, even when it moves between a direct tab and overflow.
        let before = CarPlayFolderLayout(orderedIds: [0, 10, 20, 30, 40], maximumTabCount: 3, selectedId: 10)
        let after = CarPlayFolderLayout(orderedIds: [20, 0, 30, 40, 10], maximumTabCount: 3, selectedId: before.selectedId)
        XCTAssertTrue(before.directIds.contains(10))
        XCTAssertTrue(after.overflowIds.contains(10))
        XCTAssertEqual(after.selectedId, 10)
        XCTAssertEqual(after.directIds + after.overflowIds, [20, 0, 30, 40, 10])
    }

    func testDeletedSelectionFallsBackToAllChatsInItsSyncedPosition() {
        let layout = CarPlayFolderLayout(orderedIds: [20, 0, 30], maximumTabCount: 4, selectedId: 10)
        XCTAssertEqual(layout.directIds, [20, 0, 30])
        XCTAssertEqual(layout.selectedId, 0)
    }

    func testSingleListFallbackStillExposesEveryOtherFolder() {
        for capacity in [-1, 0, 1] {
            let layout = CarPlayFolderLayout(orderedIds: [20, 0, 10, 30], maximumTabCount: capacity, selectedId: 10)
            XCTAssertEqual(layout.directIds, [10])
            XCTAssertEqual(layout.overflowIds, [20, 0, 30])
            XCTAssertEqual(layout.selectedId, 10)
        }
    }

    func testDuplicateAndMissingDestinationsAreHandledWithoutInvalidSelection() {
        let layout = CarPlayFolderLayout(orderedIds: [20, 0, 20, 10, 0], maximumTabCount: 2, selectedId: 20)
        XCTAssertEqual(layout.directIds + layout.overflowIds, [20, 0, 10])
        XCTAssertEqual(layout.selectedId, 20)

        let empty = CarPlayFolderLayout(orderedIds: [], maximumTabCount: 1, selectedId: 20)
        XCTAssertTrue(empty.directIds.isEmpty)
        XCTAssertTrue(empty.overflowIds.isEmpty)
        XCTAssertNil(empty.selectedId)

        let withoutAll = CarPlayFolderLayout(orderedIds: [20, 10], maximumTabCount: 4, selectedId: nil)
        XCTAssertEqual(withoutAll.selectedId, 20)
    }
}
