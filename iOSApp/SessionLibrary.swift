import Foundation
import ReflexValidationCore

/// Files are private to this app's Documents subdirectory. Sharing is an explicit user action.
/// Revised 25 Oct 2026: fixes the M1 compile error (setResourceValues on a `let` URL);
/// complete-unless-open protection so a save that starts before the phone locks can finish;
/// duplicate session IDs refused instead of silently overwritten; newest first.
final class SessionLibrary {
    private let directory: URL

    init() throws {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw LibraryError.noDocuments
        }
        var dir = documents.appendingPathComponent("ReflexValidationSessions", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try dir.setResourceValues(resourceValues)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                              ofItemAtPath: dir.path)
        #endif
        directory = dir
    }

    func list() throws -> [URL] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])
            .filter { $0.lastPathComponent.hasSuffix("." + SessionIO.fileExtension) }
        func created(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast }
        return urls.sorted { created($0) > created($1) }
    }

    func url(for session: ValidationSession) -> URL {
        let safe = session.id.replacingOccurrences(of: "[^a-zA-Z0-9-]", with: "_", options: .regularExpression)
        return directory.appendingPathComponent("\(safe).\(SessionIO.fileExtension)")
    }

    /// Never overwrites: a session ID already in the library is refused (prevents double counting).
    func save(_ session: ValidationSession) throws -> URL {
        let target = url(for: session)
        guard !FileManager.default.fileExists(atPath: target.path) else { throw LibraryError.duplicate(session.id) }
        try SessionIO.write(session, to: target)        // complete-unless-open protection on iOS
        return target
    }

    /// Last-resort write of data that failed validation, so a capture is never lost silently.
    func quarantine(_ data: Data, name: String) throws -> URL {
        let q = directory.appendingPathComponent("quarantine", isDirectory: true)
        try FileManager.default.createDirectory(at: q, withIntermediateDirectories: true)
        let target = q.appendingPathComponent("\(name)-\(UUID().uuidString).json")
        #if os(iOS)
        try data.write(to: target, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try data.write(to: target, options: .atomic)
        #endif
        return target
    }

    func load(_ url: URL) throws -> ValidationSession { try SessionIO.read(from: url) }

    func remove(_ url: URL) throws { try FileManager.default.removeItem(at: url) }
}

enum LibraryError: Error, LocalizedError {
    case noDocuments, duplicate(String)
    var errorDescription: String? {
        switch self {
        case .noDocuments: return "No Documents directory"
        case let .duplicate(id): return "Session \(id.prefix(8)) is already in the library"
        }
    }
}
