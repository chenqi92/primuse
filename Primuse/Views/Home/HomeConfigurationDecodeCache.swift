import PrimuseKit

/// 首页每次重画都要读好几遍的几份设置（筛选条、各区块排布、区块顺序），按存档字符串记住上一次解出来的结果。
///
/// 它们存在 `@AppStorage` 里是一段 JSON；首页一次重画要读十几次（每块区块问一次排布，筛选条算一次显隐），
/// 原来每次都重新解。字符串没变就给上次那一份，变了才重解；结果与直接解完全一样。各只记一份，主线程上用。
@MainActor
enum HomeConfigurationDecodeCache {
    private static var lastScheme: (raw: String, value: HomeFreeformScheme?)?
    private static var lastFilterBar: (raw: String, value: HomeFilterBarConfiguration)?
    private static var lastSectionLayout: (raw: String, value: HomeSectionLayoutConfiguration)?
    private static var lastSectionOrder: (raw: String, value: [HomeSectionKind])?

    static func activeScheme(_ raw: String) -> HomeFreeformScheme? {
        if let last = lastScheme, last.raw == raw { return last.value }
        let scheme = HomeFreeformWorkspace.decode(raw).activeFreeformScheme
        lastScheme = (raw, scheme)
        return scheme
    }

    static func filterBar(_ raw: String) -> HomeFilterBarConfiguration {
        if let last = lastFilterBar, last.raw == raw { return last.value }
        let value = HomeFilterBarConfiguration.decode(raw)
        lastFilterBar = (raw, value)
        return value
    }

    static func sectionLayout(_ raw: String) -> HomeSectionLayoutConfiguration {
        if let last = lastSectionLayout, last.raw == raw { return last.value }
        let value = HomeSectionLayoutConfiguration.decode(raw)
        lastSectionLayout = (raw, value)
        return value
    }

    static func sectionOrder(_ raw: String) -> [HomeSectionKind] {
        if let last = lastSectionOrder, last.raw == raw { return last.value }
        let value = HomeSectionConfiguration.decode(raw)
        lastSectionOrder = (raw, value)
        return value
    }
}
