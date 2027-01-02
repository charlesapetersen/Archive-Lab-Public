import ProcessorCore
import XCTest

final class TagResponseParserTests: XCTestCase {
    func testGeneratedModelDatesKeepValidFieldsAndDiscardUnrepresentableYears() throws {
        let count = ProcessInfo.processInfo.environment["ARCHIVE_INPUT_FUZZ_LONG"] == "1" ? 2_048 : 64
        let seed: UInt64 = 0x50C3_0129
        var state = seed
        for index in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let year = 1800 + Int((state >> 32) % 250)
            let month = 1 + Int((state >> 48) % 12)
            let day = 1 + Int((state >> 56) % 28)
            let expected = String(format: "%04d-%02d-%02d", year, month, day)
            let value = index.isMultiple(of: 2) ? "\(year)" : "\" \(year) \""
            let valid = #"{"year": \#(value), "month": \#(month), "day": \#(day), "subject_tags": ["Letters"]}"#
            XCTAssertEqual(try XCTUnwrap(TagResponseParser.parse(valid)).machineDate, expected,
                           "seed \(seed), case \(index), \(valid)")

            let large = "\(index.isMultiple(of: 2) ? "-" : "")\(year)e\(20 + index % 100)"
            let invalid = #"{"year": \#(large), "subject_tags": ["Letters"]}"#
            let parsed = try XCTUnwrap(TagResponseParser.parse(invalid))
            XCTAssertNil(parsed.year, "seed \(seed), case \(index), \(invalid)")
            XCTAssertNil(parsed.machineDate, invalid)
            XCTAssertEqual(parsed.subjectTags, ["Letters"], invalid)
        }
    }

    func testOversizedNumericYearIsDiscarded() throws {
        let reply = #"{"year": 1e100, "subject_tags": ["Elections"]}"#
        let tags = try XCTUnwrap(TagResponseParser.parse(reply))

        XCTAssertNil(tags.year)
        XCTAssertNil(tags.machineDate)
        XCTAssertEqual(tags.subjectTags, ["Elections"])
    }

    func testOutOfRangeNumericDateComponentsAreDiscarded() throws {
        let outOfRange = ["-1e100", "9.223372036854776e18", "-9.223372036854778e18",
                          "9223372036854775808", "-9223372036854775809"]
        for value in outOfRange {
            let reply = #"{"year": \#(value), "month": \#(value), "day": \#(value)}"#
            let tags = try XCTUnwrap(TagResponseParser.parse(reply), value)

            XCTAssertNil(tags.year, value)
            XCTAssertNil(tags.month, value)
            XCTAssertNil(tags.day, value)
        }

        let reply = #"{"year": 1987, "month": 1e100, "day": 1e100}"#
        let tags = try XCTUnwrap(TagResponseParser.parse(reply))
        XCTAssertNil(tags.month)
        XCTAssertNil(tags.day)
        XCTAssertEqual(tags.machineDate, "1987")
    }

    func testMalformedModelMonthAndDayNeverBecomeFinderTags() throws {
        for (month, day) in [("Q3", "Box"), ("13", "Folder"), ("3 April", "Q3"), ("maybe March", "day 32")] {
            let reply = #"{"year": 1958, "month": "\#(month)", "day": "\#(day)", "subject_tags": ["Letters"]}"#
            let tags = try XCTUnwrap(TagResponseParser.parse(reply), reply)
            XCTAssertNil(tags.month, reply)
            XCTAssertNil(tags.day, reply)
            XCTAssertEqual(tags.allTags, ["1958", "Letters"], reply)
        }
    }

    func testModelDatePrecisionRequiresARealParentDate() throws {
        let replies: [(String, String?, String?)] = [
            (#"{"year":1958,"month":"Q3","day":15}"#, "1958", nil),
            (#"{"year":1958,"month":"February","day":29}"#, "1958-02", nil),
            (#"{"year":1960,"month":"February","day":29}"#, "1960-02-29", "Day 29"),
            (#"{"year":"1950s","month":"March","day":15}"#, "1950s", nil),
            (#"{"year":null,"month":"March","day":15}"#, nil, nil),
        ]
        for (reply, date, day) in replies {
            let tags = try XCTUnwrap(TagResponseParser.parse(reply), reply)
            XCTAssertEqual(tags.machineDate, date, reply)
            XCTAssertEqual(tags.day, day, reply)
            if date == nil { XCTAssertNil(tags.month, reply) }
        }

        let reply = try XCTUnwrap(UnifiedMetadata.parse(#"{"date":{"year":1958,"month":2,"day":29}}"#))
        let tags = UnifiedMetadata.tags(reply, vocabulary: [])
        XCTAssertEqual(tags.machineDate, "1958-02")
        XCTAssertNil(tags.day)
        XCTAssertNil(tags.authorNames)
        XCTAssertNil(tags.recipientNames)
        XCTAssertNil(tags.authorLocations)
        XCTAssertNil(tags.recipientLocations)
    }

    func testExactIntegerBoundsKeepTheirValue() throws {
        for value in [Int.min, Int.max] {
            let tags = try XCTUnwrap(TagResponseParser.parse(#"{"year": \#(value)}"#))
            XCTAssertEqual(tags.year, String(value))
        }
    }

    func testNumericAndStringDatesKeepTheirNormalization() throws {
        let replies = [
            #"{"year": 1987, "month": 3, "day": 15}"#,
            #"{"year": 1987.75, "month": 3.75, "day": 15.75}"#,
            #"{"year": " 1987 ", "month": "03 March", "day": "Day 15"}"#,
            #"{"year": 1987, "month": "march", "day": "day 15"}"#,
        ]
        for reply in replies {
            let tags = try XCTUnwrap(TagResponseParser.parse(reply), reply)

            XCTAssertEqual(tags.year, "1987", reply)
            XCTAssertEqual(tags.month, "3 March", reply)
            XCTAssertEqual(tags.day, "Day 15", reply)
            XCTAssertEqual(tags.machineDate, "1987-03-15", reply)
        }
    }
}
