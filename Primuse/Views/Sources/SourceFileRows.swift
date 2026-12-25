import PrimuseKit
import SwiftUI

// MARK: - 文件页的行

struct SourceFolderRow: View {
    let name: String
    let songCount: Int?
    let scope: SourceFolderScope
    /// 按 ID 寻址的源认不出子目录在不在范围里,不写「不扫描」。
    let showsOutside: Bool
    /// 根页「音乐目录」里写上完整路径,同名的目录分得开。
    var detail: String?
    var showsChevron = true
    /// 标成了「不放进资料库」。这一行自己带着标签按钮时不用再写。
    var isExcluded = false

    var body: some View {
        HStack(spacing: 12) {
            DirectoryFolderTile(
                icon: isExcluded ? DirectoryFolderTagStyle(.excluded).systemImage : "folder.fill",
                tint: !isExcluded && (scope.isScanned || scope == .containsSelections) ? .blue : .gray
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let detail {
                    Text(verbatim: detail)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private var subtitle: String? {
        if isExcluded { return DirectoryFolderTagStyle(.excluded).title }
        if let songCount, songCount > 0 {
            return String(format: String(localized: "source_files_folder_count_format"), songCount)
        }
        if scope == .outside, showsOutside {
            return String(localized: "source_files_folder_outside")
        }
        return nil
    }
}

struct SourceAudioFileRow: View {
    let file: SourceFileBrowserPolicy.AudioFile
    let songs: [Song] // crash-pattern: allow library-array-property bounded tracks belonging to a single source audio file
    let showsNotInLibrary: Bool

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        HStack(spacing: 12) {
            SourceFormatTile(file: file)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.entry.name)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if showsNotInLibrary {
                        Text("source_files_not_in_library")
                            .foregroundStyle(.orange)
                    } else if let detail {
                        Text(detail)
                            .foregroundStyle(.secondary)
                    }
                    if let lyrics = file.lyrics.first {
                        Text((lyrics.name as NSString).pathExtension.uppercased())
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let song = songs.first, song.sourceID != AppleMusicLibraryService.systemSourceID {
                OfflineAudioStatusBadge(snapshot: sourceManager.offlineAudioSnapshotEntry(for: song).snapshot)
            }
        }
        .contentShape(Rectangle())
    }

    private var detail: String? {
        var parts: [String] = []
        if songs.count > 1 {
            parts.append(String(format: String(localized: "source_files_cue_songs_format"), songs.count))
        } else if let song = songs.first {
            if let quality = SourceFileQualityText.make(for: song) { parts.append(quality) }
        }
        if file.entry.size > 0 {
            parts.append(SourceByteText.string(file.entry.size))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// 标成「不放进资料库」的文件夹,打开时最上面的一段说明:这里还能做什么、怎么让歌回来。
struct SourceExcludedFolderNote: View {
    /// 这个源新扫到的歌要等扫描走完才隐藏(见 `DirectoryFolderTag.hidesAfterScan`)。
    let hidesAfterScan: Bool

    var body: some View {
        let style = DirectoryFolderTagStyle(.excluded)
        VStack(alignment: .leading, spacing: 6) {
            Label(style.title, systemImage: style.systemImage)
                .foregroundStyle(.secondary)
            Text(verbatim: hint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var hint: String {
        let hint = String(localized: "source_files_excluded_hint")
        return hidesAfterScan ? hint + "\n" + String(localized: "source_files_excluded_drive_hint") : hint
    }
}
