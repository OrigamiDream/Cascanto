import AppKit

enum ProjectFolder {
    // Only an explicit first save needs access to Documents. Check again each
    // time because a folder can be moved or its permissions can change.
    static func prepare(in documents: URL) throws -> URL {
        let directory = documents.appending(component: "Cascanto", directoryHint: .isDirectory)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard manager.isReadableFile(atPath: directory.path), manager.isWritableFile(atPath: directory.path),
            manager.isExecutableFile(atPath: directory.path)
        else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return directory
    }

    @MainActor static func saveDirectory(in documents: URL) -> URL {
        while true {
            do {
                return try prepare(in: documents)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Can’t use Documents/Cascanto"
                switch (error as? CocoaError)?.code {
                case .fileReadNoPermission, .fileWriteNoPermission:
                    alert.informativeText = """
                        Check that you can write to this folder. If macOS denied access, turn on Documents Folder \
                        for Cascanto in System Settings → Privacy & Security → Files & Folders.
                        """
                case .fileWriteFileExists:
                    alert.informativeText = """
                        A file named Cascanto is already in Documents. Move or rename it to create the project folder.
                        """
                default:
                    alert.informativeText = error.localizedDescription
                }
                alert.addButton(withTitle: "Save Elsewhere…")
                alert.addButton(withTitle: "Try Again")
                if alert.runModal() != .alertSecondButtonReturn {
                    // AppKit may otherwise remember the same inaccessible folder.
                    return .homeDirectory
                }
            }
        }
    }
}
