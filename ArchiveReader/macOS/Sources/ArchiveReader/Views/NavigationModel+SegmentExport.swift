import Foundation

extension NavigationModel {
    var canPrepareCombinedSegments: Bool {
        !showingSegmentExport && segmentExportPreparation == nil
            && workspaceRoots.contains(where: { $0.store.root != nil })
            && selectionAllSegmentPDFs
    }

    func segmentExportArchive(for selected: [ArchiveFile]) -> WorkspaceArchive? {
        var owner: WorkspaceArchive?
        for file in selected {
            guard let archive = workspaceArchive(containingPath: file.path), archive.store.root != nil else {
                return nil
            }
            if let existing = owner, existing.store !== archive.store { return nil }
            owner = archive
        }
        return owner
    }

    func prepareCombinedSegments() {
        guard canPrepareCombinedSegments else { return }
        let selected = selectedFiles
        guard let owner = segmentExportArchive(for: selected), let root = owner.store.root else {
            segmentExportError = "Select PDF segments from one archive folder at a time to export a combined PDF."
            showingSegmentExport = true
            return
        }
        let ownerStore = owner.store
        let files = owner.library.files
        let adopted = owner.library.usesCatalogue
        let protecting = zoteroProtectedFolders(selected)
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try SegmentPDFExport.prepare(selected, within: files, root: root,
                                         adopted: adopted, protectedFolders: protecting)
        }
        segmentExportPreparation = (id, task)
        showingSegmentExport = true
        Task { [weak self] in
            let result = await task.result
            guard let self, segmentExportPreparation?.id == id else { return }
            segmentExportPreparation = nil
            switch result {
            case .success(let draft):
                guard ownerStore.root == root else {
                    segmentExportError = "The archive folder changed. Select the segments again."
                    return
                }
                segmentExport = draft
            case .failure(let error):
                segmentExportError = error.localizedDescription
            }
        }
    }

    func dismissSegmentExport() {
        segmentExportPreparation?.task.cancel()
        segmentExportPreparation = nil
        segmentExport = nil
        segmentExportError = nil
    }

    func reportSegmentExport(_ message: String) {
        statusMessage = message
        if !message.isEmpty { announce(message) }
    }
}
