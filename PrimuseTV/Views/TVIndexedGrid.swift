#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 从索引栏跳到某个首字母分段的请求;`serial` 让同一个字母可以连按两次。
struct TVGridJumpRequest: Equatable {
    let bucket: String
    let serial: Int
}

/// 带分段的分页网格(专辑墙 / 艺人墙;分段是首字母,年份墙是年份)。
///
/// 大曲库里整墙卡片都参与布局和焦点搜索会卡,所以只渲染一页左右、焦点靠近末尾时续页;
/// 而且渲染的是一个窗口 `[起点, 起点 + 已渲染数)`,不总是从第一张开始:从索引栏跳到 M 时
/// 窗口直接从 M 那一段开始,不用把前面几千张都建出来。没有分段时窗口总从头开始。窗口起点只落在分段起点或段内的整行上,往前补卡片时
/// 已有的行不会重新换行;焦点从窗口第一行往上走,先落到顶上的「更早」一行,它立刻把
/// 前面一页补出来,再把焦点交给上一行同一列的那张卡片。从上面(资料库页头)往下落到「更早」一行时
/// 不补:它只是一颗普通按钮,再往下就是窗口第一行。
struct TVIndexedGrid<Items: RandomAccessCollection, Cell: View>: View
where Items.Element: Identifiable, Items.Index == Int {
    typealias Item = Items.Element

    private struct Entry: Identifiable {
        var id: Item.ID { item.id }
        let index: Int
        let item: Item
    }

    private struct Segment: Identifiable {
        let id: String
        let showsHeader: Bool
        let entries: [Entry]
    }

    /// 最近一次聚焦的是第几项。普通引用:焦点每挪一格都写,不能因此重算网格。
    private final class FocusTrail {
        var index: Int?
    }

    let items: Items
    let sections: [LibraryBrowseSection]
    let columns: [GridItem]
    var spacing: CGFloat
    let jumpRequest: TVGridJumpRequest?
    let scrollProxy: ScrollViewProxy
    /// 把焦点放到某张卡片上(持有 `@FocusState` 的父视图来做)。
    let focusItem: (Item.ID) -> Void
    /// 焦点进入了哪一个分段;父视图拿它点亮索引栏。
    let onSectionFocused: (String) -> Void
    /// 分段标题怎么显示(按年份分段时「没有年份」那一段要换成文字)。
    let sectionTitle: (String) -> String
    /// 整面墙第一段(从第 0 项起的那段)画不画标题。首字母分段时它就是墙顶的「A」「#」,
    /// 资料库页头下面不画,省出一行的高度;窗口从后面某段开始时那一段的标题照画。
    let showsFirstSectionTitle: Bool
    /// 焦点被拿出网格(资料库按 Menu 回页头)时变一下:忘掉记的焦点位置,「更早」一行就不会自动补页。
    let focusExitToken: Int
    private let cell: (Int, Item, @escaping (Bool) -> Void) -> Cell

    /// 窗口起点 = 所在分段的字母 + 段内偏移。曲库变化后各段整体挪动,按字母找回起点,
    /// 窗口仍落在同一段里;那一段没了就回到开头。
    @State private var startBucket: String?
    @State private var startOffset = 0
    @State private var renderedCount: Int
    @State private var focusTrail = FocusTrail()

    /// `revealingIndex`:网格重建时要能直接落到的那一项(回到资料库时上次聚焦的卡片)。
    init(
        items: Items,
        sections: [LibraryBrowseSection],
        columns: [GridItem],
        spacing: CGFloat = 28,
        revealingIndex: Int? = nil,
        jumpRequest: TVGridJumpRequest?,
        scrollProxy: ScrollViewProxy,
        focusItem: @escaping (Item.ID) -> Void,
        onSectionFocused: @escaping (String) -> Void = { _ in },
        sectionTitle: @escaping (String) -> String = { $0 },
        showsFirstSectionTitle: Bool = true,
        focusExitToken: Int = 0,
        @ViewBuilder cell: @escaping (Int, Item, @escaping (Bool) -> Void) -> Cell
    ) {
        self.items = items
        self.sections = sections
        self.columns = columns
        self.spacing = spacing
        self.jumpRequest = jumpRequest
        self.scrollProxy = scrollProxy
        self.focusItem = focusItem
        self.onSectionFocused = onSectionFocused
        self.sectionTitle = sectionTitle
        self.showsFirstSectionTitle = showsFirstSectionTitle
        self.focusExitToken = focusExitToken
        self.cell = cell

        let pageSize = TVLongListPagingPolicy.pageSize
        let columnCount = max(1, columns.count)
        guard let anchor = revealingIndex, items.indices.contains(anchor) else {
            _renderedCount = State(initialValue: pageSize)
            return
        }
        if let (section, start) = LibraryBrowseWindow.start(
            revealing: anchor, sections: sections, columns: columnCount, pageSize: pageSize
        ) {
            // 首次渲染就覆盖到锚点。
            _startBucket = State(initialValue: section.bucket)
            _startOffset = State(initialValue: start - section.range.lowerBound)
            _renderedCount = State(initialValue: TVLongListPagingPolicy.limit(
                after: pageSize, focusedRow: anchor - start, totalCount: items.count - start
            ))
        } else {
            _renderedCount = State(initialValue: TVLongListPagingPolicy.limit(
                after: pageSize, focusedRow: anchor, totalCount: items.count
            ))
        }
    }

    private var columnCount: Int { max(1, columns.count) }

    /// 网格顶部(「更早」一行之上)。跳转后滚到这里:按卡片自身比例对齐的锚点会把
    /// 分段标题和「更早」一行切掉一半。
    private static var topID: String { "tv.indexedGrid.top" }

    private var windowStart: Int {
        guard let startBucket,
              let section = sections.first(where: { $0.bucket == startBucket }) else { return 0 }
        let offset = min(startOffset, max(0, section.range.count - 1))
        return LibraryBrowseWindow.rowAligned(section.range.lowerBound + offset, in: section, columns: columnCount)
    }

    var body: some View {
        let start = windowStart
        let available = items.count - start
        let shown = TVLongListPagingPolicy.clamped(limit: renderedCount, totalCount: available)
        // 跳转后 tvOS 的焦点滚动只给首行卡片上方留约 130pt:「更早」一行和字母标题
        // 都要压进这段空间,否则顶上那行会被可视区切掉一半。
        VStack(alignment: .leading, spacing: 12) {
            if start > 0 {
                earlierRow(windowStart: start)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: spacing) {
                ForEach(segments(start: start, end: start + shown)) { segment in
                    if segment.showsHeader {
                        Section {
                            cells(segment, start: start, shown: shown)
                        } header: {
                            sectionHeader(segment.id)
                        }
                    } else {
                        Section {
                            cells(segment, start: start, shown: shown)
                        }
                    }
                }
            }
        }
        .id(Self.topID)
        .onChange(of: jumpRequest) { _, request in
            guard let request else { return }
            jump(to: request.bucket)
        }
        .onChange(of: focusExitToken) { _, _ in focusTrail.index = nil }
    }

    @ViewBuilder
    private func cells(_ segment: Segment, start: Int, shown: Int) -> some View {
        ForEach(segment.entries) { entry in
            cell(entry.index, entry.item) { focused in
                guard focused else { return }
                focusTrail.index = entry.index
                if let bucket = LibraryBrowseSection.section(containing: entry.index, in: sections)?.bucket {
                    onSectionFocused(bucket)
                }
                renderedCount = TVLongListPagingPolicy.limit(
                    after: shown, focusedRow: entry.index - start, totalCount: items.count - start
                )
            }
        }
    }

    private func sectionHeader(_ bucket: String) -> some View {
        Text(verbatim: sectionTitle(bucket))
            .tvFont(.sectionTitle)
            .foregroundStyle(TVColor.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    /// 窗口里的条目按分段切开;没有分段(按年份、最近添加)时整窗一段、不带标题。
    /// 窗口从某段中间开始时,那一段不显示标题(标题在窗口外)。
    private func segments(start: Int, end: Int) -> [Segment] {
        guard start < end else { return [] }
        func entries(_ range: Range<Int>) -> [Entry] {
            range.map { Entry(index: $0, item: items[$0]) }
        }
        guard !sections.isEmpty else {
            return [Segment(id: "", showsHeader: false, entries: entries(start..<end))]
        }
        return sections.compactMap { section in
            let lower = max(section.range.lowerBound, start)
            let upper = min(section.range.upperBound, end)
            guard lower < upper else { return nil }
            return Segment(
                id: section.bucket,
                showsHeader: lower == section.range.lowerBound && (showsFirstSectionTitle || lower > 0),
                entries: entries(lower..<upper)
            )
        }
    }

    /// 窗口上方的一行:焦点从窗口第一行一落上来就把前面一页补出来,再把焦点交给紧挨着的上一行。
    /// 交接没成功、或焦点是从页头落下来的(没有记着的焦点位置)时,它就是一颗普通按钮,按下效果相同。
    private func earlierRow(windowStart start: Int) -> some View {
        let previousBucket = LibraryBrowseSection.section(containing: start - 1, in: sections)
            .map { sectionTitle($0.bucket) }
        return TVFocusButton(
            radius: 14,
            scale: 1.0,
            lift: 0,
            action: { revealEarlier() },
            onFocusChanged: { focused in
                if focused, focusTrail.index != nil { revealEarlier() }
            }
        ) { focused in
            HStack(spacing: 12) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 22, weight: .semibold))
                if let previousBucket {
                    Text(verbatim: previousBucket)
                        .tvFont(.caption, weight: .semibold)
                }
            }
            .foregroundStyle(focused ? TVColor.onBrand : TVColor.textMuted)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(focused ? TVColor.brand : TVColor.surfaceSubtle, in: .rect(cornerRadius: 14))
        }
        .accessibilityLabel(Text(verbatim: previousBucket ?? "↑"))
    }

    private func revealEarlier() {
        let start = windowStart
        guard start > 0 else { return }
        let reveal = LibraryBrowseWindow.earlierWindow(
            before: start,
            sections: sections,
            columns: columnCount,
            pageSize: TVLongListPagingPolicy.pageSize,
            focusedIndex: focusTrail.index
        )
        guard let section = LibraryBrowseSection.section(containing: reveal.start, in: sections) else {
            startBucket = nil
            startOffset = 0
            renderedCount += start
            return
        }
        startBucket = section.bucket
        startOffset = reveal.start - section.range.lowerBound
        renderedCount += start - reveal.start
        let targetID = items[reveal.target].id
        plog("TV grid reveal earlier start=\(start)→\(reveal.start) target=\(reveal.target) focused=\(focusTrail.index ?? -1)")
        Task { @MainActor in
            // 等补出来的卡片排好版再滚动和交焦点:懒网格没建出来的卡片接不住焦点。
            try? await Task.sleep(nanoseconds: 50_000_000)
            scrollProxy.scrollTo(targetID, anchor: .center)
            try? await Task.sleep(nanoseconds: 50_000_000)
            focusItem(targetID)
        }
    }

    private func jump(to bucket: String) {
        guard let section = sections.first(where: { $0.bucket == bucket }),
              items.indices.contains(section.range.lowerBound) else { return }
        startBucket = section.bucket
        startOffset = 0
        renderedCount = TVLongListPagingPolicy.pageSize
        focusTrail.index = section.range.lowerBound
        let targetID = items[section.range.lowerBound].id
        plog("TV grid jump bucket=\(bucket) start=\(section.range.lowerBound) count=\(section.range.count)")
        Task { @MainActor in
            await Task.yield()
            // 网格顶部贴住可视区顶部:完整露出「更早」一行和这一段的字母标题。
            scrollProxy.scrollTo(Self.topID, anchor: .top)
            try? await Task.sleep(nanoseconds: 50_000_000)
            focusItem(targetID)
            #if DEBUG
            // 截图用:TV_INDEX_REVEAL=1 模拟跳转后在第一行按上键。
            if ProcessInfo.processInfo.environment["TV_INDEX_REVEAL"] == "1" {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                revealEarlier()
            }
            #endif
        }
    }
}

