import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 单条评论卡片

struct SongCommentCardView: View {
    let item: SongCommentItem
    let appearance: NowPlayingAppearance?
    let isCarouselCard: Bool
    let showsDivider: Bool
    let onCopy: () -> Void
    let onHide: () -> Void
    let onBlockAuthor: () -> Void

    @State private var isExpanded = false
    @State private var showsAllReplies = false
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    private var primaryColor: Color { appearance?.primary ?? .primary }
    private var secondaryColor: Color { appearance?.secondary ?? .secondary }
    private var tertiaryColor: Color { appearance?.tertiary ?? Color.secondary.opacity(0.68) }

    /// 按字符宽幅（全角/CJK 计 2，半角计 1）与换行数判断评论是否可能超过 6 行折叠阈值。
    private var isLongContent: Bool {
        var lineCount = 1
        var weightedCount = 0
        for scalar in item.content.unicodeScalars {
            if scalar == "\n" {
                lineCount += 1
                if lineCount > 5 { return true }
            } else {
                weightedCount += scalar.value >= 0x2E80 ? 2 : 1
                if weightedCount > 190 { return true }
            }
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 11) {
                CommentAvatarView(urlString: item.avatarURL, authorName: item.authorName, size: 34)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 6) {
                    headerRow
                    bodyText
                    if !item.replies.isEmpty {
                        repliesBlock
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, isCarouselCard ? 14 : 18)
            .padding(.vertical, isCarouselCard ? 13 : 14)

            if showsDivider {
                Rectangle()
                    .fill(primaryColor.opacity(0.08))
                    .frame(height: 0.5)
                    .padding(.leading, 63)
                    .padding(.trailing, 18)
            }
        }
        .background {
            if isCarouselCard {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(primaryColor.opacity(appearance?.isLight == true ? 0.06 : 0.08))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(primaryColor.opacity(0.08), lineWidth: 0.5)
                    }
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            actionMenuButtons
        }
    }

    private var headerRow: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: item.authorName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(primaryColor.opacity(0.92))
                        .lineLimit(1)

