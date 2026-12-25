import Foundation

/// Saves reviews apart from the document library, so neither file's format constrains the other.
/// Notes about coworkers are private: deleting a review also removes it from recovery copies.
public actor ReviewStore {
    public let directory: URL
    private let encoder = JSONEncoder()
    private var file: URL { directory.appendingPathComponent("reviews.json") }
    private var backup: URL { directory.appendingPathComponent("reviews.backup.json") }
    public init(directory: URL) { self.directory = directory; encoder.outputFormatting = [.sortedKeys] }

    public func load() throws -> (ReviewLibrary, recovered: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return (ReviewLibrary(), false) }
        do { return (try decode(Data(contentsOf: file)), false) }
        catch StoreError.unsupportedReviews { throw StoreError.unsupportedReviews }
        catch {
            guard let data = try? Data(contentsOf: backup), let restored = try? decode(data) else { throw error }
            // Keep the damaged file for manual recovery.
            try fm.copyItem(at: file, to: directory.appendingPathComponent("reviews.damaged-\(UUID().uuidString).json"))
            return (restored, true)
        }
    }
    public func save(_ library: ReviewLibrary, purgeBackup: Bool = false) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoded = try encoder.encode(library)
        if let previous = try? Data(contentsOf: file) {
            do { _ = try decode(previous); try previous.write(to: backup, options: .atomic) }
            catch StoreError.unsupportedReviews { throw StoreError.unsupportedReviews }
            catch is DecodingError {} // A damaged file must not replace a good backup.
            catch StoreError.invalidReviews {}
        }
        try encoded.write(to: file, options: .atomic)
        if purgeBackup {
            try encoded.write(to: backup, options: .atomic)
            for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.lastPathComponent.hasPrefix("reviews.damaged-") {
                try fm.removeItem(at: url)
            }
        }
    }
    private func decode(_ data: Data) throws -> ReviewLibrary {
        // Check the version first: a newer format may not decode at all.
        struct Header: Decodable { let schema: Int }
        guard try JSONDecoder().decode(Header.self, from: data).schema == 1 else { throw StoreError.unsupportedReviews }
        let library = try JSONDecoder().decode(ReviewLibrary.self, from: data)
        guard Set(library.reviews.map(\.id)).count == library.reviews.count else { throw StoreError.invalidReviews }
        return library
    }
}
