#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    /// 凭据包到达或变化、源增删之后,让进程内的自定义请求头注册表跟上:
    /// 现存的 Subsonic 系源按最新凭据重新登记(头被手机上删掉就注销),
    /// 已经不存在的源注销,免得它的头留在原来的源站上被别的源用到。
    func refreshCustomHeaderRegistrations() {
        let store = SourceCustomHeaderStore.shared
        let current = sourcesStore.sources.filter { !$0.isDeleted }
        let currentIDs = Set(current.map(\.id))
        for staleID in store.registeredSourceIDs.subtracting(currentIDs) {
            store.unregister(sourceID: staleID)
        }
        for source in current where SourceCustomHeaders.isSupported(for: source.type) {
            _ = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        }
    }
}
#endif
