import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// 这个源或这个地址所在的源站配置了自定义请求头(渲染器自己拉流时发不出来)。
    static func castNeedsCustomHeaders(sourceID: String, url: URL?) -> Bool {
        let store = SourceCustomHeaderStore.shared
        if !store.registeredHeaderNames(sourceID: sourceID).isEmpty { return true }
        guard let url else { return false }
        return !store.headers(for: url).isEmpty
    }

    /// 走和"这首歌无法投到渲染器"同一条失败路径,文字里不带地址和任何头。
    static func castCannotUseCustomHeadersError(title: String) -> NSError {
        NSError(
            domain: "Primuse.DLNA", code: -11,
            userInfo: [NSLocalizedDescriptionKey: "Source \"\(title)\" needs custom HTTP headers that a DLNA renderer cannot send"]
        )
    }
}
