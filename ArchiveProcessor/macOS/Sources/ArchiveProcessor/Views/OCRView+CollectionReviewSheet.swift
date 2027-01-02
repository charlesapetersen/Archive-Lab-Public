import SwiftUI

// MARK: - Collection Review Sheet

struct CollectionReviewSheet: View {
    @ObservedObject var processor: OCRProcessor
    @State private var localHistory = ReviewUndoHistory()
    @FocusState private var focusedName: Int?
    @State private var selectedIndex: Int = 0

    private var history: ReviewUndoHistory {
        processor.collectionNameReview?.history ?? localHistory
    }

    private var items: [CollectionReviewItem] {
        processor.collectionReviewItems
    }

    private var hasBoxes: Bool {
        !items.isEmpty
    }

    private var clampedIndex: Int {
        guard !items.isEmpty else { return 0 }
        return min(max(0, selectedIndex), items.count - 1)
    }

    /// Number of distinct collections represented by the current box names (at least 1 when boxes exist).
    private var distinctCollectionCount: Int {
        guard hasBoxes else { return 1 }
        let names = Set(items.map { item -> String in
            let current = (processor.collectionReviewName(for: item.fileURL) ?? item.collectionName)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return current.isEmpty ? "Box \(item.fileIndex + 1)" : current
        })
        return max(1, names.count)
    }

    private var countBadgeText: String {
        guard hasBoxes else { return "1 collection" }
        let collections = "\(distinctCollectionCount) collection\(distinctCollectionCount == 1 ? "" : "s")"
        if items.count != distinctCollectionCount {
            return "\(collections) · \(items.count) box\(items.count == 1 ? "" : "es")"
        }
        return collections
    }

