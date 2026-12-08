import Foundation
import Security

public enum MonitorError: Error, Equatable {
    case invalidEndpoint, credentialUnavailable, invalidResponse, incompatibleSchema
    case server(Int)
}


/// Endpoint policy for the private, read-only Observer.
///
/// Tailnet MagicDNS names (`.ts.net`) are first-class private hosts: Tailscale
/// issues them a publicly trusted certificate, so URLSession validates the TLS
/// chain with the system trust store — no pinning, ATS exception or proxy.
/// A non-standard port (the engine uses 18789) is only accepted for these
/// private hosts, `.local`/`.lan`/`.internal` names, localhost or IP literals.
enum ObserverEndpointPolicy {
    static let privateSuffixes = [".ts.net", ".local", ".lan", ".internal", ".home.arpa"]

    static func isPrivateHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        if host == "localhost" { return true }
        // Single-label MagicDNS/host names (for example `p620`) are LAN-local.
        if !host.contains(".") { return true }
        if privateSuffixes.contains(where: { host.hasSuffix($0) }) { return true }
        if host.contains(":") { return true } // IPv6 literal
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4,
           parts.allSatisfy({ part in
               !part.isEmpty && part.allSatisfy(\.isNumber) && (Int(part) ?? 256) <= 255
           }) {
            return true
        }
        return false
    }

    static func validates(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              (url.path.isEmpty || url.path == "/")
        else { return false }
        return (url.port ?? 443) == 443 || isPrivateHost(host)
    }
}

public protocol ObserverServing: Sendable {
    func health() async throws -> ObserverHealth
    func tasks(active: Bool, offset: Int) async throws -> TaskPage
    func task(_ ref: String) async throws -> ObservedTask
    func events(_ ref: String, after: String?) async throws -> EventPage
}

/// Server-side archive persistence. Older Observers do not expose these routes
/// and answer 404/405; callers fall back to the local `UserDefaults` archive.
public protocol ArchiveSyncServing: Sendable {
    func archives() async throws -> ArchiveListPage
    func archiveTasks(_ items: [RemoteArchiveEntry]) async throws -> ArchiveListPage
    func unarchiveTask(_ taskRef: String) async throws -> ArchiveListPage
}

/// Server-published desktop app releases. `latestAppRelease` answers `nil` when
/// the Observer has no release (HTTP 404); download streams the signed zip to
/// disk so it is not constrained by the 16 MiB JSON response bound.
public protocol AppUpdateServing: Sendable {
    func latestAppRelease() async throws -> AppReleaseInfo?
    func downloadLatestApp(to destinationURL: URL) async throws
}

