#if DEBUG
import CryptoKit
import Foundation
import os
import ProcessorCore
import XCTest

@MainActor
final class AtlasCatalogUpdaterTests: XCTestCase {
    func testSignedRefreshAndOfflineCache() async throws {
        try await withFixture { remote, cache, configuration in
            let key = Curve25519.Signing.PrivateKey()
            let updater = AtlasCatalogUpdater(publicKey: key.publicKey, allowsNetwork: { true },
                                              cacheURL: cache, configuration: configuration)
            let file = URL(fileURLWithPath: remote.path)
            let incoming = try catalogData()
            try incoming.write(to: file)
            let signatureURL = file.appendingPathExtension("sig")
            let missingSignature = await updater.refreshNow(from: remote)
            XCTAssertFalse(missingSignature)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))

            let signature = try key.signature(for: incoming)
            try signature.write(to: signatureURL)
            let accepted = await updater.refreshNow(from: remote)
            XCTAssertTrue(accepted)
            XCTAssertEqual(AtlasCatalog.current.catalogVersion, "fixture")

            try FileManager.default.removeItem(at: file)
            let offline = await updater.refreshNow(from: remote)
            XCTAssertFalse(offline)
            XCTAssertEqual(AtlasCatalog.current.catalogVersion, "fixture")
            AtlasCatalog.install(nil)
            XCTAssertTrue(updater.loadCachedIfNewer())
            XCTAssertEqual(AtlasCatalog.current.catalogVersion, "fixture")

