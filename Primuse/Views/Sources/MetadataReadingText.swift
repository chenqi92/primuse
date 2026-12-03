import Foundation

enum MetadataReadingText {
    static func string(_ key: String) -> String {
        NSLocalizedString(key, tableName: "MetadataReading", bundle: .main, comment: "")
    }
}
