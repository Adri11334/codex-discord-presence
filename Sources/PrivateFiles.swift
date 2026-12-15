import Foundation

#if os(macOS)
  import Darwin
  import Darwin.membership
#else
  import Glibc
#endif

/// Private state only. The reader of Codex-owned files must never call this helper.
enum PrivateFiles {
  enum Failure: Error { case unsafePath, oversized, unavailable }

  /// macOS can inherit extended grants even under a restrictive umask. Keep existing ACLs intact.
  private static func ownerOnly(_ fd: Int32) -> Bool {
    #if os(macOS)
      guard let list = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
      defer { acl_free(UnsafeMutableRawPointer(list)) }
      guard acl_valid(list) == 0 else { return false }
      var index: Int32 = 0
      var entry: acl_entry_t?
      while acl_get_entry(list, index, &entry) == 0 {
        guard let entry else { return false }
        index += 1
        var type = ACL_UNDEFINED_TAG
        guard acl_get_tag_type(entry, &type) == 0 else { return false }
        if type == ACL_EXTENDED_DENY { continue }
        guard type == ACL_EXTENDED_ALLOW, let principal = acl_get_qualifier(entry) else {
          return false
        }
        defer { acl_free(principal) }
        var owner = UUID().uuid
        let matches = withUnsafeMutableBytes(of: &owner) { bytes in
          guard let base = bytes.baseAddress else { return false }
          return mbr_uid_to_uuid(geteuid(), base.assumingMemoryBound(to: UInt8.self)) == 0
            && memcmp(base, principal, bytes.count) == 0
        }
        guard matches else { return false }
      }
      // Darwin uses EINVAL for the first index past a valid list.
      return errno == EINVAL
    #else
      return true
    #endif
  }

  static func prepare(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
    guard fd >= 0 else { throw Failure.unsafePath }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), ownerOnly(fd), fchmod(fd, 0o700) == 0
    else {
      throw Failure.unsafePath
    }
  }

  private static func openPrivate(_ url: URL) throws -> Int32? {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    if fd < 0 && errno == ENOENT { return nil }
    guard fd >= 0 else { throw Failure.unavailable }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, ownerOnly(fd)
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
    guard ownerOnly(fd) else { throw Failure.unsafePath }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try file.write(contentsOf: data)
    guard fchmod(fd, 0o600) == 0, rename(temporary.path, url.path) == 0 else {
      throw Failure.unavailable
    }
    published = true
  }
}