/// 网格右侧的竖排首字母栏。没有内容的字母变灰、焦点直接跳过。
struct TVLetterIndexBar: View {
    static let width: CGFloat = 52

    let availableBuckets: Set<String>
    let currentBucket: String?
    var focusedBucket: FocusState<String?>.Binding
    let onSelect: (String) -> Void

    var body: some View {
        GeometryReader { geo in
            // 27 个字母均分可用高度:顶栏(侧栏)和安全区占掉多少随导航样式而变。
            let rowHeight = min(32, max(22, geo.size.height / CGFloat(LibraryCollationPolicy.buckets.count)))
            VStack(spacing: 0) {
                ForEach(LibraryCollationPolicy.buckets, id: \.self) { bucket in
                    letter(bucket, rowHeight: rowHeight)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
        }
        .frame(width: Self.width)
        // 从网格按右键进来时落在当前所在的字母上,而不是几何上最近的那个:
        // 上下几下就到相邻字母,不用先找自己在哪。
        .defaultFocus(focusedBucket, entryBucket, priority: .userInitiated)
        .focusSection()
    }

    private var entryBucket: String? {
        if let currentBucket, availableBuckets.contains(currentBucket) { return currentBucket }
        return LibraryCollationPolicy.buckets.first(where: availableBuckets.contains)
    }

    private func letter(_ bucket: String, rowHeight: CGFloat) -> some View {
        let enabled = availableBuckets.contains(bucket)
        let focused = focusedBucket.wrappedValue == bucket
        return Button { onSelect(bucket) } label: {
            Text(verbatim: bucket)
                .tvFont(.meta, weight: .semibold)
                .foregroundStyle(
                    focused ? TVColor.onBrand
                        : (enabled ? (currentBucket == bucket ? TVColor.text : TVColor.textMuted)
                           : TVColor.textGhost.opacity(0.5))
                )
                .frame(width: 40, height: rowHeight)
                .background {
                    if focused {
                        Capsule().fill(TVColor.brand)
                    } else if currentBucket == bucket {
                        Capsule().fill(TVColor.surface)
                    }
                }
                .scaleEffect(focused ? 1.25 : 1)
                .animation(.easeOut(duration: 0.12), value: focused)
        }
        .buttonStyle(TVBareButtonStyle())
        .focused(focusedBucket, equals: bucket)
        .focusEffectDisabled()
        .disabled(!enabled)
        .accessibilityIdentifier("tv.library.index." + bucket)
    }
}

/// 焦点在字母栏上时网格中央浮出的大号字母。
struct TVLetterIndexWatermark: View {
    let bucket: String?

    var body: some View {
        ZStack {
            if let bucket {
                Text(verbatim: bucket)
                    .tvFont(size: 160, weight: .bold, design: .rounded, relativeTo: .largeTitle)
                    .foregroundStyle(TVColor.text)
                    .frame(width: 260, height: 260)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 40))
                    .transition(.opacity)
                    .id(bucket)
            }
        }
        .animation(.easeOut(duration: 0.3), value: bucket)
        .allowsHitTesting(false)
    }
}

