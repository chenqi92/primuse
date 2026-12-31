#if !os(tvOS)
import SwiftUI
import PrimuseKit

/// 刮削预览页与选项页的次要手动编辑入口：低调的小铅笔按钮，不抢搜索与保存的主次。
struct ScrapeReviewEditButton: View {
    var hasManualEdits = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            #if os(macOS)
            Image(systemName: "pencil")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(hasManualEdits ? PMColor.brand : PMColor.textMuted)
                .frame(width: 24, height: 24)
                .background(
                    hasManualEdits ? PMColor.brand.opacity(0.14) : PMColor.glassBtn,
                    in: Circle()
                )
                .overlay {
                    Circle().strokeBorder(
                        hasManualEdits ? PMColor.brand.opacity(0.4) : PMColor.cardBorder,
                        lineWidth: 0.5
                    )
                }
                .contentShape(Circle())
            #else
            Image(systemName: "pencil")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(hasManualEdits ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 30, height: 30)
                .background(
                    hasManualEdits ? AnyShapeStyle(.tint.opacity(0.14)) : AnyShapeStyle(.fill.tertiary),
                    in: Circle()
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            #endif
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .help(Text("scrape_review_edit_metadata"))
        #endif
        .accessibilityLabel(Text("scrape_review_edit_metadata"))
        .accessibilityIdentifier("scrape.review.editMetadata")
    }
}

/// 字段布局里元数据区的轻量标题行，承载手动编辑入口（即使刮削未返回任何文字字段也可见）。
struct ScrapeReviewFieldMetadataHeader: View {
    let hasManualEdits: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("metadata")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            ScrapeReviewEditButton(hasManualEdits: hasManualEdits, action: action)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scrape.review.metadataHeader")
    }
}

/// 单曲刮削结果页的手动元数据编辑表单：仅更新预览草稿，不直接写回资料库或音乐源。
struct ScrapeManualMetadataSheet: View {
    let song: Song
    @State private var form: ScrapeManualMetadataForm
    let onApply: (ScrapeManualMetadataForm) -> Void
    let onCancel: () -> Void

    @FocusState private var focusedField: ScrapeField?

    init(
        song: Song,
        form: ScrapeManualMetadataForm,
        onApply: @escaping (ScrapeManualMetadataForm) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.song = song
        _form = State(initialValue: form)
        self.onApply = onApply
        self.onCancel = onCancel
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    private func binding(for field: ScrapeField) -> Binding<String> {
        Binding(
            get: { form.text(for: field) },
            set: { form.setText($0, for: field) }
        )
    }

    private func placeholder(for field: ScrapeField) -> String {
        if field == .title { return String(localized: "title") }
        let original = form.originalValues[field]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return original.isEmpty ? (field == .year ? "YYYY-MM-DD" : "—") : original
    }

    private func applyIfValid() {
        guard form.isValid, form.hasFormChanges else { return }
        onApply(form)
    }

    private func advanceFocus(from field: ScrapeField) {
        let fields = form.editableFields
        guard let index = fields.firstIndex(of: field) else {
            focusedField = nil
            return
        }
        let nextIndex = fields.index(after: index)
        focusedField = nextIndex < fields.endIndex ? fields[nextIndex] : nil
    }

    #if !os(macOS)
    private var iosBody: some View {
        NavigationStack {
            Form {
                if !form.textFields.isEmpty {
                    Section {
                        ForEach(form.textFields, id: \.self) { field in
                            iosFieldRow(field)
                        }
                    }
                }
                if !form.numericFields.isEmpty {
                    Section {
                        ForEach(form.numericFields, id: \.self) { field in
                            iosFieldRow(field)
                        }
                    }
                }
                Section {
                    Button("reset", role: .destructive) {
                        form.resetToOriginal()
                    }
                    .disabled(!form.canResetToOriginal)
                    .accessibilityIdentifier("scrape.manual.reset")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("scrape_review_edit_metadata")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel", action: onCancel)
                        .accessibilityIdentifier("scrape.manual.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("done", action: applyIfValid)
                        .disabled(!form.isValid || !form.hasFormChanges)
                        .accessibilityIdentifier("scrape.manual.apply")
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func iosFieldRow(_ field: ScrapeField) -> some View {
        let error = form.validationError(for: field)?.message
        let current = form.text(for: field)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(field.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 76, alignment: .leading)
                TextField(
                    "",
                    text: binding(for: field),
                    prompt: Text(verbatim: placeholder(for: field)).foregroundStyle(Color.secondary.opacity(0.65))
                )
                .focused($focusedField, equals: field)
                .multilineTextAlignment(.leading)
                .keyboardType(field == .year ? .numbersAndPunctuation : (field.isNumericMetadata ? .numberPad : .default))
                .textInputAutocapitalization(field.isNumericMetadata ? .never : .words)
                .autocorrectionDisabled(field.isNumericMetadata)
                .submitLabel(field == form.editableFields.last ? .done : .next)
                .font(field.isNumericMetadata ? .body.monospacedDigit() : .body)
                .onSubmit { advanceFocus(from: field) }
                .accessibilityLabel(Text(field.label))
                .accessibilityIdentifier("scrape.manual.field." + field.rawValue)
                if !current.isEmpty {
                    Button {
                        form.setText("", for: field)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("clear"))
                }
            }
            if let error {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("scrape.manual.error." + field.rawValue)
            }
        }
    }
    #endif

    #if os(macOS)
    private var macSubtitle: String {
        ScrapeReviewContext(song: song).subtitle(for: .title) ?? song.title
    }

    private var macBody: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("scrape_review_edit_metadata"),
                subtitle: Text(verbatim: macSubtitle),
                systemImage: "pencil",
                onClose: onCancel
            )

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(form.textFields, id: \.self) { field in
                        macTextRow(field)
                    }
                    if !form.numericFields.isEmpty {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(form.numericFields, id: \.self) { field in
                                macNumericColumn(field)
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(.horizontal, MacSheetMetrics.horizontalPadding)
                .padding(.vertical, 16)
            }
            .frame(maxHeight: .infinity)

            MacSheetFooter {
                Button("reset") { form.resetToOriginal() }
                    .buttonStyle(.macSheetText())
                    .disabled(!form.canResetToOriginal)
                    .accessibilityIdentifier("scrape.manual.reset")
            } trailing: {
                Button("cancel", action: onCancel)
                    .buttonStyle(.macSheet)
                    .accessibilityIdentifier("scrape.manual.cancel")
                Button("done", action: applyIfValid)
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!form.isValid || !form.hasFormChanges)
                    .accessibilityIdentifier("scrape.manual.apply")
            }
        }
        .frame(minWidth: 460, idealWidth: 500, minHeight: 340, idealHeight: 420)
        .background(PMColor.bg)
        .onAppear { focusedField = form.editableFields.first }
    }

    private func macTextRow(_ field: ScrapeField) -> some View {
        let error = form.validationError(for: field)?.message
        let changed = form.isFieldModified(field)
        let isFocused = focusedField == field
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(field.label)
                    .font(PMFont.bodyS)
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 104, alignment: .leading)
                TextField(
                    "",
                    text: binding(for: field),
                    prompt: Text(verbatim: placeholder(for: field)).foregroundStyle(PMColor.textFaint)
                )
                .focused($focusedField, equals: field)
                .macSheetField(isFocused: isFocused, tint: error != nil ? PMColor.bad : nil)
                .onSubmit { advanceFocus(from: field) }
                .accessibilityLabel(Text(field.label))
                .accessibilityIdentifier("scrape.manual.field." + field.rawValue)
                Circle()
                    .fill(error != nil ? PMColor.bad : (changed ? PMColor.brand : .clear))
                    .frame(width: 7, height: 7)
            }
            if let error {
                Text(verbatim: error)
                    .font(PMFont.caption)
                    .foregroundStyle(PMColor.bad)
                    .padding(.leading, 114)
                    .accessibilityIdentifier("scrape.manual.error." + field.rawValue)
            }
        }
    }

    private func macNumericColumn(_ field: ScrapeField) -> some View {
        let error = form.validationError(for: field)?.message
        let changed = form.isFieldModified(field)
        let isFocused = focusedField == field
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                MacSheetFieldLabel(field.label)
                if changed || error != nil {
                    Circle()
                        .fill(error != nil ? PMColor.bad : PMColor.brand)
                        .frame(width: 6, height: 6)
                }
            }
            TextField(
                "",
                text: binding(for: field),
                prompt: Text(verbatim: placeholder(for: field)).foregroundStyle(PMColor.textFaint)
            )
            .focused($focusedField, equals: field)
            .monospacedDigit()
            .macSheetField(isFocused: isFocused, tint: error != nil ? PMColor.bad : nil)
            .onSubmit { advanceFocus(from: field) }
            .accessibilityLabel(Text(field.label))
            .accessibilityIdentifier("scrape.manual.field." + field.rawValue)
            if let error {
                Text(verbatim: error)
                    .font(PMFont.caption)
                    .foregroundStyle(PMColor.bad)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("scrape.manual.error." + field.rawValue)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    #endif
}

