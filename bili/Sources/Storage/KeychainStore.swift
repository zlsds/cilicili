import Foundation
import CoreFoundation
import Security

@MainActor struct KeychainOperations {
    let update: @MainActor ([String: Any], [String: Any]) -> OSStatus
    let add: @MainActor ([String: Any]) -> OSStatus
    let read: @MainActor ([String: Any]) -> (OSStatus, Data?)
    let delete: @MainActor ([String: Any]) -> OSStatus
    static var system: Self {
        Self(
            update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
            add: { SecItemAdd($0 as CFDictionary, nil) },
            read: { query in
                var item: CFTypeRef?
                return (SecItemCopyMatching(query as CFDictionary, &item), item as? Data)
            },
            delete: { SecItemDelete($0 as CFDictionary) })
    }
}

@MainActor final class KeychainStore {
    private let service: String
    private let defaults: UserDefaults?
    private let allowsLegacyDefaultsMigration: Bool
    let isMacLoginKeychainBackend: Bool
    let requiresStrictDeleteVerification: Bool
    private let operations: KeychainOperations
    private(set) var failureCount = 0
    private(set) var lastFailure: KeychainError?
    init(
        service: String = "JKBili.Session",
        defaults: UserDefaults = .standard,
        operations: KeychainOperations? = nil
    ) {
        self.service = service
        self.defaults = defaults
        self.allowsLegacyDefaultsMigration = true
        self.isMacLoginKeychainBackend = false
        self.requiresStrictDeleteVerification = false
        self.operations = operations ?? .system
    }
    private init(
        macLoginService service: String,
        operations: KeychainOperations,
        requiresStrictDeleteVerification: Bool = true
    ) {
        self.service = service
        self.defaults = nil
        self.allowsLegacyDefaultsMigration = false
        self.isMacLoginKeychainBackend = true
        self.requiresStrictDeleteVerification = requiresStrictDeleteVerification
        self.operations = operations
    }
    func save(_ value: String, for key: String) throws {
        var attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        if !isMacLoginKeychainBackend {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        let q = query(for: key)
        let status = operations.update(q, attributes)
        if status == errSecItemNotFound {
            let addStatus = operations.add(q.merging(attributes) { _, new in new })
            guard addStatus == errSecSuccess else { throw failure(addStatus) }
        } else if status != errSecSuccess { throw failure(status) }
        removeLegacyFallbackIfPresent(for: key)
    }
    func read(_ key: String) throws -> String? {
        var q = query(for: key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = operations.read(q)
        if status == errSecItemNotFound {
            guard allowsLegacyDefaultsMigration, let defaults,
                  let legacy = defaults.string(forKey: fallbackKey(key)) else { return nil }
            try save(legacy, for: key)
            return legacy
        }
        guard status == errSecSuccess else { throw failure(status) }
        guard let data, let value = String(data: data, encoding: .utf8) else {
            failureCount += 1
            lastFailure = .invalidData
            throw KeychainError.invalidData
        }
        removeLegacyFallbackIfPresent(for: key)
        return value
    }
    func delete(_ key: String) throws {
        let status = operations.delete(query(for: key))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
        removeLegacyFallbackIfPresent(for: key)
    }
    private func removeLegacyFallbackIfPresent(for key: String) {
        guard allowsLegacyDefaultsMigration, let defaults else { return }
        let fbKey = fallbackKey(key)
        if defaults.object(forKey: fbKey) != nil {
            defaults.removeObject(forKey: fbKey)
        }
    }
    private func query(for key: String) -> [String: Any] {
        var result:[String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:key]
#if os(macOS)
        if isMacLoginKeychainBackend {
            result[kSecUseDataProtectionKeychain as String] = false
            result[kSecAttrSynchronizable as String] = false
        } else {
            result[kSecUseDataProtectionKeychain as String] = true
        }
#endif
        return result
    }
    private func fallbackKey(_ key: String) -> String { "\(service).Fallback.\(key)" }
    private func failure(_ status: OSStatus) -> KeychainError {
        let error = KeychainError.unhandled(status)
        failureCount += 1
        lastFailure = error
        return error
    }
#if os(macOS)
    /// Dedicated macOS file-based (login) Keychain backend per Apple TN3137 / TN3125.
    /// Scoped strictly to the current user's default login Keychain (`kSecUseKeychain` on add,
    /// `kSecMatchSearchList` on read/update/delete), non-syncable, zero `UserDefaults` / `.Fallback`
    /// access, zero Data Protection stripping or failure fallback.
    /// Uses `SecItemCopyMatching(kSecReturnRef)` + `SecKeychainItemDelete` for delete to avoid
    /// macOS `SecItemDelete` `-25244` across rebuilds while keeping default self-only ACLs.
    static func inMemoryOnly(service: String = "cc.bili.desktop.FixtureInMemory.v1") -> KeychainStore {
        var memory: [String: Data] = [:]
        func slot(_ query: [String: Any]) -> String {
            let svc = (query[kSecAttrService as String] as? String) ?? service
            let acct = (query[kSecAttrAccount as String] as? String) ?? ""
            return "\(svc)|\(acct)"
        }
        return KeychainStore(
            macLoginService: service,
            operations: KeychainOperations(
                update: { query, attrs in
                    let key = slot(query)
                    guard memory[key] != nil else { return errSecItemNotFound }
                    if let data = attrs[kSecValueData as String] as? Data { memory[key] = data }
                    return errSecSuccess
                },
                add: { query in
                    let key = slot(query)
                    if let data = query[kSecValueData as String] as? Data { memory[key] = data }
                    return errSecSuccess
                },
                read: { query in
                    let key = slot(query)
                    guard let data = memory[key] else { return (errSecItemNotFound, nil) }
                    return (errSecSuccess, data)
                },
                delete: { query in
                    let key = slot(query)
                    return memory.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
                }
            ),
            requiresStrictDeleteVerification: false
        )
    }

    static func macLoginKeychain(service: String = "cc.bili.desktop.LocalSession.v1") -> KeychainStore {
        let loginKeychain: () -> (SecKeychain?, OSStatus) = {
            var kc: SecKeychain?
            let status = SecKeychainCopyDefault(&kc)
            guard status == errSecSuccess, let kc else { return (nil, status) }
            return (kc, errSecSuccess)
        }
        let scopedForLookup: ([String: Any]) -> ([String: Any]?, OSStatus) = { base in
            let (kc, status) = loginKeychain()
            guard let kc else { return (nil, status) }
            var q = base
            q[kSecMatchSearchList as String] = [kc] as CFArray
            return (q, errSecSuccess)
        }
        return KeychainStore(
            macLoginService: service,
            operations: KeychainOperations(
                update: { q, attrs in
                    let (scoped, status) = scopedForLookup(q)
                    guard let scoped else { return status }
                    return SecItemUpdate(scoped as CFDictionary, attrs as CFDictionary)
                },
                add: { q in
                    let (kc, status) = loginKeychain()
                    guard let kc else { return status }
                    var addQuery = q
                    addQuery[kSecUseKeychain as String] = kc
                    return SecItemAdd(addQuery as CFDictionary, nil)
                },
                read: { q in
                    let (scoped, status) = scopedForLookup(q)
                    guard let scoped else { return (status, nil) }
                    var item: CFTypeRef?
                    return (SecItemCopyMatching(scoped as CFDictionary, &item), item as? Data)
                },
                delete: { q in
                    let (scopedBase, status) = scopedForLookup(q)
                    guard var scoped = scopedBase else { return status }
                    scoped[kSecReturnRef as String] = true
                    scoped[kSecMatchLimit as String] = kSecMatchLimitOne
                    var ref: CFTypeRef?
                    let findStatus = SecItemCopyMatching(scoped as CFDictionary, &ref)
                    if findStatus == errSecItemNotFound { return errSecSuccess }
                    guard findStatus == errSecSuccess, let ref else { return findStatus }
                    return SecKeychainItemDelete(ref as! SecKeychainItem)
                }
            )
        )
    }
    #if DEBUG
    static func macLoginKeychainFixture(service: String, operations: KeychainOperations) -> KeychainStore {
        KeychainStore(macLoginService: service, operations: operations, requiresStrictDeleteVerification: true)
    }
    #endif
#endif
    #if DEBUG
        static func inMemory(service: String) -> KeychainStore {
            let memory = MemoryStorage()
            return KeychainStore(
                service: service, operations: KeychainOperations(
                    update: { q, attrs in
                        let key = q[kSecAttrAccount as String] as! String
                        guard memory.values[key] != nil else { return errSecItemNotFound }
                        memory.values[key] = attrs[kSecValueData as String] as? Data
                        return errSecSuccess
                    },
                    add: { q in
                        memory.values[q[kSecAttrAccount as String] as! String] = q[kSecValueData as String] as? Data
                        return errSecSuccess
                    },
                    read: { q in
                        guard let data = memory.values[q[kSecAttrAccount as String] as! String] else {
                            return (errSecItemNotFound, nil)
                        }
                        return (errSecSuccess, data)
                    },
                    delete: { q in
                        memory.values[q[kSecAttrAccount as String] as! String] = nil
                        return errSecSuccess
                    }))
        }
        private final class MemoryStorage { var values: [String: Data] = [:] }
    #endif
}

enum KeychainError: LocalizedError {
    case unhandled(OSStatus), invalidData, recoveryRequired
    var errorDescription: String? {
        switch self {
        case .unhandled(let status):
            switch status {
            case errSecMissingEntitlement:
                "这个版本暂时无法读取已保存的登录状态。请从原安装渠道更新应用，再重试。"
            case errSecInteractionNotAllowed:
                "设备处于锁定状态，暂时无法读取已保存的登录状态。请解锁设备后重试。"
            default:
                "暂时无法读取已保存的登录状态，请重试。"
            }
        case .invalidData: "本地保存的登录状态无法读取，请重试或重新登录。"
        case .recoveryRequired: "请先在“我的”页面重试读取账号，再修改登录状态。"
        }
    }
}
