#!/usr/bin/env python3
"""生成 Primuse 自己的通知提示音 `Primuse/Resources/Sounds/PrimuseNotice.wav`。

完全由公式合成,不取自任何现成音效:两个柔和的钟形音先后响起(G5 → C6,相隔 110 毫秒),
每个是基频加一个弱的二倍泛音和一个更弱、衰减更快的非整数倍泛音;4 毫秒升余弦起音、指数衰减,
末尾 30 毫秒淡出,峰值归一到约 -14 dBFS。刻意避开短促的单音。

参数固定、没有随机数:同一个脚本每次生成的文件逐字节相同。只用标准库。

用法:python3 -I scripts/make-notification-sound.py [输出路径]
"""

import math
import struct
import sys
import wave
from pathlib import Path

SAMPLE_RATE = 44_100
DURATION = 0.70
PEAK = 10 ** (-14 / 20)
ATTACK = 0.004
FADE_OUT = 0.030

# (起点秒, 基频 Hz, 衰减时间常数秒, 音量)
NOTES = [
    (0.000, 783.99, 0.16, 0.85),   # G5
    (0.110, 1046.50, 0.24, 1.00),  # C6
]
# (频率倍数, 相对音量, 衰减时间常数的倍数)
PARTIALS = [
    (1.00, 1.00, 1.00),
    (2.00, 0.18, 0.60),
    (2.76, 0.08, 0.33),
]


def envelope(t: float, decay: float) -> float:
    if t < 0:
        return 0.0
    attack = 0.5 - 0.5 * math.cos(math.pi * t / ATTACK) if t < ATTACK else 1.0
    return attack * math.exp(-t / decay)


def sample(t: float) -> float:
    value = 0.0
    for start, frequency, decay, gain in NOTES:
        local = t - start
        if local < 0:
            continue
        for multiple, level, decay_scale in PARTIALS:
            value += gain * level * envelope(local, decay * decay_scale) * math.sin(2 * math.pi * frequency * multiple * local)
    remaining = DURATION - t
    if remaining < FADE_OUT:
        value *= 0.5 - 0.5 * math.cos(math.pi * max(0.0, remaining) / FADE_OUT)
    return value


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    output = Path(sys.argv[1]) if len(sys.argv) > 1 else root / "Primuse/Resources/Sounds/PrimuseNotice.wav"
    count = int(SAMPLE_RATE * DURATION)
    raw = [sample(index / SAMPLE_RATE) for index in range(count)]
    scale = PEAK / max(abs(value) for value in raw)
    frames = b"".join(struct.pack("<h", int(round(value * scale * 32_767))) for value in raw)
    output.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(output), "wb") as file:
        file.setnchannels(1)
        file.setsampwidth(2)
        file.setframerate(SAMPLE_RATE)
        file.writeframes(frames)
    print(f"wrote {output} ({count} samples, {DURATION:.2f} s, peak {20 * math.log10(PEAK):.1f} dBFS)")


if __name__ == "__main__":
    main()
