import SwiftUI

/// 电台这一次听了多久。单独一层:播放时钟只让这一小块重画,不再带着整个电台版面每 0.5 秒重算;
/// 收进休眠时也不读时钟(#322)。
struct LiveRadioElapsedTime: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.playerSurfaceIsAwake) private var surfaceIsAwake
    @State private var clock = PlayerClockSnapshot()

    var body: some View {
        let elapsed = clock.time(of: player, isAwake: surfaceIsAwake)
        if elapsed > 0 {
            Text("·")
            Text(elapsed.formattedDuration)
                .monospacedDigit()
        }
    }
}
