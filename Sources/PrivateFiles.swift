import Foundation

#if os(macOS)
  import Darwin
#else
  import Glibc
#endif

/// Private state only. The reader of Codex-owned files must never call this helper.
enum PrivateFiles {
  enum Failure: Error { case unsafePath, oversized, unavailable }

  static func prepare(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { throw Failure.unsafePath }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), fchmod(fd, 0o700) == 0 else {
      throw Failure.unsafePath
    }
  }

  private static func openPrivate(_ url: URL) throws -> Int32? {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    if fd < 0 && errno == ENOENT { return nil }
    guard fd >= 0 else { throw Failure.unavailable }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
    else {
      close(fd)
      throw Failure.unsafePath
    }
    return fd
  }

  static func restrict(_ url: URL) throws {
    guard let fd = try openPrivate(url) else { return }
    defer { close(fd) }
    guard fchmod(fd, 0o600) == 0 else { throw Failure.unavailable }
  }

  static func read(_ url: URL, maxBytes: Int = 65536) throws -> Data? {
    guard let fd = try openPrivate(url) else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    defer { close(fd) }
    var data = Data()
    while let chunk = try file.read(upToCount: maxBytes + 1 - data.count), !chunk.isEmpty {
      data.append(chunk)
      guard data.count <= maxBytes else { throw Failure.oversized }
    }
    return data
  }

  static func save(_ data: Data, to url: URL) throws {
    let temporary = url.deletingLastPathComponent().appendingPathComponent(
      ".tmp-" + UUID().uuidString)
    let fd = open(temporary.path, O_CREAT | O_WRONLY | O_CLOEXEC | O_EXCL, 0o600)
    guard fd >= 0 else { throw Failure.unavailable }
    defer { close(fd) }
    var published = false
    defer { if !published { unlink(temporary.path) } }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try file.write(contentsOf: data)
    guard fchmod(fd, 0o600) == 0, rename(temporary.path, url.path) == 0 else {
      throw Failure.unavailable
    }
    published = true
  }
}
