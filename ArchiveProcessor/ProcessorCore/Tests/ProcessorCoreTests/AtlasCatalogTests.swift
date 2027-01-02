import Foundation
import ProcessorCore
import XCTest

final class AtlasCatalogTests: XCTestCase {
    override func tearDown() {
        AtlasCatalog.install(nil)
        super.tearDown()
    }

    func testBundledCatalogLoadsExpandedHistoriansAtlas() {
        let catalog = AtlasCatalog.bundled
        XCTAssertEqual(catalog.schemaVersion, AtlasCatalog.supportedSchemaVersion)
        XCTAssertGreaterThan(catalog.atlasStrataCount, 500)
        XCTAssertGreaterThan(catalog.languages.broaderExamples.count, 20)
        XCTAssertGreaterThan(catalog.scripts.measured.count, 25)
        XCTAssertGreaterThanOrEqual(catalog.localModels.count, 7)
        let ovis = catalog.localModel(id: "ATH-MaaS/OvisOCR3")
        XCTAssertEqual(ovis?.printedNES, 91.75)
        XCTAssertEqual(ovis?.typewrittenNES, 95.46)
        let measurements = catalog.readingMeasurements ?? []
        XCTAssertGreaterThan(measurements.count, 5)
        XCTAssertNotNil(measurements.first { $0.id == "qwen3.6-27b" })
        XCTAssertGreaterThan(catalog.cloudTokenRates?.count ?? 0, 5)
        XCTAssertEqual(catalog.readQualityCutoffs.routeCuts["lightonocr-3-4b-mlx8"], 0.6481)
        XCTAssertEqual(catalog.readQualityCutoffs.visionFlagBelow, 0.9815, accuracy: 0.0001)
    }

    func testGeneralistRoutingScoresFollowTheSameMacMeasurements() throws {
        let catalog = AtlasCatalog.bundled
        let routes = ["qwen3.5-9b-mlx4", "ovisocr3-bf16", "lightonocr-3-4b-mlx8", "qwen3-vl-8b-mlx4"]
        let entries = try routes.map { route in try XCTUnwrap(catalog.localModel(benchmarkRouteID: route)) }
        for entry in entries {
            let route = entry.benchmarkRouteID
            XCTAssertTrue(entry.hasComparableMacScore)
            if route != "ovisocr3-bf16" {
                let measure = try XCTUnwrap(catalog.readingMeasurements?.first { $0.id == route })
                XCTAssertEqual(measure.figures["overall"]?["strict"], .number(entry.overallNES))
                XCTAssertEqual(measure.time?["per_unit_s"], .number(entry.secondsPerPage))
            }
        }
        var query = AtlasLocalModelRouter.Query(languages: ["en"], scripts: ["latin"], kinds: [.printed],
                                                memoryGB: 24, installedModelIDs: Set(entries.map(\.id)))
        query.installedOnly = true
        let ranked = AtlasLocalModelRouter.recommend(for: query, catalog: catalog)
        XCTAssertEqual(ranked.map(\.model.benchmarkRouteID), routes)
    }

    func testLanguageSamplesDiscloseLimitedEvidence() throws {
        let catalog = AtlasCatalog.bundled
        XCTAssertTrue(catalog.measuredScriptSet.contains("Lyci"))
        for code in ["syc", "haw", "xh", "zu", "mi", "su", "ty"] {
            XCTAssertGreaterThan(catalog.languages.strataCounts[code] ?? 0, 0, code)
        }
        XCTAssertTrue(catalog.limitedLanguageSet.contains("id"))
        XCTAssertTrue(try XCTUnwrap(catalog.sampleNote(forLanguage: "id")).contains("Small specimens"))
        XCTAssertTrue(try XCTUnwrap(catalog.sampleNote(forLanguage: "ka")).contains("Tier 2"))
        XCTAssertTrue(try XCTUnwrap(catalog.sampleNote(forLanguage: "dak")).contains("Local runs only"))
    }

