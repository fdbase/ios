import Foundation

public enum MobileFallbackMode: String, Sendable, Codable, Equatable, Hashable {
    case hide
    case summaryCard = "summary_card"

    public static func fromWire(_ raw: String?) -> MobileFallbackMode {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "summary_card":
            return .summaryCard
        default:
            return .hide
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try? container.decode(String.self)
        self = MobileFallbackMode.fromWire(raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct MobileFallbackPolicy: Sendable, Codable, Equatable, Hashable {
    public let mode: MobileFallbackMode
    public let titleZh: String?
    public let titleEn: String?
    public let hintZh: String?
    public let hintEn: String?
    public let actionLabelZh: String?
    public let actionLabelEn: String?

    public init(
        mode: MobileFallbackMode = .hide,
        titleZh: String? = nil,
        titleEn: String? = nil,
        hintZh: String? = nil,
        hintEn: String? = nil,
        actionLabelZh: String? = nil,
        actionLabelEn: String? = nil
    ) {
        self.mode = mode
        self.titleZh = titleZh
        self.titleEn = titleEn
        self.hintZh = hintZh
        self.hintEn = hintEn
        self.actionLabelZh = actionLabelZh
        self.actionLabelEn = actionLabelEn
    }

    enum CodingKeys: String, CodingKey {
        case mode
        case titleZh = "title_zh"
        case titleEn = "title_en"
        case hintZh = "hint_zh"
        case hintEn = "hint_en"
        case actionLabelZh = "action_label_zh"
        case actionLabelEn = "action_label_en"
    }

    public init(from decoder: any Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let shorthand = try? single.decode(String.self) {
            mode = MobileFallbackMode.fromWire(shorthand)
            titleZh = nil
            titleEn = nil
            hintZh = nil
            hintEn = nil
            actionLabelZh = nil
            actionLabelEn = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(MobileFallbackMode.self, forKey: .mode) ?? .hide
        titleZh = try container.decodeIfPresent(String.self, forKey: .titleZh)
        titleEn = try container.decodeIfPresent(String.self, forKey: .titleEn)
        hintZh = try container.decodeIfPresent(String.self, forKey: .hintZh)
        hintEn = try container.decodeIfPresent(String.self, forKey: .hintEn)
        actionLabelZh = try container.decodeIfPresent(String.self, forKey: .actionLabelZh)
        actionLabelEn = try container.decodeIfPresent(String.self, forKey: .actionLabelEn)
    }
}

public struct UIManifestSlotMeta: Sendable, Codable, Equatable, Hashable {
    public let platforms: [String]
    public let mobileFallback: MobileFallbackPolicy?
    public let toneIR: ToneIRDocument?

    public init(
        platforms: [String] = [],
        mobileFallback: MobileFallbackPolicy? = nil,
        toneIR: ToneIRDocument? = nil
    ) {
        self.platforms = platforms
        self.mobileFallback = mobileFallback
        self.toneIR = toneIR
    }

    enum CodingKeys: String, CodingKey {
        case platforms
        case mobileFallback = "mobile_fallback"
        case toneIR = "tone_ir"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        platforms = try container.decodeIfPresent([String].self, forKey: .platforms) ?? []
        mobileFallback = try container.decodeIfPresent(MobileFallbackPolicy.self, forKey: .mobileFallback)
        toneIR = try container.decodeIfPresent(ToneIRDocument.self, forKey: .toneIR)
    }
}

public struct UIManifestSlot: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: String
    public let slot: String
    public let extensionID: String
    public let title: String
    public let titleZh: String?
    public let icon: String?
    public let path: String?
    public let uriPattern: String?
    public let order: Int
    public let renderTier: String
    public let entryURL: String?
    public let meta: UIManifestSlotMeta?

    public init(
        id: String,
        slot: String,
        extensionID: String,
        title: String,
        titleZh: String? = nil,
        icon: String? = nil,
        path: String? = nil,
        uriPattern: String? = nil,
        order: Int = 0,
        renderTier: String = "l1_block",
        entryURL: String? = nil,
        meta: UIManifestSlotMeta? = nil
    ) {
        self.id = id
        self.slot = slot
        self.extensionID = extensionID
        self.title = title
        self.titleZh = titleZh
        self.icon = icon
        self.path = path
        self.uriPattern = uriPattern
        self.order = order
        self.renderTier = renderTier
        self.entryURL = entryURL
        self.meta = meta
    }

    enum CodingKeys: String, CodingKey {
        case id
        case slot
        case extensionID = "extension"
        case title
        case titleZh = "title_zh"
        case icon
        case path
        case uriPattern = "uri_pattern"
        case order
        case renderTier = "render_tier"
        case entryURL = "entry_url"
        case meta
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        slot = try container.decode(String.self, forKey: .slot)
        extensionID = try container.decodeIfPresent(String.self, forKey: .extensionID) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        titleZh = try container.decodeIfPresent(String.self, forKey: .titleZh)
        icon = try container.decodeIfPresent(String.self, forKey: .icon)
        path = try container.decodeIfPresent(String.self, forKey: .path)
        uriPattern = try container.decodeIfPresent(String.self, forKey: .uriPattern)
        order = try container.decodeIfPresent(Int.self, forKey: .order) ?? 0
        renderTier = try container.decodeIfPresent(String.self, forKey: .renderTier) ?? "l1_block"
        entryURL = try container.decodeIfPresent(String.self, forKey: .entryURL)
        meta = try container.decodeIfPresent(UIManifestSlotMeta.self, forKey: .meta)
    }
}

public struct UIManifest: Sendable, Codable, Equatable, Hashable {
    public let slots: [UIManifestSlot]
    public let allowedEntryOrigins: [String]

    public init(
        slots: [UIManifestSlot] = [],
        allowedEntryOrigins: [String] = []
    ) {
        self.slots = slots
        self.allowedEntryOrigins = allowedEntryOrigins
    }

    enum CodingKeys: String, CodingKey {
        case slots
        case allowedEntryOrigins = "allowed_entry_origins"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slots = try container.decodeIfPresent([UIManifestSlot].self, forKey: .slots) ?? []
        allowedEntryOrigins = try container.decodeIfPresent([String].self, forKey: .allowedEntryOrigins) ?? []
    }
}