/// 一页只占完整行。首字母和年代是跳转锚点,不占格子,跨段时不会留下半页空白。
struct TVAlbumPagePlan: Equatable {
    static let storageKey = "primuse.tv.albumWallPaged.v1"
    static let defaultPaged = false
    static let navigationHeight: CGFloat = 46
    static let navigationGap: CGFloat = 22
    static let bottomInset: CGFloat = 14

    let columns: Int
    let rows: Int
    let side: CGFloat
    let gap: CGFloat
    let count: Int

    init(size: CGSize, metrics: TVBrowseGridMetrics, count: Int) {
        let columns = max(1, metrics.columns)
        let gap = metrics.gap
        let height = max(1, size.height - Self.navigationHeight - Self.navigationGap - Self.bottomInset)
        let width = max(1, (size.width + gap) / CGFloat(columns) - gap)
        let minimum = max(metrics.minimumCell, width * 0.75)
        let rows = min(3, max(1, Int((height + gap) / (minimum + gap))))
        self.rows = rows
        self.columns = columns
        self.gap = gap
        self.side = max(1, floor(min(width, (height + gap) / CGFloat(rows) - gap)))
        self.count = max(0, count)
    }

    var capacity: Int { columns * rows }
    var pageCount: Int { (count + capacity - 1) / capacity }