    func testDecodeAndValidateRejectsBadChecksumAndSchema() throws {
        let validData = try JSONEncoder().encode(AtlasCatalog.bundled)
        let goodHash = AtlasCatalog.sha256Hex(of: validData)
        let decoded = try AtlasCatalog.decodeAndValidate(data: validData, expectedBytesSHA256: goodHash)
        XCTAssertEqual(decoded.catalogVersion, AtlasCatalog.bundled.catalogVersion)

        XCTAssertThrowsError(
            try AtlasCatalog.decodeAndValidate(data: validData, expectedBytesSHA256: String(repeating: "0", count: 64))
        ) { error in
            guard case AtlasCatalog.ValidationError.checksumMismatch = error else {
                return XCTFail("Expected checksumMismatch, got \(error)")
            }
        }

        var rawObject = try XCTUnwrap(JSONSerialization.jsonObject(with: validData) as? [String: Any])
        rawObject["schemaVersion"] = 999
        let badSchemaData = try JSONSerialization.data(withJSONObject: rawObject)
        XCTAssertThrowsError(try AtlasCatalog.decodeAndValidate(data: badSchemaData)) { error in
            guard case AtlasCatalog.ValidationError.unsupportedSchemaVersion(999) = error else {
                return XCTFail("Expected unsupportedSchemaVersion(999), got \(error)")
            }
        }
        // Missing checksum when required is rejected
        XCTAssertThrowsError(
            try AtlasCatalog.decodeAndValidate(data: validData, expectedBytesSHA256: nil, requireChecksum: true)
        )

        var malformedDigest = try XCTUnwrap(JSONSerialization.jsonObject(with: validData) as? [String: Any])
        malformedDigest["sha256"] = "invalid"
        let badDigest = try JSONSerialization.data(withJSONObject: malformedDigest)
        XCTAssertThrowsError(try AtlasCatalog.decodeAndValidate(data: badDigest))

        // Out-of-range read-quality cutoff is rejected
        var badCutObj = try XCTUnwrap(JSONSerialization.jsonObject(with: validData) as? [String: Any])
        badCutObj["readQualityCutoffs"] = [
            "visionFlagBelow": -1.0,
            "newspaperRegionCut": 0.45,
            "newspaperWholeCut": 0.20,
            "routeCuts": [:],
        ]
        let badCutData = try JSONSerialization.data(withJSONObject: badCutObj)
        XCTAssertThrowsError(try AtlasCatalog.decodeAndValidate(data: badCutData))
    }

    func testCatalogPriceUnitsAndPromotionExpiry() throws {
        let catalog = AtlasCatalog.bundled
        let pageRate = try XCTUnwrap(catalog.cloudPageRates?.first { $0.provider == "mistral" })
        XCTAssertEqual(pageRate.modelID, "mistral-ocr-latest")
        XCTAssertEqual(pageRate.perPageUSD, 0.004)
        XCTAssertFalse(catalog.cloudTokenRates?.contains { $0.provider == "mistral" } ?? true)
        let expiry = try Date.ISO8601FormatStyle().parse("2027-01-01T00:00:00Z")
        for (model, input, output) in [("gemini-3.8-flash", 1.50, 7.50), ("google/gemini-3.8-flash", 1.65, 8.25)] {
            let rate = try XCTUnwrap(catalog.cloudTokenRates?.first { $0.modelID == model })
            let promo = rate.effectiveRates(at: expiry.addingTimeInterval(-1))
            let standard = rate.effectiveRates(at: expiry)
            XCTAssertEqual(promo.input, input / 2)
            XCTAssertEqual(promo.output, output / 2)
            XCTAssertEqual(standard.input, input)
            XCTAssertEqual(standard.output, output)
        }
    }

    func testCatalogAcceptanceBoundsTimestampAndAllowsRetractions() throws {
        let base = AtlasCatalog.bundled
        let style = Date.ISO8601FormatStyle()
        let now = try style.parse(base.generatedAt).addingTimeInterval(60)

        func catalog(date: Date, strata: Int) throws -> AtlasCatalog {
            let bytes = try JSONEncoder().encode(base)
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            document["generatedAt"] = style.format(date)
            document["atlasStrataCount"] = strata
            return try AtlasCatalog.decodeAndValidate(data: JSONSerialization.data(withJSONObject: document))
        }

        XCTAssertFalse(AtlasCatalog.shouldAccept(base, over: base, now: now))
        let valid = try catalog(date: now, strata: base.atlasStrataCount)
        XCTAssertTrue(AtlasCatalog.shouldAccept(valid, over: base, now: now))
        let future = try catalog(date: now.addingTimeInterval(24 * 60 * 60 + 1), strata: base.atlasStrataCount)
        XCTAssertFalse(AtlasCatalog.shouldAccept(future, over: base, now: now))
        let regressed = try catalog(date: now, strata: base.atlasStrataCount - 1)
        XCTAssertTrue(AtlasCatalog.shouldAccept(regressed, over: base, now: now))
        XCTAssertNoThrow(try AtlasCatalog.fallbackBuiltIn.validate())
    }
}
