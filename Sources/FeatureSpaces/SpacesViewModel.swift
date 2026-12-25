import FDBCore
import Foundation
import ToneIR

public enum SpacesPane: String, Sendable, Equatable, Hashable {
    case list
    case tree
    case filePreview
    case search
}

public struct SpaceFallbackCardItem: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { slot.id }
    public let slot: UIManifestSlot
    public let fallback: MobileFallbackPolicy
    public let safeEntryURL: String?

    public init(slot: UIManifestSlot, fallback: MobileFallbackPolicy, safeEntryURL: String?) {
        self.slot = slot
        self.fallback = fallback
        self.safeEntryURL = safeEntryURL
    }
}

@Observable
@MainActor
public final class SpacesViewModel {
    private static let spaceSlots: Set<String> = [
        "space.rightPanel",
        "space.previewTab",
        "space.fileAction",
        "resource.drawer",
    ]

    public var pane: SpacesPane = .list
    public var spaces: [SpaceSummary] = []
    public var activeSpace: SpaceSummary?
    public var currentPath: String = ""
    public var pathStack: [String] = []
    public var treeNodes: [FileTreeNode] = []
    public var previewFile: FileContent?
    public var searchQuery: String = ""
    public var searchHits: [SearchHit] = []
    public var fallbackCards: [SpaceFallbackCardItem] = []

    public var isLoading: Bool = false
    public var isSearching: Bool = false
    public var isOffline: Bool = false
    public var error: HumanError?

    private let endpoint: ServerEndpoint
    private let apiClient: any FDBAPIClientProtocol
    private let offlineCacheStore: any OfflineCacheStoreProtocol
    private let onOpenExternalURL: (@MainActor (String) -> Void)?
    private let onSessionExpired: (@MainActor () -> Void)?

    public init(
        endpoint: ServerEndpoint,
        apiClient: any FDBAPIClientProtocol,
        offlineCacheStore: any OfflineCacheStoreProtocol,
        onOpenExternalURL: (@MainActor (String) -> Void)? = nil,
        onSessionExpired: (@MainActor () -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.apiClient = apiClient
        self.offlineCacheStore = offlineCacheStore
        self.onOpenExternalURL = onOpenExternalURL
        self.onSessionExpired = onSessionExpired
    }

    public func loadSpaces() async {
        isLoading = true
        error = nil

        let currentEndpoint = endpoint
        let client = apiClient

        async let spacesFetch: Result<[SpaceSummary], any Error> = {
            do {
                return .success(try await client.listSpaces(endpoint: currentEndpoint))
            } catch {
                return .failure(error)
            }
        }()

        async let manifestFetch: UIManifest? = {
            try? await client.fetchUIManifest(endpoint: currentEndpoint)
        }()

        let spacesResult = await spacesFetch
        let manifest = await manifestFetch

        switch spacesResult {
        case let .success(fetchedSpaces):
            try? await offlineCacheStore.cacheSpaces(fetchedSpaces, for: endpoint.serverID)
            spaces = fetchedSpaces
            fallbackCards = manifest.map(Self.resolveSpaceFallbacks) ?? []
            isLoading = false
            isOffline = false
            error = nil

        case let .failure(err):
            let presented = HumanError.present(anyError: err)
            if presented.recoveryAction == .signInAgain {
                isLoading = false
                error = presented
                onSessionExpired?()
                return
            }
            let cached = (try? await offlineCacheStore.readSpaces(for: endpoint.serverID)) ?? []
            spaces = cached
            isLoading = false
            isOffline = true
            error = cached.isEmpty ? presented : nil
        }
    }

    public func openSpace(_ space: SpaceSummary) async {
        await loadTree(space: space, path: "", nextStack: [])
    }

    public func openSpaceBySlug(_ slug: String) async {
        let existing = spaces.first { $0.slug == slug }
            ?? SpaceSummary(id: slug, slug: slug, name: slug)
        await openSpace(existing)
    }

    public func openTreeNode(_ node: FileTreeNode) async {
        guard let space = activeSpace else { return }
        switch node.kind {
        case .directory:
            let nextStack = pathStack + [currentPath]
            await loadTree(space: space, path: node.path, nextStack: nextStack)
        case .file:
            await loadFilePreview(spaceSlug: space.slug, path: node.path)
        }
    }

    public func openSearchHit(_ hit: SearchHit) async {
        guard let path = hit.path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return
        }
        let matchedSpace = spaces.first { $0.slug == hit.spaceSlug }
            ?? SpaceSummary(id: hit.spaceSlug, slug: hit.spaceSlug, name: hit.spaceSlug)
        activeSpace = matchedSpace
        await loadFilePreview(spaceSlug: hit.spaceSlug, path: path)
    }

