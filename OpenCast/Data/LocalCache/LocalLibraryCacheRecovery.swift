import Darwin
import Foundation
import SQLite3

nonisolated struct LocalLibraryCacheRecovery: Sendable {
    private let source: URL
    private let code: Int32
    private let identity: [FileIdentity?]

    // Even a failed first query can recreate SHM and delete the WAL on close.
    static func checkHeader(_ db: OpaquePointer, source: URL) throws {
        let file = try mainFile(db)
        let magic = "SQLite format 3".utf8CString
        var header = [CChar](repeating: 0, count: magic.count)
        let result = header.withUnsafeMutableBytes { bytes in
            file.pointee.pMethods.pointee.xRead(file, bytes.baseAddress, Int32(bytes.count), 0)
        }
        if result == SQLITE_OK, header.elementsEqual(magic) { return }
        if result != SQLITE_OK {
            var size: Int64 = 0
            guard file.pointee.pMethods.pointee.xFileSize(file, &size) == SQLITE_OK, size < magic.count else {
                throw CocoaError(.fileReadUnknown)
            }
            if size == 0 { return }
        }
        try withExclusiveLock(db) {
            let identity = try fingerprint(source)
            let code = try probeCopy(of: source, identity: identity)
            guard code != SQLITE_OK else { return }
            let error = LocalLibraryCacheStoreError(operation: "open", message: String(cString: sqlite3_errstr(code)))
            guard code == SQLITE_NOTADB || code == SQLITE_CORRUPT else { throw error }
            let recovery = Self(source: source, code: code, identity: identity)
            throw LocalLibraryCacheLoadError(underlying: error, recovery: recovery)
        }
    }

    // SQLITE_OPEN_NOFOLLOW rejects symlinked ancestors such as /var. Keep the file itself unresolved.
    static func sqlitePath(_ file: URL) throws -> String {
        let parent = file.deletingLastPathComponent().path(percentEncoded: false)
        guard let resolved = realpath(parent, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        return String(cString: resolved) + "/" + file.lastPathComponent
    }

    static func installedDatabase(for source: URL) throws -> URL? {
        let directory = source.appendingPathExtension("rebuilt")
        guard let info = try status(directory) else { return nil }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadCorruptFile) }
        return try existingDatabase(in: directory, named: source.lastPathComponent)
    }

    func makeStagingDatabase(for databaseURL: URL?) throws -> URL {
        guard databaseURL == source else { throw CancellationError() }
        try verify()
        let staging = source.appendingPathExtension("staging")
        try DefaultModelStoreFileOperations().removeItem(at: staging)
        let directory = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: source.lastPathComponent)
    }

    func install(_ directory: URL) throws {
        _ = try Self.existingDatabase(in: directory, named: source.lastPathComponent)
        try verify {
            try Task.checkCancellation()
            let destination = source.appendingPathExtension("rebuilt")
            guard renamex_np(directory.path(percentEncoded: false), destination.path(percentEncoded: false), UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    static func deletePreservedFiles(for source: URL) throws {
        try DefaultModelStoreFileOperations().removeItem(at: source.appendingPathExtension("staging"))
        guard try installedDatabase(for: source) != nil else { return }
        for url in members(source).reversed() {
            guard unlink(url.path(percentEncoded: false)) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func existingDatabase(in directory: URL, named name: String) throws -> URL {
        let database = directory.appending(path: name)
        guard let info = try status(database), info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return database
    }

    private func verify(_ commit: () throws -> Void = {}) throws {
        guard try Self.installedDatabase(for: source) == nil,
              try Self.fingerprint(source) == identity else { throw CancellationError() }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let result = sqlite3_open_v2(try Self.sqlitePath(source), &handle, flags, nil)
        defer { sqlite3_close_v2(handle) }
        guard result == SQLITE_OK, let handle else { throw CancellationError() }
        try Self.withExclusiveLock(handle) {
            guard try Self.probeCopy(of: source, identity: identity) == code else { throw CancellationError() }
            try commit()
        }
    }

    private static func mainFile(_ db: OpaquePointer) throws -> UnsafeMutablePointer<sqlite3_file> {
        var file: UnsafeMutablePointer<sqlite3_file>?
        guard sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
              let file, file.pointee.pMethods != nil else { throw CocoaError(.fileReadUnknown) }
        return file
    }

    private static func withExclusiveLock(_ db: OpaquePointer, perform: () throws -> Void) throws {
        let file = try mainFile(db)
        let methods = file.pointee.pMethods.pointee
        guard sqlite3_db_readonly(db, "main") == 0, methods.xLock(file, SQLITE_LOCK_SHARED) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { _ = methods.xUnlock(file, SQLITE_LOCK_NONE) }
        guard methods.xLock(file, SQLITE_LOCK_EXCLUSIVE) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        try perform()
    }

    private static func probeCopy(of source: URL, identity: [FileIdentity?]) throws -> Int32 {
        let files = members(source)
        guard identity[0] != nil, identity[3] == nil else { throw CocoaError(.fileReadUnknown) }
        let directory = source.appendingPathExtension("staging").appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (file, fingerprint) in zip(files.prefix(2), identity) where fingerprint != nil {
            let destination = directory.appending(path: file.lastPathComponent)
            guard clonefile(file.path(percentEncoded: false), destination.path(percentEncoded: false), UInt32(CLONE_NOFOLLOW)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let copy = directory.appending(path: source.lastPathComponent)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let result = sqlite3_open_v2(try sqlitePath(copy), &handle, flags, nil)
        defer { sqlite3_close_v2(handle) }
        guard result == SQLITE_OK, let handle else { throw CocoaError(.fileReadUnknown) }
        let code = sqlite3_exec(handle, "SELECT count(*) FROM sqlite_schema", nil, nil, nil)
        guard try fingerprint(source) == identity else { throw CancellationError() }
        return code
    }

    private static func members(_ source: URL) -> [URL] {
        ["", "-wal", "-shm", "-journal"].map {
            source.deletingLastPathComponent().appending(path: source.lastPathComponent + $0)
        }
    }

    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
    }

    private static func fingerprint(_ source: URL) throws -> [FileIdentity?] {
        try members(source).map { url in
            guard let info = try status(url) else { return nil }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw CocoaError(.fileReadUnknown) }
            return FileIdentity(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                                seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        }
    }

    private static func status(_ url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path(percentEncoded: false), &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