            // Loading an older cache written by a previous app build must fall back to bundled data.
            AtlasCatalog.install(nil)
            let legacy = ["data": incoming.base64EncodedString(), "sha256": AtlasCatalog.sha256Hex(of: incoming)]
            try JSONEncoder().encode(legacy).write(to: cache)
            XCTAssertFalse(updater.loadCachedIfNewer())
            XCTAssertEqual(AtlasCatalog.current, .bundled)
        }
    }

    func testFailedCheckCanRetryAndAValidUnchangedCatalogStartsTheNormalInterval() async throws {
        try await withFixture { remote, cache, configuration in
            let (defaults, name) = ThrowawayDefaults.make("atlas-retry")
            defer { ThrowawayDefaults.discard(name) }
            let key = Curve25519.Signing.PrivateKey()
            let updater = AtlasCatalogUpdater(publicKey: key.publicKey, allowsNetwork: { true },
                                              cacheURL: cache, configuration: configuration)
            let start = Date()
            let failed = await updater.refreshIfStale(from: remote, defaults: defaults, now: start)
            XCTAssertFalse(failed)
            XCTAssertNil(defaults.object(forKey: AtlasCatalogUpdater.lastCheckKey))

            let file = URL(fileURLWithPath: remote.path)
            let incoming = try catalogData()
            try incoming.write(to: file)
            try key.signature(for: incoming).write(to: file.appendingPathExtension("sig"))
            let retried = await updater.refreshIfStale(from: remote, defaults: defaults, now: start)
            XCTAssertTrue(retried)
            XCTAssertEqual(defaults.object(forKey: AtlasCatalogUpdater.lastCheckKey) as? Date, start)
            XCTAssertEqual(AtlasCatalog.current.atlasStrataCount, AtlasCatalog.bundled.atlasStrataCount - 1)

            let next = start.addingTimeInterval(AtlasCatalogUpdater.refreshInterval)
            let unchanged = await updater.refreshIfStale(from: remote, defaults: defaults, now: next)
            XCTAssertTrue(unchanged)
            XCTAssertEqual(defaults.object(forKey: AtlasCatalogUpdater.lastCheckKey) as? Date, next)
            let requestCount = AtlasResponseFixture.requests.withLock { $0 }
            _ = await updater.refreshIfStale(from: remote, defaults: defaults, now: next.addingTimeInterval(1))
            XCTAssertEqual(AtlasResponseFixture.requests.withLock { $0 }, requestCount)
        }
    }

    func testNetworkRequiresKeyAndPrivacyPermission() async throws {
        try await withFixture { remote, cache, configuration in
            let key = Curve25519.Signing.PrivateKey()
            let withoutKey = AtlasCatalogUpdater(publicKey: nil, allowsNetwork: { true },
                                                 cacheURL: cache, configuration: configuration)
            let staysOnMac = AtlasCatalogUpdater(publicKey: key.publicKey, allowsNetwork: { false },
                                                 cacheURL: cache, configuration: configuration)
            let unconfigured = await withoutKey.refreshNow(from: remote)
            let privateMode = await staysOnMac.refreshNow(from: remote)
            XCTAssertFalse(unconfigured)
            XCTAssertFalse(privateMode)
            XCTAssertEqual(AtlasResponseFixture.requests.withLock { $0 }, 0)
        }
    }

    func testRefreshAndCacheRequireSignatureOfExactBytes() async throws {
        try await withFixture { remote, cache, configuration in
            let key = Curve25519.Signing.PrivateKey()
            let updater = AtlasCatalogUpdater(publicKey: key.publicKey, allowsNetwork: { true },
                                              cacheURL: cache, configuration: configuration)
            let bytes = try catalogData()
            let staleSignature = try key.signature(for: Data("another catalog revision".utf8))
            let file = URL(fileURLWithPath: remote.path)
            try bytes.write(to: file)
            try staleSignature.write(to: file.appendingPathExtension("sig"))
            let rejected = await updater.refreshNow(from: remote)
            XCTAssertFalse(rejected)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))

            try JSONEncoder().encode(["data": bytes, "signature": staleSignature]).write(to: cache)
            XCTAssertFalse(updater.loadCachedIfNewer())
            XCTAssertEqual(AtlasCatalog.current, .bundled)
        }
    }

    func testRedirectDelegateDeclinesAlternateDestinations() async throws {
        let source = try XCTUnwrap(URL(string: "https://atlas.test/atlas.json.sig"))
        let destination = try XCTUnwrap(URL(string: "https://mirror.test/atlas.json.sig"))
        let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: 302, httpVersion: nil,
                                                     headerFields: ["Location": destination.absoluteString]))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: destination)
        let redirected = await AtlasCatalogUpdater.NoRedirects().urlSession(
            session, task: session.dataTask(with: source), willPerformHTTPRedirection: response, newRequest: request
        )
        XCTAssertNil(redirected)
    }

    private func catalogData() throws -> Data {
        let base = AtlasCatalog.bundled
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
        let style = Date.ISO8601FormatStyle()
        catalog["catalogVersion"] = "fixture"
        catalog["atlasStrataCount"] = base.atlasStrataCount - 1
        catalog["generatedAt"] = style.format(try style.parse(base.generatedAt).addingTimeInterval(1))
        return try JSONSerialization.data(withJSONObject: catalog)
    }

    private func withFixture(_ run: (URL, URL, URLSessionConfiguration) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            AtlasCatalog.install(nil)
            try? FileManager.default.removeItem(at: root)
        }
        var remote = URLComponents()
        remote.scheme = "https"
        remote.host = "atlas.test"
        remote.path = root.appendingPathComponent("catalog.json").path
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AtlasResponseFixture.self]
        AtlasResponseFixture.requests.withLock { $0 = 0 }
        try await run(try XCTUnwrap(remote.url), root.appendingPathComponent("cache.json"), config)
    }
}

private final class AtlasResponseFixture: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: 0)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "atlas.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.withLock { $0 += 1 }
        do {
            guard let url = request.url,
                  request.value(forHTTPHeaderField: "User-Agent") == "ArchiveProcessor",
                  request.value(forHTTPHeaderField: "Accept-Language") == "en",
                  request.value(forHTTPHeaderField: "Authorization") == nil,
                  request.value(forHTTPHeaderField: "Cookie") == nil,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: url.path))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
#endif
