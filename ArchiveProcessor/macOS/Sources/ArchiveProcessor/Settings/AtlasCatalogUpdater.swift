import CryptoKit
import Foundation
import os
import ProcessorCore

/// Refreshes the built-in Historian's Atlas from a signed catalog when general privacy settings allow it.
final class AtlasCatalogUpdater: Sendable {
    static let bundledPublicKey: Curve25519.Signing.PublicKey? =
        (Bundle.main.object(forInfoDictionaryKey: "AtlasCatalogSigningPublicKey") as? String)
            .flatMap { Data(base64Encoded: $0) }
            .flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }

    static let lastCheckKey = "atlasCatalogLastRefreshDate"
    #if DEBUG
    static let remoteURLOverrideKey = "atlasCatalogRemoteURL"
    #endif
    static let defaultRemoteURL = URL(string:
        "https://raw.githubusercontent.com/charlesapetersen/Archive-Lab-Public/main/ArchiveProcessor/ProcessorCore/Sources/ProcessorCore/Resources/atlas-catalog.json"
    )!
    static let refreshInterval: TimeInterval = 24 * 60 * 60
    private static let retryInterval: TimeInterval = 15 * 60

    private enum RefreshOutcome {
        case installed, alreadyCurrent, failed
    }

    private struct SignedCatalog: Codable {
        let data: Data
        let signature: Data

        func catalog(verifiedBy key: Curve25519.Signing.PublicKey) throws -> AtlasCatalog? {
            guard key.isValidSignature(signature, for: data) else { return nil }
            return try AtlasCatalog.decodeAndValidate(data: data)
        }
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private let cacheURL: URL
    private let publicKey: Curve25519.Signing.PublicKey?
    private let allowsNetwork: @MainActor @Sendable () -> Bool
    private let session: URLSession
    private let refreshStarted = OSAllocatedUnfairLock(initialState: false)
    private let cacheLock = NSLock()

    init(publicKey: Curve25519.Signing.PublicKey? = AtlasCatalogUpdater.bundledPublicKey,
         allowsNetwork: @escaping @MainActor @Sendable () -> Bool,
         cacheURL: URL? = nil,
         configuration: URLSessionConfiguration = .ephemeral) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheURL = cacheURL ?? support
            .appendingPathComponent("ArchiveProcessor", isDirectory: true)
            .appendingPathComponent("atlas-catalog-cache.json")
        self.publicKey = publicKey
        self.allowsNetwork = allowsNetwork
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        self.session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// Loads a signed cache synchronously, then checks for a refresh when due.
    func bootstrapAndRefreshInBackground() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ARCHIVEPROC_HEADLESS"] == "1"
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        #endif
        guard publicKey != nil, refreshStarted.withLock({ started in
            guard !started else { return false }
            started = true
            return true
        }) else { return }
        _ = loadCachedIfNewer()
        Task.detached(priority: .utility) { [self] in
            let defaults = UserDefaults.standard
            while !Task.isCancelled {
                if let lastCheck = defaults.object(forKey: Self.lastCheckKey) as? Date {
                    let remaining = min(Self.refreshInterval, lastCheck.addingTimeInterval(Self.refreshInterval).timeIntervalSinceNow)
                    if remaining > 0 {
                        do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
                        continue
                    }
                }
                var url = Self.defaultRemoteURL
                #if DEBUG
                if let override = defaults.string(forKey: Self.remoteURLOverrideKey), let parsed = URL(string: override) {
                    url = parsed
                }
                #endif
                if !(await refreshIfStale(from: url)) {
                    do { try await Task.sleep(for: .seconds(Self.retryInterval)) } catch { return }
                }
            }
        }
    }

    @discardableResult
    func loadCachedIfNewer() -> Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let publicKey,
              let bytes = try? Data(contentsOf: cacheURL),
              let signed = try? JSONDecoder().decode(SignedCatalog.self, from: bytes),
              let catalog = try? signed.catalog(verifiedBy: publicKey),
              AtlasCatalog.shouldAccept(catalog, over: .current) else { return false }
        AtlasCatalog.install(catalog)
        return true
    }

    /// A verified check with no update also starts the normal refresh interval.
    @MainActor
    @discardableResult
    func refreshIfStale(from url: URL, defaults: UserDefaults = .standard, now: Date = Date()) async -> Bool {
        if let previous = defaults.object(forKey: Self.lastCheckKey) as? Date,
           (0..<Self.refreshInterval).contains(now.timeIntervalSince(previous)) { return true }
        guard await refresh(from: url) != .failed else { return false }
        defaults.set(now, forKey: Self.lastCheckKey)
        return true
    }

    @discardableResult
    func refreshNow(from url: URL) async -> Bool {
        await refresh(from: url) == .installed
    }

    /// The companion .sig contains the raw Ed25519 signature over the exact catalog bytes.
    private func refresh(from url: URL) async -> RefreshOutcome {
        #if !DEBUG
        guard url == Self.defaultRemoteURL else { return .failed }
        #endif
        guard let publicKey, url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return .failed }

        do {
            guard let signature = try await fetch(url.appendingPathExtension("sig")), signature.count == 64,
                  let data = try await fetch(url) else { return .failed }
            let signed = SignedCatalog(data: data, signature: signature)
            guard let catalog = try signed.catalog(verifiedBy: publicKey) else { return .failed }
            return try commitIfNewer(catalog: catalog, signed: signed)
        } catch {
            return .failed
        }
    }

    private func fetch(_ url: URL) async throws -> Data? {
        guard await allowsNetwork() else { return nil }
        var request = URLRequest(url: url)
        request.setValue("ArchiveProcessor", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200,
              !data.isEmpty else { return nil }
        return data
    }

    private func commitIfNewer(catalog: AtlasCatalog, signed: SignedCatalog) throws -> RefreshOutcome {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let current = AtlasCatalog.current
        let style = Date.ISO8601FormatStyle()
        if let incoming = try? style.parse(catalog.generatedAt),
           let installed = try? style.parse(current.generatedAt), incoming <= installed {
            return .alreadyCurrent
        }
        guard AtlasCatalog.shouldAccept(catalog, over: current) else { return .failed }
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(signed).write(to: cacheURL, options: .atomic)
        AtlasCatalog.install(catalog)
        return .installed
    }
}
