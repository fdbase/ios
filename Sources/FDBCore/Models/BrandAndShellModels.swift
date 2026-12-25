import Foundation

/// Enterprise white-label 10-slot color palette matching `TONE_UI_MOBILE_SPEC.md` §5
/// and `web/src/lib/brand.ts` (exact camelCase wire keys).
public struct BrandPalette: Sendable, Codable, Equatable, Hashable {
    public let canvasLight: String?
    public let canvasDark: String?
    public let surfaceLight: String?
    public let surfaceDark: String?
    public let borderLight: String?
    public let borderDark: String?
    public let accentColor: String?
    public let accentColorDark: String?
    public let inkMutedLight: String?
    public let inkMutedDark: String?

    public init(
        canvasLight: String? = nil,
        canvasDark: String? = nil,
        surfaceLight: String? = nil,
        surfaceDark: String? = nil,
        borderLight: String? = nil,
        borderDark: String? = nil,
        accentColor: String? = nil,
        accentColorDark: String? = nil,
        inkMutedLight: String? = nil,
        inkMutedDark: String? = nil
    ) {
        self.canvasLight = canvasLight
        self.canvasDark = canvasDark
        self.surfaceLight = surfaceLight
        self.surfaceDark = surfaceDark
        self.borderLight = borderLight
        self.borderDark = borderDark
        self.accentColor = accentColor
        self.accentColorDark = accentColorDark
        self.inkMutedLight = inkMutedLight
        self.inkMutedDark = inkMutedDark
    }
}

/// Brand visual asset URLs matching live `fdbased` `brand.Assets` keys
/// (`iconLight`, `iconDark`, `markLight`, `markDark`, `wordmarkLight`, `wordmarkDark`, `favicon`)
/// while remaining backward-compatible with legacy `logoUrl`/`logoDarkUrl`/`markUrl`/`faviconUrl` aliases.
public struct BrandAssets: Sendable, Codable, Equatable, Hashable {
    public let iconLight: String?
    public let iconDark: String?
    public let markLight: String?
    public let markDark: String?
    public let wordmarkLight: String?
    public let wordmarkDark: String?
    public let favicon: String?

    public var logoURL: String? { wordmarkLight ?? iconLight }
    public var logoDarkURL: String? { wordmarkDark ?? iconDark }
    public var markURL: String? { markLight }
    public var faviconURL: String? { favicon }

    public init(
        iconLight: String? = nil,
        iconDark: String? = nil,
        markLight: String? = nil,
        markDark: String? = nil,
        wordmarkLight: String? = nil,
        wordmarkDark: String? = nil,
        favicon: String? = nil
    ) {
        self.iconLight = iconLight
        self.iconDark = iconDark
        self.markLight = markLight
        self.markDark = markDark
        self.wordmarkLight = wordmarkLight
        self.wordmarkDark = wordmarkDark
        self.favicon = favicon
    }

    enum CodingKeys: String, CodingKey {
        case iconLight
        case iconDark
        case markLight
        case markDark
        case wordmarkLight
        case wordmarkDark
        case favicon
        // Legacy aliases
        case logoUrl
        case logoDarkUrl
        case markUrl
        case faviconUrl
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        iconLight = try ResilientDecode.firstNonBlank(from: container, keys: [.iconLight, .logoUrl])
        iconDark = try ResilientDecode.firstNonBlank(from: container, keys: [.iconDark, .logoDarkUrl])
        markLight = try ResilientDecode.firstNonBlank(from: container, keys: [.markLight, .markUrl])
        markDark = ResilientDecode.nonBlank(try container.decodeIfPresent(String.self, forKey: .markDark))
        wordmarkLight = ResilientDecode.nonBlank(try container.decodeIfPresent(String.self, forKey: .wordmarkLight))
        wordmarkDark = ResilientDecode.nonBlank(try container.decodeIfPresent(String.self, forKey: .wordmarkDark))
        favicon = try ResilientDecode.firstNonBlank(from: container, keys: [.favicon, .faviconUrl])
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(iconLight, forKey: .iconLight)
        try container.encodeIfPresent(iconDark, forKey: .iconDark)
        try container.encodeIfPresent(markLight, forKey: .markLight)
        try container.encodeIfPresent(markDark, forKey: .markDark)
        try container.encodeIfPresent(wordmarkLight, forKey: .wordmarkLight)
        try container.encodeIfPresent(wordmarkDark, forKey: .wordmarkDark)
        try container.encodeIfPresent(favicon, forKey: .favicon)
    }
}

public struct BrandConfig: Sendable, Codable, Equatable, Hashable {
    public let brandName: String
    public let brandNameZh: String?
    public let tagline: String?
    public let defaultLocale: String?
    public let palette: BrandPalette?
    public let assets: BrandAssets?

    public init(
        brandName: String = "FDBase",
        brandNameZh: String? = nil,
        tagline: String? = nil,
        defaultLocale: String? = nil,
        palette: BrandPalette? = nil,
        assets: BrandAssets? = nil
    ) {
        self.brandName = brandName
        self.brandNameZh = brandNameZh
        self.tagline = tagline
        self.defaultLocale = defaultLocale
        self.palette = palette
        self.assets = assets
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        brandName = try container.decodeIfPresent(String.self, forKey: .brandName) ?? "FDBase"
        brandNameZh = try container.decodeIfPresent(String.self, forKey: .brandNameZh)
        tagline = try container.decodeIfPresent(String.self, forKey: .tagline)
        defaultLocale = try container.decodeIfPresent(String.self, forKey: .defaultLocale)
        palette = try container.decodeIfPresent(BrandPalette.self, forKey: .palette)
        assets = try container.decodeIfPresent(BrandAssets.self, forKey: .assets)
    }
}