    public func submitSearch() async {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let scopedSlug = activeSpace?.slug

        pane = .search
        isSearching = true
        error = nil

        do {
            let hits = try await apiClient.search(
                endpoint: endpoint,
                query: trimmed,
                spaceSlug: scopedSlug,
                limit: 30
            )
            searchHits = hits
            isSearching = false
            isOffline = false
            error = nil
        } catch {
            let presented = HumanError.present(anyError: error)
            isSearching = false
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    @discardableResult
    public func navigateUp() async -> Bool {
        switch pane {
        case .filePreview:
            pane = activeSpace != nil ? .tree : .list
            previewFile = nil
            error = nil
            return true

        case .search:
            pane = activeSpace != nil ? .tree : .list
            searchHits = []
            error = nil
            return true

        case .tree:
            if let space = activeSpace, let parentPath = pathStack.last {
                let remaining = Array(pathStack.dropLast())
                await loadTree(space: space, path: parentPath, nextStack: remaining)
            } else {
                pane = .list
                activeSpace = nil
                currentPath = ""
                pathStack = []
                treeNodes = []
                error = nil
            }
            return true

        case .list:
            return false
        }
    }

    public func openExternalURL(_ url: String) {
        onOpenExternalURL?(url)
    }

    public func clearError() {
        error = nil
    }

    // MARK: - Private Helpers

    private func loadTree(space: SpaceSummary, path: String, nextStack: [String]) async {
        pane = .tree
        activeSpace = space
        currentPath = path
        pathStack = nextStack
        isLoading = true
        error = nil

        do {
            let nodes = try await apiClient.fetchSpaceTree(
                endpoint: endpoint,
                spaceSlug: space.slug,
                path: path.isEmpty ? nil : path
            )
            treeNodes = nodes
            isLoading = false
            isOffline = false
            error = nil
        } catch {
            let presented = HumanError.present(anyError: error)
            isLoading = false
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    private func loadFilePreview(spaceSlug: String, path: String) async {
        pane = .filePreview
        previewFile = nil
        isLoading = true
        error = nil

        do {
            let file = try await apiClient.fetchSpaceFile(
                endpoint: endpoint,
                spaceSlug: spaceSlug,
                path: path
            )
            previewFile = file
            isLoading = false
            isOffline = false
            error = nil
        } catch {
            let presented = HumanError.present(anyError: error)
            isLoading = false
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    private static func resolveSpaceFallbacks(_ manifest: UIManifest) -> [SpaceFallbackCardItem] {
        manifest.slots
            .filter { spaceSlots.contains($0.slot) }
            .sorted { $0.order < $1.order }
            .compactMap { slot in
                switch SlotDegrader.resolve(slot: slot, allowedEntryOrigins: manifest.allowedEntryOrigins) {
                case let .renderSummaryCard(resolvedSlot, fallback, safeEntryURL):
                    return SpaceFallbackCardItem(
                        slot: resolvedSlot,
                        fallback: fallback,
                        safeEntryURL: safeEntryURL
                    )
                default:
                    return nil
                }
            }
    }
}
