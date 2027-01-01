import Foundation

/// 读出来的编码怎么认(带杜比全景声的 E-AC-3 在内)、要不要记到歌上。
public extension ContainerAudioCodecPolicy {
    /// MP4 的 sample entry;E-AC-3 再看配置盒子里有没有全景声标志。
    static func codec(sampleEntry fourCC: String, carriesDolbyAtmos: Bool) -> AudioFormat? {
        let codec = codec(sampleEntry: fourCC)
        return codec == .eac3 && carriesDolbyAtmos ? .eac3Atmos : codec
    }

    /// 媒体服务器给的编码名;Jellyfin、Emby 把全景声写在音轨的 `Profile` 里(「Dolby Digital Plus + Dolby Atmos」),编码名仍是 eac3。
    static func codec(named name: String?, profile: String?) -> AudioFormat? {
        let codec = codec(named: name)
        return codec == .eac3 && profile?.localizedCaseInsensitiveContains("atmos") == true ? .eac3Atmos : codec
    }

    /// 两处都报了编码时用哪个。服务器多半只说得出 E-AC-3,读过文件、认出了全景声的那份不被它盖掉。
    static func preferred(_ incoming: AudioFormat?, over existing: AudioFormat?) -> AudioFormat? {
        guard let incoming else { return existing }
        return incoming == .eac3 && existing == .eac3Atmos ? existing : incoming
    }

    /// 还没读过音轨编码的 M4A/MP4。
    static func isUnread(format: AudioFormat, audioCodec: AudioFormat?) -> Bool {
        format.holdsVariousCodecs && audioCodec == nil
    }

    /// 读出来的编码要不要记到歌上:还没读过的都记;先前只认得出 E-AC-3、这次认出全景声的补记。
    static func improves(_ codec: AudioFormat, on audioCodec: AudioFormat?, format: AudioFormat) -> Bool {
        isUnread(format: format, audioCodec: audioCodec)
            || (format.holdsVariousCodecs && codec == .eac3Atmos && audioCodec == .eac3)
    }
}