/// 卡片中心离滚动视图中线多远（右边为正）。`bounds(of:)` 给的是换算到这张卡本地坐标的
/// 滚动视图范围，原点已经在 contentMargins 以内，直接拿卡片中点去减。
func scrapeReviewOffsetFromCenter(_ geometry: GeometryProxy) -> CGFloat {
    guard let bounds = geometry.bounds(of: .scrollView(axis: .horizontal)) else { return 0 }
    return geometry.size.width / 2 - bounds.midX
}

/// 离中间越远：越小、朝中间转开、远处淡出。只缩放和转，不挪位置，点到的就是看到的那张。
/// 写成文件内的自由函数 —— `visualEffect` 的闭包不继承视图的 MainActor 隔离。
func scrapeCoverFlowEffect(
    _ content: EmptyVisualEffect,
    offsetFromCenter: CGFloat,
    step: CGFloat,
    reduceMotion: Bool
) -> some VisualEffect {
    let position: CGFloat = step > 0 ? offsetFromCenter / step : 0
    let distance: CGFloat = min(abs(position), 4)
    let near: CGFloat = min(distance, 1)
    let far: CGFloat = max(0, min(distance - 1, 1))
    let scale: CGFloat = 1 - 0.22 * near - 0.1 * far
    let turn: CGFloat = max(-1, min(1, position))
    let degrees: Double = reduceMotion ? 0 : Double(turn) * -46
    let opacity: Double = distance <= 2 ? 1 : max(0, Double(3 - distance))
    return content
        .scaleEffect(scale)
        .rotation3DEffect(.degrees(degrees), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
        .opacity(opacity)
}

/// 歌词卡片离开正中时稍微缩小、变淡，滑动时有轮转的感觉。
func scrapeLyricsCarouselEffect(
    _ content: EmptyVisualEffect,
    offsetFromCenter: CGFloat,
    step: CGFloat
) -> some VisualEffect {
    let distance: CGFloat = step > 0 ? min(abs(offsetFromCenter) / step, 1) : 0
    return content.scaleEffect(1 - 0.06 * distance).opacity(1 - 0.35 * Double(distance))
}
#endif