    /// 三屏缩略图合计约 28 MiB,留出一部分共享缓存给播放栏。远端走 480 像素档。
    var thumbnailPixels: Int {
        min(480, Int(sqrt(Double(28 * 1024 * 1024) / Double(3 * capacity * 4))))
    }

    func window(around page: Int) -> Range<Int> {
        let start = max(0, page - 1)
        return start..<max(start, min(pageCount, page + 2))
    }

    func page(containing index: Int) -> Int {
        min(max(index, 0), max(0, count - 1)) / capacity
    }

    func range(_ page: Int) -> Range<Int> {
        guard (0..<pageCount).contains(page) else { return 0..<0 }
        let start = page * capacity
        return start..<min(count, start + capacity)
    }

    /// 最后一页可能没有原来那一行,落到最后一个可用行,不把焦点交给空白。
    func crossing(from index: Int, forward: Bool) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        let target = range(page(containing: index) + (forward ? 1 : -1))
        guard !target.isEmpty else { return nil }
        let row = min(index % capacity / columns, (target.count - 1) / columns)
        return target.lowerBound + row * columns + (forward ? 0 : columns - 1)
    }
}

struct TVAlbumWall: View {
    let layout: TVBrowseLayout<TVAlbumMapper>
    let metrics: TVBrowseGridMetrics
    let cell: CGFloat
    let paged: Bool
    let titles: TVLibraryCoverTitleMode
    let order: LibraryAlbumBrowseOrder
    let memory: TVLibraryBrowseMemory
    var focus: FocusState<String?>.Binding
    let jumpRequest: TVGridJumpRequest?
    let scrollProxy: ScrollViewProxy
    let focusExitToken: Int
    let onSectionFocused: (String) -> Void
    let sectionTitle: (String) -> String
    let open: (TVAlbum) -> Void
    let play: () -> Void

