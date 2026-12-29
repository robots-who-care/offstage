import Foundation
import OffstageEngine

/// The reader script's answer to `offstageReader.matchOption` (ofs-6kw, ofs-pel), read the same way on every route that
/// chooses an option: the SPI route at a ref (`ReaderBridge.select`), the input actor's node path and the script input
/// route (`offstage-script-input.js`), so all of them choose the same option and fail with the same `OptionMismatch`.
enum ReaderOptionMatch {
    /// The option the text names.
    struct Chosen: Equatable {
        /// Its index among the select's options: the option to select, whatever other option shares its value.
        let index: Int
        let value: String
        let match: OptionMatch?
        /// The options selected before the choice, by index, so a multiple select's correction after WebKit's choice can
        /// tell what WebKit added (`ReaderBridge.Script.announce`).
        let selectedBefore: [Int]
    }

    /// The option an `ok` answer names, or nil for an answer of another status.
    static func chosen(from object: [String: Any]) -> Chosen? {
        guard object["status"] as? String == "ok", let index = (object["index"] as? NSNumber)?.intValue,
              let value = object["value"] as? String else { return nil }
        return Chosen(index: index, value: value, match: (object["by"] as? String).flatMap(OptionMatch.init(rawValue:)),
                      selectedBefore: (object["selectedBefore"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue })
    }

    /// What an answer that chose nothing says, for `wanted`: no option matched, the match is disabled, or the text is
    /// ambiguous. Nil for an answer of another status.
    static func mismatch(from object: [String: Any], wanted: String) -> OptionMismatch? {
        let tier = (object["tier"] as? String).flatMap(OptionMismatch.Tier.init(rawValue:)) ?? .value
        let matches = (object["matches"] as? NSNumber)?.intValue ?? 0
        let reason: OptionMismatch.Reason
        switch object["status"] as? String {
        case "no-option": reason = .noMatch
        case "option-disabled": reason = .disabled(tier)
        case "ambiguous": reason = .ambiguous(tier, matches: matches)
        default: return nil
        }
        let listed = (object["options"] as? [Any] ?? []).prefix(OptionMismatch.listLimit).compactMap { entry -> SelectOption? in
            guard let option = entry as? [String: Any] else { return nil }
            return SelectOption(label: option["label"] as? String ?? "", value: option["value"] as? String ?? "",
                                isSelected: option["selected"] as? Bool ?? false, isDisabled: option["disabled"] as? Bool ?? false)
        }
        let poolCount = (object["poolCount"] as? NSNumber)?.intValue ?? listed.count
        let pool: OptionMismatch.Pool
        switch object["pool"] as? String {
        case "containing": pool = .containing(poolCount)
        case "matching": pool = .matching
        default: pool = .all
        }
        return OptionMismatch(wanted: wanted, reason: reason, optionCount: (object["count"] as? NSNumber)?.intValue ?? listed.count,
                              listed: Array(listed), pool: pool)
    }

    /// The chosen option of an answer, or the error it means: `optionMismatch` for an answer that chose nothing,
    /// `scriptFailed` for one of any other shape. The statuses a caller handles first (stale, not a select, a disabled
    /// select) never reach here.
    static func require(_ object: [String: Any], wanted: String) throws(EngineError) -> Chosen {
        if let chosen = chosen(from: object) { return chosen }
        if let miss = mismatch(from: object, wanted: wanted) { throw .optionMismatch(miss) }
        throw .scriptFailed("the reader script's option answer had no status")
    }
}