                    if item.isPinned {
                        tagPill(Text("comments_badge_pinned"), tint: .accentColor)
                    } else if let badge = item.badge, !badge.isEmpty {
                        tagPill(Text(verbatim: badge), tint: .orange)
                    }
                }

                let meta = formattedMetaLine
                if !meta.isEmpty {
                    Text(verbatim: meta)
                        .font(.caption2)
                        .foregroundStyle(tertiaryColor)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if let likes = item.likedCount, likes > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "hand.thumbsup")
                            .font(.system(size: 11, weight: .medium))
                        Text(verbatim: CommentAPIServerPolicy.compactLikeCount(likes))
                            .font(.caption.monospacedDigit())
                    }
                    .foregroundStyle(tertiaryColor)
                }

                Menu {
                    actionMenuButtons
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tertiaryColor)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("more"))
            }
        }
    }

    private func tagPill(_ text: Text, tint: Color) -> some View {
        text
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private var bodyText: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: item.content)
                .font(.system(size: 15))
                .lineSpacing(4.5)
                .foregroundStyle(primaryColor)
                .lineLimit(isExpanded ? nil : 6)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if isLongContent {
                Button {
                    tapGuard.perform {
                        withAnimation(.snappy(duration: 0.24)) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    Text(isExpanded ? LocalizedStringKey("player_carousel_show_less") : LocalizedStringKey("comments_expand"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 1)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var repliesBlock: some View {
        let previewLimit = 2
        let visibleReplies = showsAllReplies ? item.replies : Array(item.replies.prefix(previewLimit))
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(visibleReplies) { reply in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(verbatim: reply.authorName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(primaryColor.opacity(0.86))
                        if let target = reply.replyToAuthorName, !target.isEmpty {
                            Text("comments_reply_to \(target)")
                                .font(.caption2)
                                .foregroundStyle(tertiaryColor)
                        }
                    }
                    Text(verbatim: reply.content)
                        .font(.footnote)
                        .lineSpacing(3)
                        .foregroundStyle(secondaryColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if item.replies.count > previewLimit {
                Button {
                    tapGuard.perform {
                        withAnimation(.snappy(duration: 0.24)) {
                            showsAllReplies.toggle()
                        }
                    }
                } label: {
                    Text(showsAllReplies
                         ? LocalizedStringKey("player_carousel_show_less")
                         : LocalizedStringKey("comments_replies_more \(item.replies.count - previewLimit)"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(primaryColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.top, 2)
    }

    @ViewBuilder
    private var actionMenuButtons: some View {
        Button {
            onCopy()
        } label: {
            Label("comments_action_copy", systemImage: "doc.on.doc")
        }
        Button {
            onHide()
        } label: {
            Label("comments_action_hide", systemImage: "eye.slash")
        }
        Button(role: .destructive) {
            onBlockAuthor()
        } label: {
            Label("comments_action_block_author", systemImage: "person.crop.circle.badge.xmark")
        }
    }

    private var formattedMetaLine: String {
        var parts: [String] = []
        if let timeText = item.timeText, !timeText.isEmpty {
            parts.append(timeText)
        } else if let date = item.timestamp {
            parts.append(Self.formatDate(date))
        }
        if let location = item.location, !location.isEmpty {
            parts.append(location)
        }
        return parts.joined(separator: " · ")
    }

    private static func formatDate(_ date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval >= 0, interval < 7 * 86_400 {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            return formatter.localizedString(for: date, relativeTo: Date())
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - 头像、骨架屏与轻提示

struct CommentAvatarView: View {
    let urlString: String?
    let authorName: String
    let size: CGFloat

    @State private var loadedImage: CommentAvatarPlatformImage?

    var body: some View {
        ZStack {
            Circle()
                .fill(Self.gradient(for: authorName))
            if let image = cachedOrLoadedImage {
                #if os(macOS)
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                #else
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                #endif
            } else {
                Text(verbatim: Self.initial(for: authorName))
                    .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.94))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
        .task(id: urlString) {
            guard let urlString, !urlString.isEmpty else {
                loadedImage = nil
                return
            }
            if let cached = CommentAvatarCache.shared.cachedImage(for: urlString) {
                loadedImage = cached
                return
            }
            loadedImage = await CommentAvatarCache.shared.loadImage(from: urlString)
        }
        .accessibilityHidden(true)
    }

    private var cachedOrLoadedImage: CommentAvatarPlatformImage? {
        if let loadedImage { return loadedImage }
        guard let urlString else { return nil }
        return CommentAvatarCache.shared.cachedImage(for: urlString)
    }

    private static func initial(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    private static func gradient(for name: String) -> LinearGradient {
        var hash: UInt64 = 5381
        for byte in name.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let hue = Double(hash % 360) / 360.0
        let top = Color(hue: hue, saturation: 0.48, brightness: 0.78)
        let bottom = Color(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1.0), saturation: 0.56, brightness: 0.58)
        return LinearGradient(colors: [top, bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct SongCommentSkeletonList: View {
    let appearance: NowPlayingAppearance?
    let isCarousel: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    private var fill: Color {
        (appearance?.primary ?? .primary).opacity(pulse ? 0.14 : 0.07)
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: isCarousel ? 10 : 0) {
                ForEach(0..<5, id: \.self) { index in
                    HStack(alignment: .top, spacing: 11) {
                        Circle()
                            .fill(fill)
                            .frame(width: 34, height: 34)
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(fill)
                                .frame(width: 108, height: 12)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(fill)
                                .frame(maxWidth: .infinity)
                                .frame(height: 13)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(fill)
                                .frame(width: index.isMultiple(of: 2) ? 210 : 165, height: 13)
                        }
                    }
                    .padding(.horizontal, isCarousel ? 14 : 18)
                    .padding(.vertical, 15)
                }
            }
            .padding(.top, 8)
        }
        .scrollDisabled(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        // 归零后再回来才会重新动起来,不会停在一张静止的骨架上。
        .onDisappear { pulse = false }
    }
}

struct SongCommentsToastPill: View {
    let message: String

    var body: some View {
        Text(verbatim: message)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
            .allowsHitTesting(false)
    }
}