    var body: some View {
        if paged {
            GeometryReader { geometry in
                let plan = TVAlbumPagePlan(size: geometry.size, metrics: metrics, count: layout.items.count)
                if plan.count > 0 { TVPagedAlbumWall(wall: self, plan: plan) }
            }
        } else {
            TVIndexedGrid(
                items: layout.items, sections: layout.sections, columns: metrics.gridItems(cell: cell), spacing: metrics.gap,
                revealingIndex: rememberedIndex, jumpRequest: jumpRequest, scrollProxy: scrollProxy,
                focusItem: { focus.wrappedValue = "album:" + $0 },
                onSectionFocused: onSectionFocused, sectionTitle: sectionTitle,
                showsFirstSectionTitle: !order.hasLetterIndex, focusExitToken: focusExitToken
            ) { index, album, focusChanged in
                card(index: index, album: album, width: cell, focusChanged: focusChanged)
            }
        }
    }

    var rememberedIndex: Int? {
        layout.items.index(ofID: memory.albumID, near: memory.albumIndex)
    }

    func card(index: Int, album: TVAlbum, width: CGFloat, focusChanged: @escaping (Bool) -> Void) -> some View {
        let style: TVAlbumCardCaptionStyle = paged && titles == .always ? .pageOverlay : .init(wallMode: titles)
        return TVAlbumCard(
            album: album, width: width,
            subtitleOverride: style == .onFocus ? album.artistAndReleaseDate : album.artist,
            action: play,
            onFocusChanged: { focused in
                if focused {
                    memory.albumID = album.id
                    memory.albumIndex = index
                }
                focusChanged(focused)
            },
            onOpen: { open(album) }, focusBinding: focus, focusID: "album:" + album.id, captionStyle: style
        )
        .accessibilityIdentifier("tv.library.album.\(index)")
    }
}

struct TVPagedAlbumWall: View {
    @Environment(TVStore.self) private var store
    @Environment(\.tvUsesSystemSidebar) private var usesSystemSidebar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    let wall: TVAlbumWall
    let plan: TVAlbumPagePlan
    enum PageArrow: Hashable { case previous, next }

    static func upNavigationTargetArrow(page: Int, pageCount: Int, hasSections: Bool) -> PageArrow? {
        guard !hasSections, pageCount > 1 else { return nil }
        return page > 0 ? .previous : .next
    }

    @State private var anchor: Int?
    @State private var activeBucket: String?
    @State private var requestedFocus: String?
    @FocusState private var focusedBucket: String?
    @FocusState private var focusedArrow: PageArrow?

