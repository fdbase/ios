import FDBCore
import Foundation

public enum KBPane: String, Sendable, Equatable, Hashable {
    case tree
    case document
    case search
}

@Observable
@MainActor
public final class KBViewModel {
    public var pane: KBPane = .tree
    public var spaces: [SpaceSummary] = []
    public var selectedSpace: SpaceSummary?
    public var currentPath: String = ""
    public var pathStack: [String] = []
    public var nodes: [FileTreeNode] = []
    public var openedDocument: FileContent?
    public var openedGovernance: KBFileGovernance?
    public var searchQuery: String = ""
    public var searchHits: [SearchHit] = []

    public var isLoading: Bool = false
    public var isSearching: Bool = false
    public var isOffline: Bool = false
    public var error: HumanError?

    private let endpoint: ServerEndpoint
    private let apiClient: any FDBAPIClientProtocol
    private let offlineCacheStore: any OfflineCacheStoreProtocol
    private let onSessionExpired: (@MainActor () -> Void)?
    private let onOpenDeepLink: (@MainActor (String) -> Void)?

    public init(
        endpoint: ServerEndpoint,
        apiClient: any FDBAPIClientProtocol,
        offlineCacheStore: any OfflineCacheStoreProtocol,
        onSessionExpired: (@MainActor () -> Void)? = nil,
        onOpenDeepLink: (@MainActor (String) -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.apiClient = apiClient
        self.offlineCacheStore = offlineCacheStore
        self.onSessionExpired = onSessionExpired
        self.onOpenDeepLink = onOpenDeepLink
    }

    public func load(initialSpaceSlug: String? = nil, initialPath: String? = nil) async {
        isLoading = true
        error = nil

        do {
            let fetched = try await apiClient.listSpaces(endpoint: endpoint)
            try? await offlineCacheStore.cacheSpaces(fetched, for: endpoint.serverID)
            spaces = fetched
            isOffline = false

            let resolvedSpace: SpaceSummary?
            if let slug = ResilientDecode.nonBlank(initialSpaceSlug) {
                resolvedSpace = fetched.first(where: { $0.slug == slug })
                    ?? SpaceSummary(id: slug, slug: slug, name: slug)
            } else {
                resolvedSpace = selectedSpace ?? fetched.first
            }

            if let space = resolvedSpace {
                selectedSpace = space
                if let filePath = ResilientDecode.nonBlank(initialPath) {
                    await openFile(spaceSlug: space.slug, path: filePath)
                } else {
                    await loadTree(space: space, path: "", nextStack: [])
                }
            } else {
                isLoading = false
            }
        } catch {
            let presented = HumanError.present(anyError: error)
            if presented.recoveryAction == .signInAgain {
                isLoading = false
                self.error = presented
                onSessionExpired?()
                return
            }
            let cached = (try? await offlineCacheStore.readSpaces(for: endpoint.serverID)) ?? []
            spaces = cached
            if selectedSpace == nil {
                selectedSpace = cached.first
            }
            isLoading = false
            isOffline = true
            self.error = cached.isEmpty ? presented : nil
        }
    }

    public func selectSpace(_ space: SpaceSummary) async {
        selectedSpace = space
        openedDocument = nil
        openedGovernance = nil
        searchHits = []
        await loadTree(space: space, path: "", nextStack: [])
    }

    public func openNode(_ node: FileTreeNode) async {
        guard let space = selectedSpace else { return }
        switch node.kind {
        case .directory:
            let nextStack = pathStack + [currentPath]
            await loadTree(space: space, path: node.path, nextStack: nextStack)
        case .file:
            await openFile(spaceSlug: space.slug, path: node.path)
        }
    }

    public func openFile(spaceSlug: String, path: String) async {
        pane = .document
        openedDocument = nil
        openedGovernance = nil
        isLoading = true
        error = nil

        let currentEndpoint = endpoint
        let client = apiClient
        async let fileFetch: Result<FileContent, any Error> = {
            do {
                return .success(try await client.fetchSpaceFile(endpoint: currentEndpoint, spaceSlug: spaceSlug, path: path))
            } catch {
                return .failure(error)
            }
        }()
        async let govFetch: KBFileGovernance? = {
            try? await client.fetchFileGovernance(endpoint: currentEndpoint, spaceSlug: spaceSlug, path: path)
        }()

        let fileResult = await fileFetch
        let governance = await govFetch

        switch fileResult {
        case let .success(file):
            openedDocument = file
            openedGovernance = governance
            isLoading = false
            isOffline = false
            error = nil
        case let .failure(err):
            let presented = HumanError.present(anyError: err)
            isLoading = false
            error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    public func submitSearch() async {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        pane = .search
        isSearching = true
        error = nil

        do {
            let hits = try await apiClient.search(
                endpoint: endpoint,
                query: trimmed,
                spaceSlug: selectedSpace?.slug,
                limit: 30
            )
            searchHits = hits
            isSearching = false
            isOffline = false
        } catch {
            let presented = HumanError.present(anyError: error)
            isSearching = false
            self.error = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    public func openSearchHit(_ hit: SearchHit) async {
        guard let path = ResilientDecode.nonBlank(hit.path) else { return }
        if let matched = spaces.first(where: { $0.slug == hit.spaceSlug }) {
            selectedSpace = matched
        } else if !hit.spaceSlug.isEmpty {
            selectedSpace = SpaceSummary(id: hit.spaceSlug, slug: hit.spaceSlug, name: hit.spaceSlug)
        }
        await openFile(spaceSlug: hit.spaceSlug, path: path)
    }

    /// Returns `true` if internal hierarchy moved up; `false` when caller should exit KB.
    @discardableResult
    public func navigateUp() async -> Bool {
        switch pane {
        case .document:
            pane = .tree
            openedDocument = nil
            openedGovernance = nil
            error = nil
            if nodes.isEmpty, let space = selectedSpace {
                await loadTree(space: space, path: currentPath, nextStack: pathStack)
            }
            return true
        case .search:
            pane = .tree
            searchHits = []
            error = nil
            return true
        case .tree:
            if let space = selectedSpace, let parentPath = pathStack.last {
                let remaining = Array(pathStack.dropLast())
                await loadTree(space: space, path: parentPath, nextStack: remaining)
                return true
            }
            return false
        }
    }

    public func openDeepLink(_ uri: String) {
        onOpenDeepLink?(uri)
    }

    public func clearError() {
        error = nil
    }

    public static func governanceStatusLabel(_ rawStatus: String) -> String {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "published", "verified", "approved":
            return "已发布"
        case "review", "in_review", "pending_review":
            return "审阅中"
        case "deprecated", "archived":
            return "已归档"
        default:
            return "草稿"
        }
    }

    // MARK: - Private Helpers

    private func loadTree(space: SpaceSummary, path: String, nextStack: [String]) async {
        pane = .tree
        selectedSpace = space
        currentPath = path
        pathStack = nextStack
        isLoading = true
        error = nil

        do {
            let fetchedNodes = try await apiClient.fetchSpaceTree(
                endpoint: endpoint,
                spaceSlug: space.slug,
                path: path.isEmpty ? nil : path
            )
            nodes = fetchedNodes.sorted { lhs, rhs in
                if lhs.kind != rhs.kind {
                    return lhs.kind == .directory
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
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
}
