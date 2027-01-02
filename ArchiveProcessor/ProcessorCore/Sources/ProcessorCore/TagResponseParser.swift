import Foundation
import ArchiveCore

public enum TagResponseParser {
    /// nil when the reply holds no JSON object, or one with neither `subject_tags` nor `year` (W49.proc-fix-s042: a
    /// failed call, not an answer).
    public static func parse(_ raw: String, vocabulary: [String] = []) -> GeneratedTags? {
        // Extract JSON from the response (model may wrap in markdown code fences)
        var jsonStr = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if jsonStr.hasPrefix("```") {
            let lines = jsonStr.components(separatedBy: .newlines)
            jsonStr = lines.dropFirst().dropLast().joined(separator: "\n")
        }
        // Find JSON object
        if let start = jsonStr.firstIndex(of: "{"), let end = jsonStr.lastIndex(of: "}"), start <= end {
            jsonStr = String(jsonStr[start...end])
        }

        guard let data = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["subject_tags"] != nil || json["year"] != nil else {
            return nil   // no JSON, or JSON that is not tags (an `{"error": …}` body with a 200)
        }

        var tags = GeneratedTags()
        // Coerce year/month/day: models frequently return these as JSON numbers, not strings.
        tags.year = GeneratedTags.stringField(json["year"])
        if let year = tags.year.flatMap(Int.init), ArchiveDate(year: year) != nil,
           let rawMonth = GeneratedTags.stringField(json["month"]) {
            let number = DocumentTags.parseMonth(rawMonth)?.number ?? Int(rawMonth)
                ?? GeneratedTags.englishMonthNames.firstIndex {
                    $0.caseInsensitiveCompare(rawMonth) == .orderedSame
                }.map { $0 + 1 }
            if let month = number, let token = GeneratedTags.monthTag(month) {
                tags.month = token
                if let rawDay = GeneratedTags.stringField(json["day"]),
                   let day = DocumentTags.parseDay(rawDay) ?? Int(rawDay),
                   ArchiveDate(year: year, month: month, day: day) != nil {
                    tags.day = "Day \(day)"
                }
            }
        }
        tags.dateUncertain = json["date_uncertain"] as? Bool ?? false
        // Enforce both the upper bound and, when configured, the controlled vocabulary. The prompt is
        // advisory; models can still invent values or alter case/spacing, so canonicalize at this boundary.
        // W44.reocr-spec: Poor OCR is a person's flag, even if a configured vocabulary includes it.
        // Filter before the cap so it cannot displace a legitimate subject, and again after canonicalization.
        func isPoorFlag(_ value: String) -> Bool {
            isSameTag(value.trimmingCharacters(in: .whitespacesAndNewlines), DocumentTags.poorOCRTag)
        }
        tags.subjectTags = ControlledVocabulary.enforce(
            (json["subject_tags"] as? [String] ?? []).filter { !isPoorFlag($0) }, vocabulary: vocabulary)
            .filter { !isPoorFlag($0) }
        // The unstructured year remains a model-controlled tag position.
        if let year = tags.year, isPoorFlag(year) { tags.year = nil }
        tags.format = json["format"] as? String
        (tags.authorName, tags.authorNames) = nameField(json["author_name"])
        (tags.recipientName, tags.recipientNames) = nameField(json["recipient_name"])
        (tags.authorLocation, tags.authorLocations) = nameField(json["author_location"])
        (tags.recipientLocation, tags.recipientLocations) = nameField(json["recipient_location"])
        tags.publicationName = json["publication_name"] as? String
        return tags
    }

    /// Keep a scalar as one entry. For a list, retain the entry boundaries as well as the display string.
    private static func nameField(_ value: Any?) -> (String?, [String]?) {
        if let scalar = value as? String { return (scalar, nil) }
        guard let list = value as? [Any] else { return (nil, nil) }
        let entries = list.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return entries.isEmpty ? (nil, nil) : (entries.joined(separator: "; "), entries)
    }
}