    var body: some View {
        let position = anchor ?? wall.rememberedIndex ?? 0
        let page = plan.page(containing: position)
        let bucket = activeBucket ?? section(at: position)
        VStack(spacing: TVAlbumPagePlan.navigationGap) {
            navigation(page: page, active: bucket)
                .frame(height: TVAlbumPagePlan.navigationHeight)
            ZStack(alignment: .top) {
                ForEach(plan.window(around: page), id: \.self) { number in
                    grid(number, visible: number == page)
                        .offset(x: CGFloat(number - page) * (direction == .rightToLeft ? -1 : 1)
                            * CGFloat(plan.columns) * (plan.side + plan.gap))
                        .opacity(number == page ? 1 : 0)
                        .disabled(number != page)
                        .accessibilityHidden(number != page)
                }
            }
            .environment(\.tvAlbumPagePixels, plan.thumbnailPixels)
            .focusSection()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: wall.jumpRequest) { _, request in
            if let request { jump(to: request.bucket) }
        }
        .onChange(of: plan) { _, _ in restoreAnchor() }
        .onChange(of: store.browseLayoutRevision) { _, _ in restoreAnchor() }
        .onChange(of: wall.focusExitToken) { _, _ in requestedFocus = nil }
        .task(id: requestedFocus) {
            guard let id = requestedFocus else { return }
            // 等旧页退出焦点搜索,再把焦点交给新页。
            do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
            guard !Task.isCancelled, requestedFocus == id else { return }
            wall.focus.wrappedValue = "album:" + id
            // 系统侧栏可能在回翻动画结束时把焦点交回页头。按 Menu 或再次翻页会取消这次补位。
            if usesSystemSidebar {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard !Task.isCancelled, requestedFocus == id else { return }
                if wall.focus.wrappedValue == nil { wall.focus.wrappedValue = "album:" + id }
            }
            requestedFocus = nil
        }
    }

    private func grid(_ page: Int, visible: Bool) -> some View {
        let range = plan.range(page)
        return VStack(spacing: plan.gap) {
            ForEach(0..<plan.rows, id: \.self) { row in
                HStack(spacing: plan.gap) {
                    ForEach(0..<plan.columns, id: \.self) { column in
                        let slot = row * plan.columns + column
                        let index = range.lowerBound + slot
                        if range.contains(index) {
                            TVAlbumPageSlot(visible: visible, slot: slot) {
                                let album = wall.layout.items[index]
                                TVAlbumPageButton(
                                    album: album, index: index, plan: plan, titles: wall.titles,
                                    revision: store.browseLayoutRevision, direction: direction
                                ) {
                                    wall.card(index: index, album: album, width: plan.side) { focused in
                                        if focused { activeBucket = section(at: index) }
                                    }
                                    .onMoveCommand { move($0, from: index) }
                                }
                                .equatable()
                                .id(album.id)
                            }
                            .frame(width: plan.side, height: plan.side)
                        }
                    }
                }
                .frame(width: CGFloat(plan.columns) * (plan.side + plan.gap) - plan.gap,
                       height: plan.side, alignment: .leading)
            }
        }
    }

    private func section(at index: Int) -> String? {
        LibraryBrowseSection.section(containing: index, in: wall.layout.sections)?.bucket
    }

    private func restoreAnchor() {
        let index = wall.rememberedIndex ?? min(anchor ?? 0, max(0, plan.count - 1))
        anchor = index
        activeBucket = section(at: index)
        if wall.focus.wrappedValue != nil, index < plan.count { requestedFocus = wall.layout.items[index].id }
    }

    private func show(_ target: Int) {
        guard wall.layout.items.indices.contains(target) else { return }
        let album = wall.layout.items[target]
        wall.focus.wrappedValue = nil
        activeBucket = section(at: target)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { anchor = target }
        requestedFocus = album.id
    }

    private func jump(to bucket: String) {
        guard let section = wall.layout.sections.first(where: { $0.bucket == bucket }) else { return }
        show(section.range.lowerBound)
    }

    private func move(_ command: MoveCommandDirection, from index: Int) {
        let rtl = direction == .rightToLeft
        let offset = index % plan.capacity
        switch command {
        case .left, .right:
            let next = (command == .right) != rtl
            let column = offset % plan.columns
            if column == (next ? plan.columns - 1 : 0) {
                if let target = plan.crossing(from: index, forward: next) { show(target) }
            } else {
                let target = index + (next ? 1 : -1)
                if wall.layout.items.indices.contains(target) { wall.focus.wrappedValue = "album:" + wall.layout.items[target].id }
            }
        case .up:
            if offset >= plan.columns {
                wall.focus.wrappedValue = "album:" + wall.layout.items[index - plan.columns].id
            } else if let bucket = section(at: index) {
                focusedBucket = bucket
            } else if let arrow = Self.upNavigationTargetArrow(
                page: plan.page(containing: index),
                pageCount: plan.pageCount,
                hasSections: !wall.layout.sections.isEmpty
            ) {
                focusedArrow = arrow
            }
        case .down:
            if offset + plan.columns < plan.capacity, index + plan.columns < plan.count {
                wall.focus.wrappedValue = "album:" + wall.layout.items[index + plan.columns].id
            }
        default: break
        }
    }

