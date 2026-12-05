import Foundation

/// Palveni Connect 没登录时,登录表单给哪几种方式、哪一种在前、用户名和密码要不要先收起来,下面写哪句说明。
///
/// - 一键开启远程访问(`primuseAI`):给用户看的就是「开启远程访问」。账号属于这个 App、跟着用户的 Apple 账户
///   (iPhone、iPad、Mac、Apple TV 上是同一个),登录票据由 Primuse 的服务签。只有默认控制端认这种票据;
///   和内置 AI 开没开、同没同意、所在地区给不给用无关,只要用户点过它自己的同意(`RemoteAccessConsent`)。
/// - 用户名和密码:哪个控制端都认,但账号由控制端的运营方建(默认控制端不开放注册)。默认控制端上它只是留给
///   运营方建好的老账号的一个小入口,收在下面点开才显示;自建控制端上只有它。
public struct PalveniConnectSignInOptions: Equatable, Sendable {
    public enum Method: Equatable, Sendable {
        /// 一键开启远程访问(primuse-ai 签的票据)。
        case primuseAI
        case password
    }

    /// 这个版本的 App 能不能一键开启。
    public enum PrimuseAIAccess: Equatable, Sendable {
        case usable
        /// 这个版本的 App 上次一键开启时拿不出被认可的 App Store 购买凭证(从 Xcode 装的开发版、不认的测试版),
        /// 同一个版本再试也一样:按钮还在,但先说明。
        case missingStoreReceipt

        /// - Parameter storeReceiptMissing: 这个版本上次因为购买凭证失败过(`storeReceiptMissing(recordedBuild:currentBuild:)`)。
        public init(storeReceiptMissing: Bool) {
            self = storeReceiptMissing ? .missingStoreReceipt : .usable
        }

        /// 记下的「这个版本拿不出购买凭证」是不是说的就是现在这个版本:换了版本(装了 App Store 或
        /// TestFlight 的包)就不再算。版本号写成「短版本(构建号)」。
        public static func storeReceiptMissing(recordedBuild: String?, currentBuild: String) -> Bool {
            guard let recordedBuild, !recordedBuild.isEmpty, !currentBuild.isEmpty else { return false }
            return recordedBuild == currentBuild
        }
    }

    /// 「开启远程访问」按钮旁边的说明。
    public enum PrimuseAICaveat: Equatable, Sendable {
        /// 这个版本上次因为没有被认可的 App Store 购买凭证没开成。
        case missingStoreReceipt

        public var localizationKey: String { "palveni_connect_sign_in_primuse_ai_missing_receipt" }
    }

    /// 表单下面那句说明。
    public enum Note: Equatable, Sendable {
        /// 默认控制端:一步开启,不用另外注册,账号跟着 Apple 账户。
        case remoteAccess
        /// 自建控制端:账号由它的运营方建。
        case accountsFromOperator

        public var localizationKey: String {
            switch self {
            case .remoteAccess: "palveni_connect_sign_in_remote_access_footer"
            case .accountsFromOperator: "palveni_connect_sign_in_operator_footer"
            }
        }
    }

    /// 给出的方式,主要的在前;至少有用户名和密码。
    public let methods: [Method]
    /// 用户名和密码先收起来,点一下才展开。
    public let collapsesPassword: Bool
    public let note: Note
    /// 「开启远程访问」按钮旁边要说明的事;没有时为 nil。
    public let primuseAICaveat: PrimuseAICaveat?

    public init(isDefaultServer: Bool, primuseAI: PrimuseAIAccess) {
        guard isDefaultServer else {
            self.init(methods: [.password], collapsesPassword: false, note: .accountsFromOperator)
            return
        }
        // 拿不出购买凭证的版本也照样把一键开启放在前面:这种版本只是开发和测试用的,账号密码仍旧收着。
        self.init(
            methods: [.primuseAI, .password],
            collapsesPassword: true,
            note: .remoteAccess,
            primuseAICaveat: primuseAI == .missingStoreReceipt ? .missingStoreReceipt : nil
        )
    }

    private init(methods: [Method], collapsesPassword: Bool, note: Note, primuseAICaveat: PrimuseAICaveat? = nil) {
        self.methods = methods
        self.collapsesPassword = collapsesPassword
        self.note = note
        self.primuseAICaveat = primuseAICaveat
    }

    public var primary: Method { methods.first ?? .password }
    public var offersPrimuseAI: Bool { methods.contains(.primuseAI) }
    /// 有不用输账号密码的一键方式。
    public var offersOneTapSignIn: Bool { methods.contains { $0 != .password } }

    /// 现在用的控制端就是 App 带的默认控制端(自己填了同一个地址也算)。没带默认值、没配置时都不算。
    public static func isDefaultServer(_ controlURL: String?, bundled: String?) -> Bool {
        guard let controlURL, let bundled else { return false }
        return PalveniConnectServerAddress.isSameServer(controlURL, bundled)
    }
}

extension PalveniConnectSignInOptions {
    /// 一键开启远程访问之前的同意。第一次点「开启远程访问」(或撤回之后再点)时先弹同意页:建账号要把这台设备的
    /// 标识和这个 App 的 App Store 下载记录发给 Primuse 的服务和 Palveni Connect 服务器,用来把账号关联到
    /// 用户的 Apple 账户。和内置 AI 的同意分开存、分开撤回;撤回只是不再一键开启,不会让已登录的设备退出。
    public enum RemoteAccessConsent {
        /// 本机 UserDefaults 里的键,跟着 iCloud 键值同步(和内置 AI 的同意一样,一个账号的设备一起生效)。
        public static let storageKey = "palveniConnect.remoteAccessConsent.v1"
        /// 同意页说明的内容有实质变化(多发了一类数据、换了用途)时加一,所有人重新确认一次。
        public static let currentVersion = 1

        /// 同意页上的几条,顺序就是显示的顺序:发什么、做什么用、音乐走哪里、怎么删。
        public static let points: [Point] = [
            Point(
                id: "sent",
                systemImage: "paperplane",
                titleKey: "palveni_connect_consent_sent_title",
                detailKey: "palveni_connect_consent_sent_detail"
            ),
            Point(
                id: "purpose",
                systemImage: "person.badge.key",
                titleKey: "palveni_connect_consent_purpose_title",
                detailKey: "palveni_connect_consent_purpose_detail"
            ),
            Point(
                id: "audio",
                systemImage: "house",
                titleKey: "palveni_connect_consent_audio_title",
                detailKey: "palveni_connect_consent_audio_detail"
            ),
            Point(
                id: "delete",
                systemImage: "trash",
                titleKey: "palveni_connect_consent_delete_title",
                detailKey: "palveni_connect_consent_delete_detail"
            ),
        ]

        /// 同意页上的一条:标题和说明是 App 的 Localizable.strings 里的键。
        public struct Point: Equatable, Sendable, Identifiable {
            public let id: String
            public let systemImage: String
            public let titleKey: String
            public let detailKey: String
        }

        /// 记下的版本算不算同意了当前这一版。没同意过、撤回了是 0;别的设备装了更新的 App 记下更高的版本也算。
        public static func isGiven(storedVersion: Int) -> Bool {
            storedVersion >= currentVersion
        }
    }
}
