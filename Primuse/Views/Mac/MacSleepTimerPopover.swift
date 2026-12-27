#if os(macOS)
import SwiftUI
import PrimuseKit

/// 睡眠定时面板。选项按正在播的空间给 (`SleepTimerOptionPolicy`): 音乐是分钟数
/// + 本曲结束; 电台只有分钟数 (直播流没有「结束」); 有声是分钟数 + 本章 /
/// 选章 / 本集 / 整本结束。底栏的月亮键和「更多」菜单打开的是同一个面板。
struct MacSleepTimerPopover: View {
    static let customMinutesStorageKey = "primuse.sleepTimer.customMinutes"

    var onClose: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @AppStorage(MacSleepTimerPopover.customMinutesStorageKey) private var customMinutes = 30
    @AppStorage(SleepTimerSchedulePolicy.finishesTrackPreferenceKey) private var finishesTrack = false
    /// 和 iPhone / iPad 的定时面板同一个键:上次选的「到几点停」。
    @AppStorage("primuse.sleepTimer.clockMinuteOfDay") private var clockMinuteOfDay = 23 * 60
    /// 环境音那一行快捷定时记下的选择(右栏那一行读同一份);在这里关掉定时记成不限时。
    @AppStorage(AmbientQuickTimerRow.storageKey) private var ambientQuickTimerMinutes = 0
    @State private var showsChapterPicker = false

    private var space: ListeningSpace {
        // 底栏的空间分不出环境音(按音乐算),定时这里要分开:环境音没有「播完这首」。
        if player.currentItemIsAmbient { return .ambient }
        return MacListeningSpaceStyle.playingSpace(of: player) ?? .music
    }

    private var options: [SleepTimerOption] {
        SleepTimerOptionPolicy.options(for: space, hasChapters: player.hasChapters)
    }

    private var presets: [Int] {
        options.compactMap { option in
            if case .minutes(let minutes) = option { return minutes }
            return nil
        }
    }

    private var effectiveCustomMinutes: Int {
        max(1, customMinutes)
    }