    /// Number of active files assigned to each box index (matching filing order, excluding removed pages).
    private func fileCount(forBoxAt index: Int) -> Int? {
        guard items.indices.contains(index) else { return nil }
        let activePaths: [String] = processor.collectionNameReview?.proposal?.sourcePaths
            ?? processor.jobs.filter { $0.status != .removed && !processor.removedSourceURLs.contains($0.sourceURL) }
                .map { $0.sourceURL.standardizedFileURL.path }
        guard !activePaths.isEmpty else { return nil }
        let activePositions = items.map { item in
            activePaths.firstIndex(of: item.fileURL.standardizedFileURL.path)
        }
        guard let currentPos = activePositions[index] else { return nil }
        let start = index == 0 ? 0 : currentPos
        let nextPos = activePositions.dropFirst(index + 1).compactMap { $0 }.first ?? activePaths.count
        return max(1, nextPos - start)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if hasBoxes {
                boxesBody
            } else {
                noBoxesBody
            }

            Divider()
            footer
        }
        .frame(minWidth: 760, idealWidth: 1040, maxWidth: .infinity,
               minHeight: hasBoxes ? 540 : 280, idealHeight: hasBoxes ? 720 : 340, maxHeight: .infinity)
        .onChange(of: items.count) { _, newCount in
            if selectedIndex >= newCount { selectedIndex = max(0, newCount - 1) }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Review Collection Names")
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text(countBadgeText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                        .accessibilityIdentifier("ap.collectionReview.countBadge")
                }
                if hasBoxes {
                    Text("Verify and edit each box's collection name before filing. Files following a box are organized into its collection.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No box labels were identified. Enter a name for this collection.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var boxesBody: some View {
        if items.count > 1 {
            HStack(spacing: 0) {
                collectionSidebar
                    .frame(width: 280)
                Divider()
                detailPane(for: items[clampedIndex], index: clampedIndex)
            }
        } else if let only = items.first {
            detailPane(for: only, index: 0)
        }
    }

    private var collectionSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Collections (\(distinctCollectionCount))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(items.count) boxes")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let currentName = processor.collectionReviewName(for: item.fileURL) ?? item.collectionName
                        let valid = CollectionSegmenter.isFilingName(currentName)
                        let isSelected = index == clampedIndex
                        Button {
                            selectBox(index)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: valid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.callout)
                                    .foregroundStyle(valid ? Color.green : Color.orange)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(currentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                         ? "Untitled collection" : currentName)
                                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(currentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                                         ? .secondary : .primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    HStack(spacing: 4) {
                                        Text("Box \(index + 1)")
                                        if let count = fileCount(forBoxAt: index) {
                                            Text("·")
                                            Text("\(count) file\(count == 1 ? "" : "s")")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    Text(item.fileName)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                                                  lineWidth: isSelected ? 1.5 : 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("ap.collectionReview.item.\(index + 1)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(10)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("ap.collectionReview.sidebar")
    }

    private func detailPane(for item: CollectionReviewItem, index: Int) -> some View {
        VStack(spacing: 12) {
            ReviewLabelPhoto(url: item.fileURL, rotationDegrees: item.rotationDegrees)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Box \(index + 1) of \(items.count)")
                        .font(.subheadline.weight(.semibold))
                    Text(item.fileName)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.fileName)
                    if let count = fileCount(forBoxAt: index) {
                        Text("· \(count) file\(count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if items.count > 1 {
                        Button("Previous") {
                            selectBox(max(0, clampedIndex - 1))
                        }
                        .disabled(clampedIndex == 0)
                        .accessibilityIdentifier("ap.collectionReview.previous")
                        Button("Next") {
                            selectBox(min(items.count - 1, clampedIndex + 1))
                        }
                        .disabled(clampedIndex >= items.count - 1)
                        .accessibilityIdentifier("ap.collectionReview.next")
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Collection Name")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    CollectionNameField(
                        prompt: "Collection name",
                        name: nameBinding(for: item.fileURL, fallback: item.collectionName),
                        history: history,
                        focus: $focusedName,
                        fieldID: item.fileIndex
                    )
                    .id(item.fileIndex)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )
        }
        .padding(14)
    }

    private var noBoxesBody: some View {
        VStack {
            Spacer()
            VStack(alignment: .leading, spacing: 10) {
                Label("Collection Name", systemImage: "folder")
                    .font(.headline)
                CollectionNameField(
                    prompt: "Enter collection name",
                    name: nameBinding(for: nil, fallback: processor.noBoxCollectionName),
                    history: history,
                    focus: $focusedName,
                    fieldID: -1
                )
                let count = processor.collectionNameReview?.proposal?.sourcePaths.count ?? processor.jobs.count
                Text("All \(count) files will be organized into this collection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(18)
            .frame(maxWidth: 460, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if hasBoxes {
                Text("\(distinctCollectionCount) collection\(distinctCollectionCount == 1 ? "" : "s") · \(items.count) box\(items.count == 1 ? "" : "es")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("Return Ends Editing · ⌘Z Undo · ⇧⌘Z Redo · ⌘. Stop")
                .font(.caption)
                .foregroundStyle(.secondary)
            ReviewUndoButtons(history: history, usesKeyboardShortcuts: focusedName == nil)
            ReviewStopButton(processor: processor)
            Button("Confirm and Organize") {
                history.finishFieldEdit()
                processor.confirmCollectionReview()
            }
            .prominentButtonStyle()
            .controlSize(.large)
            .disabled(!processor.canConfirmCollectionReview)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func selectBox(_ index: Int) {
        history.finishFieldEdit()
        focusedName = nil
        selectedIndex = index
    }

    private func nameBinding(for source: URL?, fallback: String) -> Binding<String> {
        let processor = processor
        let proposal = processor.collectionNameReview?.proposal
        let automaticInput = processor.automaticReview?.choices
        return Binding(
            get: { [weak processor] in processor?.collectionReviewName(for: source) ?? fallback },
            set: { [weak processor] in
                processor?.setCollectionReviewName($0, for: source, proposal: proposal, automaticInput: automaticInput)
            }
        )
    }
}

private struct CollectionNameField: View {
    let prompt: String
    @Binding var name: String
    let history: ReviewUndoHistory
    let focus: FocusState<Int?>.Binding
    let fieldID: Int

    private var editKey: String { "collection-name-\(fieldID)" }

    private var text: Binding<String> {
        Binding(
            get: { name },
            set: { value in
                history.beginFieldEdit(editKey, $name, onReplay: {})
                name = value
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .focused(focus, equals: fieldID)
                .onChange(of: focus.wrappedValue) { previous, current in
                    if previous == fieldID, current != fieldID { history.finishFieldEdit(editKey) }
                }
                .onDisappear { history.finishFieldEdit(editKey) }
                .onSubmit {
                    if CollectionSegmenter.isFilingName(name) {
                        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    history.finishFieldEdit(editKey)
                    focus.wrappedValue = nil
                }
            if !CollectionSegmenter.isFilingName(name) {
                Text("Enter one folder name. Slashes, colons, . and .. are reserved.")
                    .accessibilityIdentifier("ap.collectionName.invalid")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}
