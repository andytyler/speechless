import Foundation

extension UserDefaults {
    /// Preserve the existing preference across upgrades, including an explicit opt-out.
    var automaticPunctuation: Bool {
        get { object(forKey: "automaticPunctuation") as? Bool ?? true }
        set { set(newValue, forKey: "automaticPunctuation") }
    }
}