    private func navigation(page: Int, active: String?) -> some View {
        HStack(spacing: 18) {
            if !wall.layout.sections.isEmpty {
                let buckets = wall.order.hasLetterIndex ? LibraryCollationPolicy.buckets : wall.layout.sections.map(\.bucket)
                HStack(spacing: 2) {
                    ForEach(buckets, id: \.self) { bucket in
                        let available = wall.layout.sections.contains { $0.bucket == bucket }
                        let focused = focusedBucket == bucket
                        Button { jump(to: bucket) } label: {
                            Text(verbatim: wall.sectionTitle(bucket))
                                .tvFont(.caption, weight: .semibold)
                                .lineLimit(1).minimumScaleFactor(0.66)
                                .foregroundStyle(focused ? TVColor.onFocusFill : (available ? TVColor.text : TVColor.textGhost))
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(focused ? TVColor.focusFill : (active == bucket ? TVColor.surfaceStrong : .clear),
                                            in: .rect(cornerRadius: 12))
                        }
                        .buttonStyle(TVBareButtonStyle()).focusEffectDisabled()
                        .focused($focusedBucket, equals: bucket)
                        .disabled(!available)
                        .accessibilityIdentifier("tv.library.index." + bucket)
                    }
                }
                .focusSection()
            } else {
                Spacer()
            }
            HStack(spacing: 8) {
                arrow(page: page, next: false)
                Text(verbatim: "\(min(plan.pageCount, page + 1)) / \(plan.pageCount)")
                    .tvFont(.caption, weight: .semibold).monospacedDigit()
                    .foregroundStyle(TVColor.textMuted).lineLimit(1).fixedSize()
                    .accessibilityIdentifier("tv.library.page")
                arrow(page: page, next: true)
            }
        }
        .focusSection()
    }

    private func arrow(page: Int, next: Bool) -> some View {
        let destination = plan.range(page + (next ? 1 : -1))
        return TVFocusButton(capsule: true, scale: 1.08, lift: 0, action: {
            if let first = destination.first { show(first) }
        }) { focused in
            Image(systemName: next ? "chevron.forward" : "chevron.backward")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                .frame(width: 46, height: 42)
                .background(focused ? TVColor.focusFill : TVColor.surface, in: Capsule())
        }
        .focused($focusedArrow, equals: next ? .next : .previous)
        .disabled(destination.isEmpty)
        .opacity(destination.isEmpty ? 0.28 : 1)
        .accessibilityIdentifier(next ? "tv.library.nextPage" : "tv.library.previousPage")
    }
}

/// 平移整页和点亮索引不改变卡片。只有卡片内容、布局或导航目标发生变化时才重建菜单和焦点绑定。
private struct TVAlbumPageButton<Content: View>: View, Equatable {
    let album: TVAlbum
    let index: Int
    let plan: TVAlbumPagePlan
    let titles: TVLibraryCoverTitleMode
    let revision: Int
    let direction: LayoutDirection
    @ViewBuilder let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index && lhs.plan == rhs.plan && lhs.album == rhs.album
            && lhs.titles == rhs.titles && lhs.revision == rhs.revision && lhs.direction == rhs.direction
    }

    var body: some View { content() }
}

/// 等当前页稳定后,逐格建立邻页。翻页复用已建好的按钮与封面,移出三页范围即取消任务。
private struct TVAlbumPageSlot<Card: View>: View {
    let visible: Bool
    let slot: Int
    @ViewBuilder let card: () -> Card
    @Environment(\.scenePhase) private var phase
    @State private var prepared = false

    var body: some View {
        if visible || (phase == .active && prepared) {
            card().onAppear { prepared = true }
        } else {
            Color.clear.task(id: phase) {
                guard phase == .active else { return }
                do { try await Task.sleep(for: .milliseconds(250 + slot * 36)) } catch { return }
                if !Task.isCancelled { prepared = true }
            }
        }
    }
}
#endif
