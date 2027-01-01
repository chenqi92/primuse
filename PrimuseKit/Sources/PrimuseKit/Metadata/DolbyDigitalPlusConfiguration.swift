import Foundation
#if canImport(CoreMedia)
import CoreMedia
#endif

/// MP4 里 E-AC-3 音轨的配置盒子 `dec3`(ETSI TS 102 366 附录 F,全景声标志见 TS 103 420)。
///
/// 杜比全景声的 E-AC-3 和普通的 E-AC-3 用同一个四字码 `ec-3`,只有这个盒子末尾的标志说明里面带着全景声对象。
public enum DolbyDigitalPlusConfiguration {
    /// `payload` 是 `dec3` 盒子头之后的内容。读不全、没有扩展那一段时为 false。
    public static func carriesDolbyAtmos(_ payload: some Sequence<UInt8>) -> Bool {
        let bytes = Array(payload)
        guard bytes.count >= 2 else { return false }
        // data_rate(13 位)、num_ind_sub(3 位,独立子流数减一)。
        let independentSubstreams = Int(bytes[1] & 0x07) + 1
        var cursor = 2
        for _ in 0..<independentSubstreams {
            guard cursor + 3 <= bytes.count else { return false }
            // 第三个字节的第 1–4 位是 num_dep_sub;有从属子流时后面多一个字节的声道位置。
            let dependentSubstreams = (bytes[cursor + 2] >> 1) & 0x0F
            cursor += dependentSubstreams > 0 ? 4 : 3
        }
        // 7 位保留、1 位 flag_ec3_extension_type_a,置位时后面跟着复杂度。
        guard cursor + 2 <= bytes.count else { return false }
        return bytes[cursor] & 0x01 == 1 && bytes[cursor + 1] > 0
    }

    #if canImport(CoreMedia)
    /// AVFoundation 读出来的音轨描述:整个 `dec3` 盒子(连同 8 字节盒子头)原样放在 magic cookie 里,
    /// sample description 的扩展里反而没有它。
    public static func carriesDolbyAtmos(_ description: CMFormatDescription) -> Bool {
        var size = 0
        guard let cookie = CMAudioFormatDescriptionGetMagicCookie(description, sizeOut: &size), size > 8 else { return false }
        let box = UnsafeRawBufferPointer(start: cookie, count: size)
        return box[4..<8].elementsEqual("dec3".utf8) && carriesDolbyAtmos(box.dropFirst(8))
    }
    #endif
}
