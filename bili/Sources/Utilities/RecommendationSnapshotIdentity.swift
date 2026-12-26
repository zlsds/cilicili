// SessionStore identities without a verified MID must not become cross-login disk keys.
nonisolated enum RecommendationSnapshotIdentity {
    static func mayPersist(guestModeEnabled: Bool, key: String) -> Bool {
        if guestModeEnabled { return key.hasPrefix("guest-") && key.count > "guest-".count }
        if key.hasPrefix("anon-") { return key.count > "anon-".count }
        guard key.hasPrefix("mid-"), let separator = key.firstIndex(of: "|"),
            let mid = Int(key[key.index(key.startIndex, offsetBy: 4)..<separator]), mid > 0
        else { return false }
        return key[separator...].hasPrefix("|login-") && key[separator...].count > "|login-".count
    }
}
