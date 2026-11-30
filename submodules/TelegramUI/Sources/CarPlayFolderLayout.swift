/// The folder destinations available through CarPlay's finite tab bar.
/// Folder IDs, rather than names or positions, keep selection stable after a sync.
struct CarPlayFolderLayout {
    let directIds: [Int32]
    let overflowIds: [Int32]
    let selectedId: Int32?

    init(orderedIds: [Int32], maximumTabCount: Int, selectedId: Int32?) {
        var seenIds = Set<Int32>()
        let ids = orderedIds.filter { seenIds.insert($0).inserted }
        let resolvedSelection = selectedId.flatMap { ids.contains($0) ? $0 : nil }
            ?? (ids.contains(0) ? 0 : ids.first)
        self.selectedId = resolvedSelection

        if maximumTabCount <= 1 {
            // A single list with a folder-picker button needs no tab bar. Keep
            // the selected folder visible and expose every other folder in the picker.
            self.directIds = resolvedSelection.map { [$0] } ?? []
            self.overflowIds = ids.filter { $0 != resolvedSelection }
        } else if ids.count > maximumTabCount {
            // Reserve the last tab for the overflow picker instead of dropping folders.
            self.directIds = Array(ids.prefix(maximumTabCount - 1))
            self.overflowIds = Array(ids.dropFirst(maximumTabCount - 1))
        } else {
            self.directIds = ids
            self.overflowIds = []
        }
    }
}
