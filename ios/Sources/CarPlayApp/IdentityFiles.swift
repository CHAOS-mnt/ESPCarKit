import Foundation

/// ESPCarKit addition (not from upstream TDS Car Kit).
/// Where the accessory identity files are looked up, in order:
/// 1. `<app Documents>/Identity/`: copied in with the Files app ("On My iPad > ESPCarKit") or USB file
///    sharing, no rebuild needed. The folder is created empty on first use so it shows up there.
/// 2. `<app bundle>/Identity/`: upstream's location, staged at build time by `scripts/build-ios.sh`
///    from `<repo>/.local/Identity/` when those files exist.
/// Only folder names are ever logged, never file contents.
enum IdentityFiles {
    static let names = ["certificate.p7b", "leaf.cer", "private.x963"]

    /// The first folder holding all three files. When none does, the bundle folder is returned so that
    /// loading fails with upstream's "missing or invalid" path and a file-not-found error.
    static func locate() -> (url: URL, source: String)? {
        let fileManager = FileManager.default
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Identity", isDirectory: true)
        if var directory = documents {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            // Keep the private key out of iCloud / iTunes backups (failure is ignored).
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        let bundle = Bundle.main.resourceURL?.appendingPathComponent("Identity", isDirectory: true)
        let candidates = [(documents, "Documents/Identity"), (bundle, "app bundle Identity")]
        for case let (url?, source) in candidates
        where names.allSatisfy({ fileManager.fileExists(atPath: url.appendingPathComponent($0).path) }) {
            return (url, source)
        }
        return bundle.map { ($0, "app bundle Identity") }
    }
}