public struct ShellSetupStatus: Sendable, Codable, Equatable, Hashable {
    public let initialized: Bool
    public let setupTokenRequired: Bool
    public let mode: String?
    public let defaultLocale: String?

    public init(
        initialized: Bool = true,
        setupTokenRequired: Bool = false,
        mode: String? = nil,
        defaultLocale: String? = nil
    ) {
        self.initialized = initialized
        self.setupTokenRequired = setupTokenRequired
        self.mode = mode
        self.defaultLocale = defaultLocale
    }

    enum CodingKeys: String, CodingKey {
        case initialized
        case setupTokenRequired = "setup_token_required"
        case mode
        case defaultLocale = "default_locale"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        initialized = try container.decodeIfPresent(Bool.self, forKey: .initialized) ?? true
        setupTokenRequired = try container.decodeIfPresent(Bool.self, forKey: .setupTokenRequired) ?? false
        mode = try container.decodeIfPresent(String.self, forKey: .mode)
        defaultLocale = try container.decodeIfPresent(String.self, forKey: .defaultLocale)
    }
}

public struct ShellAuthMe: Sendable, Codable, Equatable, Hashable {
    public let user: UserProfile
    public let org: OrgSummary?
    public let authMethod: AuthMethod
    public let sessionID: String?
    public let hasPassword: Bool
    public let mustChangePassword: Bool
    public let scopes: [String]

    public init(
        user: UserProfile,
        org: OrgSummary? = nil,
        authMethod: AuthMethod = .bearer,
        sessionID: String? = nil,
        hasPassword: Bool = false,
        mustChangePassword: Bool = false,
        scopes: [String] = []
    ) {
        self.user = user
        self.org = org
        self.authMethod = authMethod
        self.sessionID = sessionID
        self.hasPassword = hasPassword
        self.mustChangePassword = mustChangePassword
        self.scopes = scopes
    }

    enum CodingKeys: String, CodingKey {
        case user
        case org
        case authMethod = "auth_method"
        case sessionID = "session_id"
        case hasPassword = "has_password"
        case mustChangePassword = "must_change_password"
        case scopes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        user = try container.decode(UserProfile.self, forKey: .user)
        org = try container.decodeIfPresent(OrgSummary.self, forKey: .org)
        authMethod = try container.decodeIfPresent(AuthMethod.self, forKey: .authMethod) ?? .bearer
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        hasPassword = try container.decodeIfPresent(Bool.self, forKey: .hasPassword) ?? false
        mustChangePassword = try container.decodeIfPresent(Bool.self, forKey: .mustChangePassword) ?? false
        scopes = try container.decodeIfPresent([String].self, forKey: .scopes) ?? []
    }
}

/// 1-RTT shell bootstrap response matching real `GET /api/v1/shell/bootstrap`.
public struct ShellBootstrap: Sendable, Codable, Equatable, Hashable {
    public let setup: ShellSetupStatus
    public let brand: BrandConfig
    public let me: ShellAuthMe?
    public let spaces: [SpaceSummary]
    public let pendingApprovalsCount: Int
    public let capabilities: [String: Bool]
    public let profile: String?
    public let uiManifest: UIManifest

    public init(
        setup: ShellSetupStatus = ShellSetupStatus(),
        brand: BrandConfig = BrandConfig(),
        me: ShellAuthMe? = nil,
        spaces: [SpaceSummary] = [],
        pendingApprovalsCount: Int = 0,
        capabilities: [String: Bool] = [:],
        profile: String? = nil,
        uiManifest: UIManifest = UIManifest()
    ) {
        self.setup = setup
        self.brand = brand
        self.me = me
        self.spaces = spaces
        self.pendingApprovalsCount = pendingApprovalsCount
        self.capabilities = capabilities
        self.profile = profile
        self.uiManifest = uiManifest
    }

    enum CodingKeys: String, CodingKey {
        case setup
        case brand
        case me
        case spaces
        case pendingApprovalsCount = "pending_approvals_count"
        case capabilities
        case profile
        case uiManifest = "ui_manifest"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        setup = try container.decodeIfPresent(ShellSetupStatus.self, forKey: .setup) ?? ShellSetupStatus()
        brand = try container.decodeIfPresent(BrandConfig.self, forKey: .brand) ?? BrandConfig()
        me = try container.decodeIfPresent(ShellAuthMe.self, forKey: .me)
        spaces = try container.decodeIfPresent([SpaceSummary].self, forKey: .spaces) ?? []
        pendingApprovalsCount = try container.decodeIfPresent(Int.self, forKey: .pendingApprovalsCount) ?? 0
        capabilities = try container.decodeIfPresent([String: Bool].self, forKey: .capabilities) ?? [:]
        profile = try container.decodeIfPresent(String.self, forKey: .profile)
        uiManifest = try container.decodeIfPresent(UIManifest.self, forKey: .uiManifest) ?? UIManifest()
    }

    /// Resolves the effective organization operating mode (`"opc"` vs `"enterprise"`),
    /// preferring `me.org.mode` and falling back to `setup.mode`.
    public var effectiveOrgMode: String? {
        ResilientDecode.nonBlank(me?.org?.mode) ?? ResilientDecode.nonBlank(setup.mode)
    }

    /// Returns `true` when the workspace is operating in personal (`opc`) mode.
    public var isPersonalMode: Bool {
        effectiveOrgMode?.lowercased() == "opc"
    }
}
