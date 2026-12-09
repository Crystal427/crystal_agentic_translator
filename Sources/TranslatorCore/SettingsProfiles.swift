import Foundation

/// Portable settings only. A profile's local ID and Keychain entry never travel with this file.
public struct SettingsProfileFile: Codable, Equatable, Sendable {
    public var name: String
    public var settings: AppSettings

    public init(name: String, settings: AppSettings) {
        self.name = name
        self.settings = settings
        self.settings.apiToken = ""
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try container.decode(String.self, forKey: .name),
                  settings: try container.decode(AppSettings.self, forKey: .settings))
    }
}

public struct SettingsProfile: Codable, Equatable, Identifiable, Sendable {
    public static let originalID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    public let id: UUID
    public var file: SettingsProfileFile
    public var name: String { file.name }
    public var credentialScope: UUID? { id == Self.originalID ? nil : id }

    public init(id: UUID = UUID(), file: SettingsProfileFile) {
        self.id = id
        self.file = file
    }
}

public struct SettingsProfiles: Codable, Equatable, Sendable {
    public private(set) var profiles: [SettingsProfile]
    public private(set) var activeID: UUID
    // Initialization and every mutation preserve membership of activeID.
    public var active: SettingsProfile { profiles.first { $0.id == activeID }! }

    public init(original: AppSettings) {
        let profile = SettingsProfile(id: SettingsProfile.originalID,
                                      file: SettingsProfileFile(name: "默认配置", settings: original))
        profiles = [profile]
        activeID = profile.id
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profiles = try container.decode([SettingsProfile].self, forKey: .profiles)
        activeID = try container.decode(UUID.self, forKey: .activeID)
        let ids = Set(profiles.map(\.id))
        guard ids.count == profiles.count, ids.contains(activeID) else {
            throw DecodingError.dataCorruptedError(forKey: .activeID, in: container, debugDescription: "Invalid settings profile list.")
        }
    }

    public mutating func saveActive(_ file: SettingsProfileFile) throws {
        let name = try Self.validatedName(file.name)
        guard !profiles.contains(where: { $0.id != activeID && $0.name == name }) else { throw ProfileError.duplicateName }
        if let index = profiles.firstIndex(where: { $0.id == activeID }) {
            profiles[index].file = SettingsProfileFile(name: name, settings: file.settings)
        }
    }

    @discardableResult
    public mutating func add(_ file: SettingsProfileFile) throws -> SettingsProfile {
        let base = try Self.validatedName(file.name)
        var name = base
        var suffix = 2
        while profiles.contains(where: { $0.name == name }) {
            name = "\(base) (\(suffix))"
            suffix += 1
        }
        let profile = SettingsProfile(file: SettingsProfileFile(name: name, settings: file.settings))
        profiles.append(profile)
        activeID = profile.id
        return profile
    }

    public mutating func select(_ id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        activeID = id
    }

    public mutating func removeActive() throws -> SettingsProfile {
        guard profiles.count > 1 else { throw ProfileError.lastProfile }
        let removed = active
        profiles.removeAll { $0.id == activeID }
        activeID = profiles[0].id
        return removed
    }

    private static func validatedName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ProfileError.emptyName }
        return name
    }
}

private enum ProfileError: LocalizedError {
    case emptyName, duplicateName, lastProfile

    var errorDescription: String? {
        switch self {
        case .emptyName: "请输入配置名称。"
        case .duplicateName: "已经有同名配置，请使用其他名称。"
        case .lastProfile: "至少需要保留一套配置。"
        }
    }
}