public enum ObserverKeychain {
    private static let service = "com.pvxlabs.clinx.monitor.observer"
    private static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    public static func read(account: String = "p620-observer") throws -> String {
        var request = query(account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let value = String(data: data, encoding: .utf8)
        else { throw MonitorError.credentialUnavailable }
        return value
    }
    static func contains(account: String = "p620-observer") -> Bool {
        var request = query(account: account)
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnAttributes as String] = true
        request[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        let status = SecItemCopyMatching(request as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }
    public static func replace(_ credential: String, account: String = "p620-observer") throws {
        guard credential.range(of: "^[A-Za-z0-9_-]{32,256}$", options: .regularExpression) != nil
        else { throw MonitorError.credentialUnavailable }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(credential.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let query = query(account: account)
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecItemNotFound {
            let added = query.merging(attributes) { _, new in new }
            guard SecItemAdd(added as CFDictionary, nil) == errSecSuccess
            else { throw MonitorError.credentialUnavailable }
        } else if updated != errSecSuccess {
            throw MonitorError.credentialUnavailable
        }
    }
    public static func revokeLocal(account: String = "p620-observer") throws {
        let result = SecItemDelete(query(account: account) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound
        else { throw MonitorError.credentialUnavailable }
    }
}

// Reject redirects so Authorization is never forwarded to another endpoint.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor ObserverClient: ObserverServing, ArchiveSyncServing, ActivityServing,
                            NetworkObservationServing, AppUpdateServing {
    private let baseURL: URL
    private let session: URLSession
    private let credential: @Sendable () throws -> String
    public init(baseURL: URL, credentialAccount: String = "p620-observer") throws {
        try self.init(baseURL: baseURL, session: Self.makeSession(), credential: {
            try ObserverKeychain.read(account: credentialAccount)
        })
    }
    init(baseURL: URL, candidateCredential: String) throws {
        try self.init(baseURL: baseURL, session: Self.makeSession(), credential: { candidateCredential })
    }
    // Internal injection permits transport tests without a real endpoint or credential.
    init(baseURL: URL, session: URLSession, credential: @escaping @Sendable () throws -> String) throws {
        guard ObserverEndpointPolicy.validates(baseURL)
        else { throw MonitorError.invalidEndpoint }
        self.baseURL = baseURL
        self.session = session
        self.credential = credential
    }
    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // The private Observer must use the Tailnet route, not a system web proxy.
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }
    /// App bundles are up to 100 MiB; the JSON session's 15 s resource cap is
    /// intentionally not applied to the streaming download.
    private static func makeDownloadSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 15 * 60
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }
    private func get<T: Decodable & Sendable>(_ path: String,
                                              query: [URLQueryItem] = []) async throws -> T {
        try await send("GET", path, query: query)
    }
    private func send<T: Decodable & Sendable>(_ method: String,
                                               _ path: String,
                                               query: [URLQueryItem] = [],
                                               body: Data? = nil) async throws -> T {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else { throw MonitorError.invalidEndpoint }
        components.path = "/" + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw MonitorError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + (try credential()), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Stream a bounded response; data(for:) could allocate an unbounded hostile response.
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw MonitorError.invalidResponse }
        guard response.statusCode == 200 else { throw MonitorError.server(response.statusCode) }
        guard response.mimeType == "application/json" else { throw MonitorError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2 * 1024 * 1024 else { throw MonitorError.invalidResponse }
            data.append(byte)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(T.self, from: data) }
        catch { throw MonitorError.invalidResponse }
    }
    public func health() async throws -> ObserverHealth {
        let value: ObserverHealth = try await get("v1/health")
        guard value.schemaVersion == "1", value.readOnly else { throw MonitorError.incompatibleSchema }
        return value
    }
    public func tasks(active: Bool, offset: Int = 0) async throws -> TaskPage {
        guard (0...100000).contains(offset) else { throw MonitorError.invalidEndpoint }
        let value: TaskPage = try await get("v1/tasks", query: [
            URLQueryItem(name: "state", value: active ? "active" : "recent"),
            URLQueryItem(name: "offset", value: String(offset))])
        guard value.schemaVersion == "1", value.items.allSatisfy({
            $0.schemaVersion == "1" && $0.mutationBoundary.observerReadOnly &&
            $0.mutationBoundary.allowedActions.isEmpty
        }) else { throw MonitorError.incompatibleSchema }
        return value
    }
    private func checkedRef(_ ref: String) throws -> String {
        guard ref.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidEndpoint }
        return ref
    }
    public func task(_ ref: String) async throws -> ObservedTask {
        let value: ObservedTask = try await get("v1/tasks/" + checkedRef(ref))
        guard value.schemaVersion == "1", value.mutationBoundary.observerReadOnly,
              value.mutationBoundary.allowedActions.isEmpty else { throw MonitorError.incompatibleSchema }
        return value
    }
    public func events(_ ref: String, after: String? = nil) async throws -> EventPage {
        if let after, after.range(of: "^[a-f0-9]{16}\\.[0-9]{1,20}$", options: .regularExpression) == nil {
            throw MonitorError.invalidEndpoint
        }
        let value: EventPage = try await get("v1/tasks/" + checkedRef(ref) + "/events",
            query: after.map { [URLQueryItem(name: "after", value: $0)] } ?? [])
        guard value.schemaVersion == "1", value.taskRef == ref else { throw MonitorError.incompatibleSchema }
        return value
    }
    public func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        guard after == nil || before == nil else { throw MonitorError.invalidEndpoint }
        var query = [URLQueryItem(name: "execution_ref", value: try checkedRef(execution))]
        for (key, value) in [("after", after), ("before", before)] {
            if let value {
                guard !value.isEmpty, value.count <= 1024,
                      value.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
                else { throw MonitorError.invalidEndpoint }
                query.append(URLQueryItem(name: key, value: value))
            }
        }
        let page: ActivityPage = try await get("v1/tasks/" + checkedRef(ref) + "/activity", query: query)
        guard page.schemaVersion == "1", page.taskRef == ref, page.executionRef == execution,
              page.source == "CODEX_NATIVE_HISTORY", ["AVAILABLE", "UNAVAILABLE"].contains(page.availability),
              page.items.count <= 40, page.items.allSatisfy({
                  ["feedback", "result"].contains($0.kind) && $0.text.utf8.count <= 16384
              }) else { throw MonitorError.incompatibleSchema }
        return page
    }

    // MARK: - Server-side archives

    public func archives() async throws -> ArchiveListPage {
        let page: ArchiveListPage = try await get("v1/archives")
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    public func archiveTasks(_ items: [RemoteArchiveEntry]) async throws -> ArchiveListPage {
        guard items.count <= 500 else { throw MonitorError.invalidEndpoint }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(ArchiveWriteRequest(items: items))
        let page: ArchiveListPage = try await send("POST", "v1/archives", body: body)
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    public func unarchiveTask(_ taskRef: String) async throws -> ArchiveListPage {
        let page: ArchiveListPage = try await send("DELETE", "v1/archives/" + checkedRef(taskRef))
        guard page.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    func observations(filters: ObservationFilters, cursor: String?) async throws -> ObservationPage {
        var query = filters.query
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let page: ObservationPage = try await get("v2/observations", query: query)
        guard page.schemaVersion == "clinx-observation-v1" else { throw MonitorError.incompatibleSchema }
        return page
    }
    func observation(_ id: String, cursor: String?) async throws -> ObservationDetail {
        guard id.range(of: "^obs_[a-f0-9]{40}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidResponse }
        let page: ObservationDetail = try await get("v2/observations/" + id,
            query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        guard page.schemaVersion == "clinx-observation-v1", page.item.id == id
        else { throw MonitorError.incompatibleSchema }
        return page
    }
    func observationContext(_ id: String, cursor: String?) async throws -> ObservationContext {
        guard id.range(of: "^obs_[a-f0-9]{40}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidResponse }
        let page: ObservationContext = try await get("v2/observations/" + id + "/context",
            query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        guard page.schemaVersion == "clinx-observation-v1" else { throw MonitorError.incompatibleSchema }
        return page
    }

    func observationActivity(_ id: String, cursor: String?) async throws -> ObservationActivityPage {
        guard id.range(of: "^obs_[a-f0-9]{40}$", options: .regularExpression) != nil
        else { throw MonitorError.invalidResponse }
        let page: ObservationActivityPage = try await get("v2/observations/" + id + "/activity",
            query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
        guard page.schemaVersion == "clinx-observation-v1", page.observationId == id
        else { throw MonitorError.incompatibleSchema }
        return page
    }

    // MARK: - App updates

    public func latestAppRelease() async throws -> AppReleaseInfo? {
        do {
            let value: AppReleaseInfo = try await get("v1/app/latest")
            guard value.schemaVersion == "1" else { throw MonitorError.incompatibleSchema }
            return value
        } catch MonitorError.server(404) {
            return nil
        }
    }

    public func downloadLatestApp(to destinationURL: URL) async throws {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else { throw MonitorError.invalidEndpoint }
        components.path = "/v1/app/download"
        components.queryItems = nil
        guard let url = components.url else { throw MonitorError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer " + (try credential()), forHTTPHeaderField: "Authorization")
        request.setValue("application/zip", forHTTPHeaderField: "Accept")
        let downloadSession = Self.makeDownloadSession()
        defer { downloadSession.finishTasksAndInvalidate() }
        let (temporary, response) = try await downloadSession.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw MonitorError.invalidResponse }
        guard http.statusCode == 200 else { throw MonitorError.server(http.statusCode) }
        if let mime = http.mimeType, mime != "application/zip" {
            throw MonitorError.invalidResponse
        }
        let manager = FileManager.default
        try manager.createDirectory(at: destinationURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
        if manager.fileExists(atPath: destinationURL.path) {
            try manager.removeItem(at: destinationURL)
        }
        try manager.moveItem(at: temporary, to: destinationURL)
    }

}

/// A manually configured read-only Observer host (for example `imac` alongside `p620`).
struct ManualObserverNode: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var label: String
    var endpoint: String

    var credentialAccount: String { "manual-node:\(id)" }
}

/// Aggregates multiple independent unified-engine Observers (for example P620 + iMac)
/// behind the existing single-observer protocols without altering the read-only contract.
actor MultiNodeObserver: ObserverServing, ArchiveSyncServing, ActivityServing,
                         NetworkObservationServing, AppUpdateServing {
    private let clients: [ObserverClient]
    private var taskOwners: [String: Int] = [:]
    private var cachedPages: [String: TaskPage] = [:]
    private var cachedArchives: [Int: [RemoteArchiveEntry]] = [:]
    /// Node that most recently answered `/v1/app/latest`; downloads prefer it.
    private var releaseOwner: Int?

    init(clients: [ObserverClient]) {
        self.clients = clients
    }

    func health() async throws -> ObserverHealth {
        var firstError: Error?
        var okHealth: ObserverHealth?
        for client in clients {
            do {
                let value = try await client.health()
                if value.status == "OK" { return value }
                okHealth = okHealth ?? value
            } catch {
                firstError = firstError ?? error
            }
        }
        if let okHealth { return okHealth }
        throw firstError ?? MonitorError.invalidEndpoint
    }

    func tasks(active: Bool, offset: Int = 0) async throws -> TaskPage {
        var merged: [ObservedTask] = []
        var latestObservedAt = ""
        var anyHasMore = false
        var nextOffset: Int?
        var succeeded = 0
        var firstError: Error?

        await withTaskGroup(of: (Int, Result<TaskPage, Error>).self) { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    do { return (index, .success(try await client.tasks(active: active, offset: offset))) }
                    catch { return (index, .failure(error)) }
                }
            }
            for await (index, outcome) in group {
                let cacheKey = "\(index):\(active):\(offset)"
                switch outcome {
                case .success(let page):
                    succeeded += 1
                    cachedPages[cacheKey] = page
                    if page.observedAt > latestObservedAt { latestObservedAt = page.observedAt }
                    if page.hasMore {
                        anyHasMore = true
                        nextOffset = nextOffset ?? page.nextOffset
                    }
                    for item in page.items {
                        taskOwners[item.taskRef] = index
                        merged.append(item)
                    }
                case .failure(let error):
                    firstError = firstError ?? error
                    if let cached = cachedPages[cacheKey] {
                        if cached.observedAt > latestObservedAt { latestObservedAt = cached.observedAt }
                        if cached.hasMore {
                            anyHasMore = true
                            nextOffset = nextOffset ?? cached.nextOffset
                        }
                        for item in cached.items {
                            taskOwners[item.taskRef] = index
                            merged.append(item)
                        }
                    }
                }
            }
        }

        if succeeded == 0 && merged.isEmpty { throw firstError ?? MonitorError.invalidResponse }
        merged.sort { lhs, rhs in
            let l = lhs.timestamps.lastProgressAt ?? lhs.timestamps.updatedAt ?? ""
            let r = rhs.timestamps.lastProgressAt ?? rhs.timestamps.updatedAt ?? ""
            return l > r
        }
        return TaskPage(
            schemaVersion: "1",
            observedAt: latestObservedAt,
            items: merged,
            nextOffset: nextOffset,
            hasMore: anyHasMore
        )
    }

    private func orderedClients(for ref: String) -> [(Int, ObserverClient)] {
        var order = Array(clients.indices)
        if let owner = taskOwners[ref], owner < clients.count {
            order.removeAll { $0 == owner }
            order.insert(owner, at: 0)
        }
        return order.map { ($0, clients[$0]) }
    }

    func task(_ ref: String) async throws -> ObservedTask {
        var firstError: Error?
        for (index, client) in orderedClients(for: ref) {
            do {
                let value = try await client.task(ref)
                taskOwners[ref] = index
                return value
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.server(404)
    }

    func events(_ ref: String, after: String? = nil) async throws -> EventPage {
        var firstError: Error?
        for (index, client) in orderedClients(for: ref) {
            do {
                let value = try await client.events(ref, after: after)
                taskOwners[ref] = index
                return value
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.server(404)
    }

    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        var firstError: Error?
        for (index, client) in orderedClients(for: ref) {
            do {
                let value = try await client.activity(ref, execution: execution, after: after, before: before)
                taskOwners[ref] = index
                return value
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.server(404)
    }

    // MARK: - Server-side archives

    func archives() async throws -> ArchiveListPage {
        var merged: [RemoteArchiveEntry] = []
        var succeeded = 0
        var unsupported = 0
        var firstError: Error?
        await withTaskGroup(of: (Int, Result<ArchiveListPage, Error>).self) { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    do { return (index, .success(try await client.archives())) }
                    catch { return (index, .failure(error)) }
                }
            }
            for await (index, outcome) in group {
                switch outcome {
                case .success(let page):
                    succeeded += 1
                    cachedArchives[index] = page.items
                    merged.append(contentsOf: page.items)
                case .failure(let error):
                    firstError = firstError ?? error
                    if case MonitorError.server(404) = error { unsupported += 1 }
                    if case MonitorError.server(405) = error { unsupported += 1 }
                    if let cached = cachedArchives[index] { merged.append(contentsOf: cached) }
                }
            }
        }
        if succeeded == 0 {
            // Every reachable node predates the archive routes.
            if unsupported == clients.count { throw MonitorError.server(404) }
            throw firstError ?? MonitorError.invalidResponse
        }
        var seen = Set<String>()
        let items = merged
            .filter { seen.insert($0.taskRef).inserted }
            .sorted { $0.archivedAt > $1.archivedAt }
        return ArchiveListPage(schemaVersion: "1", items: items)
    }

    func archiveTasks(_ items: [RemoteArchiveEntry]) async throws -> ArchiveListPage {
        guard !items.isEmpty else { return try await archives() }
        var grouped: [Int: [RemoteArchiveEntry]] = [:]
        var unknown: [RemoteArchiveEntry] = []
        for item in items {
            if let owner = taskOwners[item.taskRef], owner < clients.count {
                grouped[owner, default: []].append(item)
            } else {
                unknown.append(item)
            }
        }
        var wrote = false
        var firstError: Error?
        for (index, entries) in grouped {
            do {
                _ = try await clients[index].archiveTasks(entries)
                wrote = true
            } catch { firstError = firstError ?? error }
        }
        if !unknown.isEmpty {
            for client in clients {
                do {
                    _ = try await client.archiveTasks(unknown)
                    wrote = true
                    break
                } catch { firstError = firstError ?? error }
            }
        }
        guard wrote else { throw firstError ?? MonitorError.invalidEndpoint }
        return try await archives()
    }

    func unarchiveTask(_ taskRef: String) async throws -> ArchiveListPage {
        var wrote = false
        var unsupported = 0
        var firstError: Error?
        for (_, client) in orderedClients(for: taskRef) {
            do {
                _ = try await client.unarchiveTask(taskRef)
                wrote = true
            } catch {
                firstError = firstError ?? error
                if case MonitorError.server(404) = error { unsupported += 1 }
                if case MonitorError.server(405) = error { unsupported += 1 }
            }
        }
        if !wrote {
            if unsupported == clients.count { throw MonitorError.server(404) }
            throw firstError ?? MonitorError.invalidEndpoint
        }
        return try await archives()
    }

    func observations(filters: ObservationFilters, cursor: String?) async throws -> ObservationPage {
        if let first = clients.first {
            return try await first.observations(filters: filters, cursor: cursor)
        }
        throw MonitorError.invalidEndpoint
    }

    func observation(_ id: String, cursor: String?) async throws -> ObservationDetail {
        if let first = clients.first {
            return try await first.observation(id, cursor: cursor)
        }
        throw MonitorError.invalidEndpoint
    }

    func observationContext(_ id: String, cursor: String?) async throws -> ObservationContext {
        if let first = clients.first {
            return try await first.observationContext(id, cursor: cursor)
        }
        throw MonitorError.invalidEndpoint
    }

    func observationActivity(_ id: String, cursor: String?) async throws -> ObservationActivityPage {
        if let first = clients.first {
            return try await first.observationActivity(id, cursor: cursor)
        }
        throw MonitorError.incompatibleSchema
    }

    // MARK: - App updates

    func latestAppRelease() async throws -> AppReleaseInfo? {
        var order = Array(clients.indices)
        if let owner = releaseOwner, owner < clients.count {
            order.removeAll { $0 == owner }
            order.insert(owner, at: 0)
        }
        // A node without a release (404) or an unreachable node is silent here;
        // the manager ignores errors and simply keeps no pending update.
        for index in order {
            if let release = try? await clients[index].latestAppRelease(), let release {
                releaseOwner = index
                return release
            }
        }
        return nil
    }

    func downloadLatestApp(to destinationURL: URL) async throws {
        var order = Array(clients.indices)
        if let owner = releaseOwner, owner < clients.count {
            order.removeAll { $0 == owner }
            order.insert(owner, at: 0)
        }
        var firstError: Error?
        for index in order {
            do {
                try await clients[index].downloadLatestApp(to: destinationURL)
                return
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? MonitorError.invalidEndpoint
    }
}
