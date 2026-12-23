import Darwin
import Foundation

/// 手機上傳圖片的暫存資料夾（remote/uploads）。開的時候確認是 codenv 自己的真資料夾，之後一律用那個開好的資料夾操作，
/// 所以路徑後來被換成捷徑，也不會寫到或刪到別的地方。只刪自己命名規則（UUID＋圖片副檔名）的一般檔，不往下層走。
/// 不符合就整個不用：不清、不寫，problem 是給人看的原因
final class RemoteUploads {
    static let types = ["image/png": "png", "image/jpeg": "jpg", "image/heic": "heic", "image/gif": "gif", "image/webp": "webp"]
    private let fd: Int32
    let problem: String?

    init(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        // 建不起來的話下一步就打不開，會說明原因
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var opened: Int32 = -1
        if let p = Self.openFolder(AT_FDCWD, parent.path) {
            if mkdirat(p, url.lastPathComponent, 0o700) == 0 || errno == EEXIST { opened = Self.openFolder(p, url.lastPathComponent) ?? -1 }
            Darwin.close(p)
        }
        if opened >= 0, fchmod(opened, 0o700) != 0 { Darwin.close(opened); opened = -1 }
        fd = opened
        problem = opened >= 0 ? nil : L("電腦上放手機圖片的資料夾不對勁（可能是捷徑、不屬於你或開不起來），已關閉手機傳圖片。請檢查：\(url.path)")
        clean()
    }
    deinit { if fd >= 0 { Darwin.close(fd) } }

    /// 真的資料夾（不跟著捷徑走）、擁有者是自己、別人不能寫
    static func openFolder(_ base: Int32, _ path: String) -> Int32? {
        let fd = openat(base, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { Darwin.close(fd); return nil }
        return fd
    }
    private static func isOurs(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 2 && UUID(uuidString: parts[0])?.uuidString == parts[0] && types.values.contains(parts[1])
    }

    /// 上次沒送出的（程式中途結束留下的）
    private func clean() {
        guard fd >= 0 else { return }
        let again = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard again >= 0 else { return }
        guard let dir = fdopendir(again) else { Darwin.close(again); return }
        defer { closedir(dir) }
        var names: [String] = []
        while let e = readdir(dir) { names.append(withUnsafeBytes(of: e.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) }
        names.forEach(remove)
    }

    /// 刪不掉就留著，下次開手機版會再清
    func remove(_ name: String) {
        var info = stat()
        guard fd >= 0, Self.isOurs(name), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return }
        unlinkat(fd, name, 0)
    }

    /// 從開好的檔抄一份進來；抄到一半失敗會把殘檔刪掉
    func add(_ source: Int32, name: String) -> Bool {
        guard fd >= 0, Self.isOurs(name), lseek(source, 0, SEEK_SET) == 0 else { return false }
        let out = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard out >= 0 else { return false }
        defer { Darwin.close(out) }
        var buffer = [UInt8](repeating: 0, count: 1 << 18)
        while true {
            let n = Darwin.read(source, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { remove(name); return false }
            if n == 0 { return true }
            var offset = 0
            while offset < n {
                let w = buffer.withUnsafeBytes { Darwin.write(out, $0.baseAddress!.advanced(by: offset), n - offset) }
                if w < 0 && errno == EINTR { continue }
                guard w > 0 else { remove(name); return false }
                offset += w
            }
        }
    }

    func read(_ name: String) -> Data? {
        guard fd >= 0, Self.isOurs(name) else { return nil }
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return try? handle.readToEnd()
    }
}
