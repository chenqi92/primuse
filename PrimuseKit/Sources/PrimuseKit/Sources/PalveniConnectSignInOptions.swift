import Foundation

/// Palveni Connect 没登录时,登录表单给哪几种方式、哪一种在前、用户名和密码要不要先收起来,下面写哪句说明。
///
/// 几种方式任选一种,用哪一种都能直接登录(换一种登录会顶掉之前的会话),不是先后几步:
/// - Palveni 账号:palveni.com 的账号(可以用 Apple、Google、GitHub 登录网站),各个 App 通用。只有默认控制端
///   认网站签的票据;要开网页登录窗口,Apple TV 上没有,所以电视不给这个选项。
/// - Primuse AI:Primuse 里的快捷方式。也只有默认控制端认;这台设备还要能用内置 AI。有 Palveni 账号时排在它后面。
/// - 用户名和密码:哪个控制端都认,但账号由控制端的运营方建(默认控制端不开放注册),
///   所以有一键登录的方式时收在下面,点开才显示。
public struct PalveniConnectSignInOptions: Equatable, Sendable {
    public enum Method: Equatable, Sendable {
        case palveniAccount
        case primuseAI
        case password
    }

    /// 这台设备能不能用 Primuse AI 登录。
    public enum PrimuseAIAccess: Equatable, Sendable {
        case usable
        /// 内置 AI 没打开或还没同意:去「智能功能」里打开就能用。
        case needsBuiltInAI
        /// 这台设备或所在地区用不了内置 AI。
        case unavailable

        /// - Parameters:
        ///   - canSignIn: 内置 AI 开着、同意过、设备和地区都能用(`PalveniConnectService.canSignInWithPrimuseAI`)。
        ///   - builtInAI: 内置 AI 的开关与同意状态,用来说明为什么不能用。
        public init(canSignIn: Bool, builtInAI: BuiltInAIQuotaAccess) {
            if canSignIn {
                self = .usable
            } else {
                switch builtInAI {
                case .disabled, .needsConsent: self = .needsBuiltInAI
                // 开着也同意了还不能用,是地区不给。
                case .unsupported, .ready: self = .unavailable
                }
            }
        }
    }

    /// 表单下面那句说明。
    public enum Note: Equatable, Sendable {
        /// 用 Palveni 账号登录:palveni.com 的账号,第一次登录时自动建好 Palveni Connect 账号。
        case palveniAccount
        /// 用 Primuse AI 登录这一步就够了,不用另外的账号。
        case primuseAIIsEnough
        /// 默认控制端,内置 AI 没打开:说明打开后就能用 Primuse AI 登录。
        case primuseAINeedsBuiltInAI
        /// 默认控制端,这台设备或所在地区用不了 Primuse AI 登录。
        case primuseAIUnavailable
        /// 自建控制端:账号由它的运营方建。
        case accountsFromOperator

        public var localizationKey: String {
            switch self {
            case .palveniAccount: "palveni_connect_sign_in_palveni_footer"
            case .primuseAIIsEnough: "palveni_connect_sign_in_primuse_ai_footer"
            case .primuseAINeedsBuiltInAI: "palveni_connect_sign_in_primuse_ai_needs_ai"
            case .primuseAIUnavailable: "palveni_connect_sign_in_primuse_ai_unavailable"
            case .accountsFromOperator: "palveni_connect_sign_in_operator_footer"
            }
        }
    }

    /// 给出的方式,主要的在前;至少有用户名和密码。
    public let methods: [Method]
    /// 用户名和密码先收起来,点一下才展开。
    public let collapsesPassword: Bool
    public let note: Note

    /// - Parameter offersPalveniAccount: 这个平台能开网页登录窗口(iPhone、iPad、Mac 能,Apple TV 不能)。
    public init(isDefaultServer: Bool, primuseAI: PrimuseAIAccess, offersPalveniAccount: Bool) {
        guard isDefaultServer else {
            self.init(methods: [.password], collapsesPassword: false, note: .accountsFromOperator)
            return
        }
        if offersPalveniAccount {
            // Palveni 账号是各个 App 通用的主入口;Primuse AI 能用时作为快捷方式排在它下面。
            let methods: [Method] = primuseAI == .usable ? [.palveniAccount, .primuseAI, .password] : [.palveniAccount, .password]
            self.init(methods: methods, collapsesPassword: true, note: .palveniAccount)
            return
        }
        switch primuseAI {
        case .usable:
            self.init(methods: [.primuseAI, .password], collapsesPassword: true, note: .primuseAIIsEnough)
        case .needsBuiltInAI:
            self.init(methods: [.password], collapsesPassword: false, note: .primuseAINeedsBuiltInAI)
        case .unavailable:
            self.init(methods: [.password], collapsesPassword: false, note: .primuseAIUnavailable)
        }
    }

    private init(methods: [Method], collapsesPassword: Bool, note: Note) {
        self.methods = methods
        self.collapsesPassword = collapsesPassword
        self.note = note
    }

    public var primary: Method { methods.first ?? .password }
    public var offersPalveniAccount: Bool { methods.contains(.palveniAccount) }
    public var offersPrimuseAI: Bool { methods.contains(.primuseAI) }
    /// 有不用输账号密码的一键登录方式(Palveni 账号或 Primuse AI)。
    public var offersOneTapSignIn: Bool { methods.contains { $0 != .password } }

    /// 现在用的控制端就是 App 带的默认控制端(自己填了同一个地址也算)。没带默认值、没配置时都不算。
    public static func isDefaultServer(_ controlURL: String?, bundled: String?) -> Bool {
        guard let controlURL, let bundled else { return false }
        return PalveniConnectServerAddress.isSameServer(controlURL, bundled)
    }
}