    private var customMinutesSliderBinding: Binding<Double> {
        Binding(
            snapshot: Double(min(max(customMinutes, 5), 120)),
            set: { customMinutes = Int($0.rounded()) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsChapterPicker, !player.sleepChapterChoices.isEmpty {
                chapterPickerView
            } else {
                mainTimerView
            }
            footer
        }
        .frame(width: 280)
        .onChange(of: player.sleepChapterChoices.isEmpty) { _, isEmpty in
            if isEmpty {
                showsChapterPicker = false
            }
        }
    }

    @ViewBuilder
    private var mainTimerView: some View {
        header

        if space == .ambient {
            // 环境音:与右栏、环境音页那一行快捷定时同一套,含「不限时」,亮的是同一颗。
            AmbientQuickTimerRow(onChoose: onClose)
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 12)
        } else {
            presetsGrid
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 12)
        }

        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                endOptionRow(option)
            }

            if !player.sleepChapterChoices.isEmpty {
                chooseChapterRow
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(Lz("Custom (minutes)"))
                        .font(.system(size: 11))
                        .foregroundStyle(PMColor.textFaint)
                    Spacer()
                    Text("\(effectiveCustomMinutes)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PMColor.textMuted)
                }
                Slider(value: customMinutesSliderBinding, in: 5...120, step: 5)
                    .tint(PMColor.brand)
                    .accessibilityLabel(Text(Lz("Custom (minutes)")))
                    .accessibilityValue(Text(verbatim: "\(effectiveCustomMinutes)"))
                Button {
                    player.scheduleSleep(minutes: effectiveCustomMinutes)
                    onClose()
                } label: {
                    Text(Lz("Set Custom Timer"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(PMColor.brand, in: .rect(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }

            clockRow

            if space == .music, !player.isLiveRadio {
                Toggle(isOn: $finishesTrack) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("sleep_timer_finish_track")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(PMColor.text)
                        Text("sleep_timer_finish_track_footer")
                            .font(.system(size: 10.5))
                            .foregroundStyle(PMColor.textFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var presetsGrid: some View {
        if player.sleepTimerEndDate != nil {
            TimelineView(.everyMinute) { context in
                presetsGridContent(selected: selectedPreset(at: context.date))
            }
        } else {
            presetsGridContent(selected: nil)
        }
    }

    private func presetsGridContent(selected: Int?) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            ForEach(presets, id: \.self) { minutes in
                presetButton(minutes, selected: selected == minutes)
            }
        }
    }

    private var chooseChapterRow: some View {
        let selected = player.selectedChapterSleep
        return Button {
            showsChapterPicker = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "list.number")
                    .font(.system(size: 10))
                Text(
                    verbatim: selected.map {
                        String(format: String(localized: "sleep_after_selected_chapter_format"), $0.chapter.title)
                    } ?? String(localized: "sleep_choose_chapter")
                )
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                Spacer(minLength: 4)
                if selected != nil {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(PMColor.brand)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PMColor.textFaint)
            }
            .foregroundStyle(PMColor.text)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(PMColor.glassBtn, in: .rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var chapterPickerView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    showsChapterPicker = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("back")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(PMColor.brand)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 6)
                Text("sleep_choose_chapter")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(player.sleepChapterChoices) { chapter in
                        let isSelected = chapter.id == player.selectedChapterSleep?.chapter.id
                        let isEnabled = player.canScheduleSleep(after: chapter)
                        Button {
                            if player.scheduleSleep(after: chapter) {
                                onClose()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: chapter.title)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isEnabled ? PMColor.text : PMColor.textFaint)
                                        .lineLimit(2)
                                    if chapter.songID != player.currentSong?.id,
                                       let song = player.library?.song(id: chapter.songID),
                                       song.title != chapter.title {
                                        Text(verbatim: song.title)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(PMColor.textMuted)
                                            .lineLimit(1)
                                    }
                                    if let end = chapter.endTime {
                                        Text(verbatim: ChapterTimeFormatter.string(from: end))
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(PMColor.textFaint)
                                    }
                                }
                                Spacer(minLength: 4)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(PMColor.brand)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .pmRowBackground(selected: isSelected, cornerRadius: 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!isEnabled)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
            .frame(maxHeight: 280)
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var clockTime: Binding<Date> {
        Binding(
            snapshot: Calendar.current.startOfDay(for: Date()).addingTimeInterval(TimeInterval(clockMinuteOfDay * 60)),
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                clockMinuteOfDay = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
        )
    }

    private func clockEndDate(now: Date) -> Date {
        SleepTimerSchedulePolicy.nextOccurrence(hour: clockMinuteOfDay / 60, minute: clockMinuteOfDay % 60, after: now)
    }

    /// 「到几点停」:比现在早的时刻算明天,旁边写清是今天还是明天。
    private var clockRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("sleep_timer_custom_mode_clock")
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textFaint)
            HStack(spacing: 8) {
                DatePicker(selection: clockTime, displayedComponents: .hourAndMinute) {
                    Text("sleep_timer_custom_mode_clock")
                }
                .datePickerStyle(.field)
                .labelsHidden()
                .fixedSize()
                TimelineView(.everyMinute) { context in
                    Text(verbatim: SleepTimerStatusText.stopTime(clockEndDate(now: context.date), now: context.date))
                        .font(.system(size: 11))
                        .foregroundStyle(PMColor.textMuted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 4)
                Button {
                    player.scheduleSleep(until: clockEndDate(now: Date()))
                    onClose()
                } label: {
                    Text("sleep_timer_start")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(PMColor.brand, in: .rect(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 「……结束后停止」这几行。分钟数在上面的网格里, 这里不出现。
    @ViewBuilder
    private func endOptionRow(_ option: SleepTimerOption) -> some View {
        switch option {
        case .minutes:
            EmptyView()
        case .endOfTrack:
            endRow(
                title: space.playbackFamily == .spokenWord
                    ? String(localized: "sleep_at_item_end")
                    : String(localized: "sleep_at_track_end"),
                symbol: "play.fill",
                isSelected: player.sleepStopAfterSongID != nil && player.selectedChapterSleep == nil
            ) {
                player.scheduleSleepAtTrackEnd()
            }
        case .endOfChapter:
            endRow(
                title: String(localized: "sleep_at_chapter_end"),
                symbol: "list.bullet.indent",
                isSelected: player.sleepStopAfterChapter != nil
            ) {
                player.scheduleSleepAtChapterEnd()
            }
            .disabled(player.currentChapterIndex == nil)
        case .endOfBook:
            endRow(
                title: String(localized: "sleep_at_book_end"),
                symbol: "book.closed",
                isSelected: player.sleepStopAfterBook != nil
            ) {
                player.scheduleSleepAtBookEnd()
            }
        }
    }

    private func endRow(
        title: String,
        symbol: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            onClose()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 10))
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .foregroundStyle(PMColor.text)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(PMColor.glassBtn, in: .rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(Lz("Sleep Timer"))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(PMColor.text)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private func presetButton(_ minutes: Int, selected: Bool) -> some View {
        Button {
            player.scheduleSleep(minutes: minutes)
            onClose()
        } label: {
            Text("\(minutes) \(String(localized: "minutes"))")
                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : PMColor.text)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(selected ? PMColor.brand : PMColor.glassBtn, in: .rect(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(selected ? .clear : PMColor.cardBorder, lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        // 带 value:这个面板每秒会被倒计时刷新一次,不带触发值的 .animation 会每秒开一次事务。
        .pmAnimation(.hover, value: selected)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            footerStatusText
            if player.isSleepTimerActive {
                footerActions
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    @ViewBuilder
    private var footerStatusText: some View {
        if player.sleepTimerEndDate != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                statusLabel(Self.statusText(for: player, now: context.date))
            }
        } else {
            statusLabel(Self.statusText(for: player, now: Date()))
        }
    }

    private func statusLabel(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(player.isSleepTimerActive ? PMColor.brand : PMColor.textFaint)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
    }

    private var footerActions: some View {
        HStack(spacing: 6) {
            if player.sleepTimerEndDate != nil {
                // 倒数中:往后推几分钟,不用重新选。
                ForEach(SleepTimerSchedulePolicy.extensionMinutes, id: \.self) { minutes in
                    Button {
                        player.extendSleep(minutes: minutes)
                    } label: {
                        Text(verbatim: String(format: String(localized: "sleep_timer_extend_format"), minutes))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(PMColor.text)
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(PMColor.glassBtn, in: .rect(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 4)
            Button {
                player.cancelSleep()
                if space == .ambient {
                    ambientQuickTimerMinutes = AmbientQuickTimerSelection.unlimitedMinutes
                }
                onClose()
            } label: {
                Text("cancel_timer")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PMColor.bad)
                    .frame(height: 24)
            }
            .buttonStyle(.plain)
        }
    }

    private func selectedPreset(at now: Date) -> Int? {
        guard let end = player.sleepTimerEndDate else { return nil }
        let minutes = round(end.timeIntervalSince(now) / 60.0).finiteInt()
        return presets.min(by: { abs($0 - minutes) < abs($1 - minutes) })
            .flatMap { abs($0 - minutes) <= 1 ? $0 : nil }
    }

    @MainActor
    static func statusText(for player: AudioPlayerService, now: Date = Date()) -> String {
        if let end = player.sleepTimerEndDate {
            let remaining = max(0, end.timeIntervalSince(now).finiteInt())
            return "\(Lz("Remaining")) \(TimeInterval(remaining).formattedDuration) · "
                + SleepTimerStatusText.stopTime(end, now: now)
        }
        if let summary = SleepTimerStatusText.summary(player, now: now) {
            return summary
        }
        return Lz("Not Enabled")
    }
}
#endif
