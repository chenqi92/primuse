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
            let seed = anchorSeedID
                ?? (ordered.indices.contains(anchor) ? ordered[anchor] : nil)
                ?? targetSong.id
            if wasInactive {
                config.selection.activate(seed: seed)
            } else if !config.selection.hasAnchor {
                config.selection.selectOnly(seed)
            }
            selectionAnchorRow = anchor
            selectionAnchorSongID = seed
            config.selection.selectRange(to: targetSong.id, in: ordered)
            config.selection.promoteToBatchIfNeeded()
            refreshVisibleRowSelectionStates()
            return
        }

        if wasInactive {
            config.selection.activate(seed: anchorSeedID)
        }
        selectionAnchorRow = anchor
        selectionAnchorSongID = anchorSeedID
        refreshVisibleRowSelectionStates()

        config.resolveRangeSongIDs(lower...upper) { [weak self] rangeIDs in
            guard let self,
                  self.rangeSelectionGeneration == generation,
                  self.config.selection.isActive || self.config.selection.hasSelection,
                  !rangeIDs.isEmpty else { return }
            let resolvedAnchor = anchor <= targetRow ? rangeIDs.first : rangeIDs.last
            if let resolvedAnchor {
                if self.selectionAnchorRow == anchor, self.selectionAnchorSongID == nil {
                    self.selectionAnchorSongID = resolvedAnchor
                }
                if wasInactive || !self.config.selection.hasAnchor {
                    self.config.selection.selectOnly(resolvedAnchor)
                }
            }
            self.config.selection.selectRange(to: targetSong.id, in: rangeIDs)
            self.config.selection.promoteToBatchIfNeeded()
            self.refreshVisibleRowSelectionStates()
        }
    }

    /// 指针停在哪一行时,序号这一格换成播放键:「单击歌曲」设为选中、又没在多选时才换。
    var showsHoverPlayButton: Bool {
        !config.selection.isActive && SongRowClickBehavior.current().clickSelects
    }

    /// 点一行(`SongSelectionDesktopClick`)。`onPlayButton`:点在序号那一格的播放键上,直接播放。
    func handleRowClick(row: Int, modifiers: NSEvent.ModifierFlags, clickCount: Int, onPlayButton: Bool = false) {
        guard let song = config.cachedSongAt(row) ?? config.songAt(row) else { return }
        let selection = config.selection
        let command = modifiers.contains(.command)
        let shift = modifiers.contains(.shift)
        if onPlayButton, !command, !shift, showsHoverPlayButton {
            if clickCount == 1 { config.onPlay(song) }
            return
        }
        let clickSelects = SongRowClickBehavior.current().clickSelects
        let click = SongSelectionDesktopClick.resolve(
            isSelecting: selection.isActive, command: command, shift: shift,
            clickSelects: clickSelects, clickCount: clickCount
        )
        switch click {
        case .rowAction:
            selectionAnchorRow = row
            selectionAnchorSongID = song.id
            config.onPlay(song)
        case .ignore:
            break
        case .extendRange:
            if selection.isActive {
                applyRangeSelection(from: selectionAnchorRow ?? row, to: row, targetSong: song, activatingIfNeeded: false)
            } else if let anchor = selectionAnchorRow, anchor != row, !clickSelects || selection.hasSelection {
                // 单击选中一首之后 ⇧ 点:从它连到这一首,选到两首就进多选。「单击就播放」时从上一次点的那一行连,并进入多选。
                applyRangeSelection(from: anchor, to: row, targetSong: song, activatingIfNeeded: !clickSelects)
            } else {
                selectSingleRow(row, song: song, as: clickSelects ? .selectQuietly : .beginSelection)
            }
        case .beginSelection, .selectOnly, .selectQuietly, .toggle:
            selectSingleRow(row, song: song, as: click)
        }
    }

    private func selectSingleRow(_ row: Int, song: Song, as click: SongSelectionDesktopClick) {
        rangeSelectionGeneration &+= 1
        config.selection.apply(click, songID: song.id, orderedIDs: { [] })
        selectionAnchorRow = row
        selectionAnchorSongID = song.id
        refreshVisibleRowSelectionStates()
    }

    /// 按下时先不处理、松开才算的单击(按住拖走就不算):「单击就播放」时的单击(拖走不开播),
    /// 和点在已选中的几首之一上的单击(拖走的是选中的几首,松开才只选这一首)。
    func shouldDeferRowClick(row: Int, modifiers: NSEvent.ModifierFlags, clickCount: Int) -> Bool {
        guard clickCount == 1, !modifiers.contains(.command), !modifiers.contains(.shift) else { return false }
        let selection = config.selection
        if !selection.isActive, !SongRowClickBehavior.current().clickSelects { return true }
        guard let songID = (config.cachedSongAt(row) ?? config.songAt(row))?.id else { return false }
        return selection.count > 1 && selection.contains(songID)
    }

    /// 从这一行拖出去的歌:这一首,或拖的是选中的几首之一时全部选中的;超过上限就不让拖。
    func dragSongIDs(forRow row: Int) -> [String]? {
        guard let song = config.cachedSongAt(row) ?? config.songAt(row) else { return nil }
        let ids = SongDragPayload.songIDs(dragging: song.id, selection: config.selection, orderedIDs: config.orderedSongIDs)
        return ids.count <= SongDragPayload.maxSongs ? ids : nil
    }

    /// 右键点在没选中的行上:「单击歌曲」设为选中、又没在多选时,先选中这一行(同 Finder),菜单作用于谁一眼看得出。
    func selectRowForContextMenu(_ row: Int, song: Song) {
        tableView?.focusedRow = row
        let selection = config.selection
        guard !selection.isActive, !selection.contains(song.id),
              SongRowClickBehavior.current().clickSelects else { return }
        selectSingleRow(row, song: song, as: .selectQuietly)
    }

    /// 点在最后一行下面的空白处:单击选中的那一首取消选中(多选不动,同 Finder)。
    func handleEmptyAreaClick() {
        guard !config.selection.isActive, config.selection.hasSelection else { return }
        config.selection.clear()
        selectionAnchorRow = nil
        selectionAnchorSongID = nil
        refreshVisibleRowSelectionStates()
    }

    func handleKeyNavigate(previousRow: Int?, nextRow: Int, modifiers: NSEvent.ModifierFlags) {
        updateHoveredRow(nextRow)
        guard let song = config.cachedSongAt(nextRow) ?? config.songAt(nextRow) else { return }
        let selection = config.selection
        let clickSelects = SongRowClickBehavior.current().clickSelects
        if modifiers.contains(.shift) {
            if !selection.isActive, !clickSelects || !selection.hasSelection {
                if let prev = previousRow, prev != nextRow, !clickSelects {
                    let anchor = selectionAnchorRow ?? prev
                    applyRangeSelection(from: anchor, to: nextRow, targetSong: song, activatingIfNeeded: true)
                } else {
                    selectSingleRow(nextRow, song: song, as: clickSelects ? .selectQuietly : .beginSelection)
                }
            } else {
                let anchor = selectionAnchorRow ?? previousRow ?? nextRow
                applyRangeSelection(from: anchor, to: nextRow, targetSong: song, activatingIfNeeded: false)
            }
        } else if selection.isActive {
            if !modifiers.contains(.command) {
                selectSingleRow(nextRow, song: song, as: .selectOnly)
            }
        } else if clickSelects, !modifiers.contains(.command) {
            // 「单击歌曲」设为选中时,上下键移动选中的那一首(同 Finder)。
            selectSingleRow(nextRow, song: song, as: .selectQuietly)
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
        guard config.selection.isActive else {
            handleEmptyAreaClick()
            return
        }
        config.selection.deactivate()
        selectionAnchorRow = nil
        selectionAnchorSongID = nil
        refreshVisibleRowSelectionStates()
    }
}
#endif
