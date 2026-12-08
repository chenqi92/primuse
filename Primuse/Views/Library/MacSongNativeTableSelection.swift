#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

extension MacSongNativeTableView.Coordinator {
    func applyRangeSelection(
        from anchor: Int,
        to targetRow: Int,
        targetSong: Song,
        activatingIfNeeded: Bool
    ) {
        guard config.rowCount > 0 else { return }
        let lower = max(0, min(anchor, targetRow))
        let upper = min(config.rowCount - 1, max(anchor, targetRow))
        guard lower <= upper else { return }

        rangeSelectionGeneration &+= 1
        let generation = rangeSelectionGeneration
        let wasInactive = activatingIfNeeded && !config.selection.isActive
        let anchorSeedID = (anchor == selectionAnchorRow ? selectionAnchorSongID : nil)
            ?? config.cachedSongAt(anchor)?.id

        let ordered = config.orderedSongIDs()
        if !ordered.isEmpty {
            if wasInactive {
                let seed = anchorSeedID
                    ?? (ordered.indices.contains(anchor) ? ordered[anchor] : nil)
                    ?? targetSong.id
                config.selection.activate(seed: seed)
            }
            config.selection.selectRange(to: targetSong.id, in: ordered)
            selectionAnchorRow = targetRow
            selectionAnchorSongID = targetSong.id
            refreshVisibleRowSelectionStates()
            return
        }

        if wasInactive {
            config.selection.activate(seed: anchorSeedID ?? targetSong.id)
        }
        selectionAnchorRow = targetRow
        selectionAnchorSongID = targetSong.id
        refreshVisibleRowSelectionStates()

        config.resolveRangeSongIDs(lower...upper) { [weak self] rangeIDs in
            guard let self,
                  self.rangeSelectionGeneration == generation,
                  self.config.selection.isActive,
                  !rangeIDs.isEmpty else { return }
            if wasInactive {
                let resolvedAnchor = anchor <= targetRow ? rangeIDs.first : rangeIDs.last
                if let resolvedAnchor {
                    self.config.selection.selectOnly(resolvedAnchor)
                }
            }
            self.config.selection.selectRange(to: targetSong.id, in: rangeIDs)
            self.refreshVisibleRowSelectionStates()
        }
    }

    func handleRowClick(row: Int, modifiers: NSEvent.ModifierFlags, clickCount: Int) {
        guard let song = config.cachedSongAt(row) ?? config.songAt(row) else { return }
        if config.selection.isActive {
            if clickCount >= 2 {
                config.onPlay(song)
            } else if modifiers.contains(.shift) {
                let anchor = selectionAnchorRow ?? row
                applyRangeSelection(from: anchor, to: row, targetSong: song, activatingIfNeeded: false)
            } else if modifiers.contains(.command) {
                rangeSelectionGeneration &+= 1
                config.selection.toggle(song.id)
                selectionAnchorRow = row
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            } else {
                rangeSelectionGeneration &+= 1
                config.selection.selectOnly(song.id)
                selectionAnchorRow = row
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            }
        } else if clickCount == 1, modifiers.contains(.command) {
            rangeSelectionGeneration &+= 1
            config.selection.activate(seed: song.id)
            selectionAnchorRow = row
            selectionAnchorSongID = song.id
            refreshVisibleRowSelectionStates()
        } else if clickCount == 1, modifiers.contains(.shift) {
            if let anchor = selectionAnchorRow, anchor != row {
                applyRangeSelection(from: anchor, to: row, targetSong: song, activatingIfNeeded: true)
            } else {
                rangeSelectionGeneration &+= 1
                config.selection.activate(seed: song.id)
                selectionAnchorRow = row
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            }
        } else {
            selectionAnchorRow = row
            selectionAnchorSongID = song.id
            config.onPlay(song)
        }
    }

    func handleKeyNavigate(previousRow: Int?, nextRow: Int, modifiers: NSEvent.ModifierFlags) {
        updateHoveredRow(nextRow)
        guard let song = config.cachedSongAt(nextRow) ?? config.songAt(nextRow) else { return }
        if modifiers.contains(.shift) {
            if !config.selection.isActive {
                if let prev = previousRow, prev != nextRow {
                    applyRangeSelection(from: prev, to: nextRow, targetSong: song, activatingIfNeeded: true)
                } else {
                    rangeSelectionGeneration &+= 1
                    config.selection.activate(seed: song.id)
                    selectionAnchorRow = nextRow
                    selectionAnchorSongID = song.id
                    refreshVisibleRowSelectionStates()
                }
            } else {
                let anchor = selectionAnchorRow ?? previousRow ?? nextRow
                applyRangeSelection(from: anchor, to: nextRow, targetSong: song, activatingIfNeeded: false)
            }
        } else if config.selection.isActive {
            if !modifiers.contains(.command) {
                rangeSelectionGeneration &+= 1
                config.selection.selectOnly(song.id)
                selectionAnchorRow = nextRow
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            }
        }
    }

    func handleKeyActivate(row: Int, isSpace: Bool) {
        guard let song = config.cachedSongAt(row) ?? config.songAt(row) else { return }
        if config.selection.isActive, isSpace {
            rangeSelectionGeneration &+= 1
            config.selection.toggle(song.id)
            selectionAnchorRow = row
            selectionAnchorSongID = song.id
            refreshVisibleRowSelectionStates()
        } else {
            config.onPlay(song)
        }
    }

    func handleSelectAll() {
        guard config.rowCount > 0 else { return }
        if !config.selection.isActive {
            config.selection.activate()
        }
        let immediate = config.orderedSongIDs()
        if !immediate.isEmpty {
            config.selection.selectAll(immediate)
            selectionAnchorRow = config.rowCount - 1
            refreshVisibleRowSelectionStates()
        } else {
            config.resolveAllSongIDs { [weak self] ids in
                guard let self, self.config.selection.isActive else { return }
                self.config.selection.selectAll(ids)
                self.selectionAnchorRow = max(0, ids.count - 1)
                self.refreshVisibleRowSelectionStates()
            }
        }
    }

    func handleCancelSelection() {
        guard config.selection.isActive else { return }
        config.selection.deactivate()
        selectionAnchorRow = nil
        selectionAnchorSongID = nil
        refreshVisibleRowSelectionStates()
    }
}
#endif
