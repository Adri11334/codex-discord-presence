#if os(macOS)
  import Darwin
  import Foundation
  import Security

  enum ClientTrust {
    static let cli = URL(
      fileURLWithPath:
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")

    private static func requirement(_ text: String) -> SecRequirement? {
      var requirement: SecRequirement?
      guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
      else {
        return nil
      }
      return requirement
    }

    static func validCLI(_ url: URL) -> Bool {
      var code: SecStaticCode?
      let text =
        #"anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2" and identifier "codex""#
      guard let rule = requirement(text),
        SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code
      else { return false }
      return SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess
    }

    static func discord(_ fd: Int32) -> Bool {
      var uid: uid_t = 0
      var gid: gid_t = 0
      guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { return false }
      var token = audit_token_t()
      var count = socklen_t(MemoryLayout.size(ofValue: token))
      guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &count) == 0,
        count == MemoryLayout.size(ofValue: token)
      else { return false }
      let bytes = withUnsafeBytes(of: token) { Data($0) }
      let attributes = [kSecGuestAttributeAudit as String: bytes] as CFDictionary
      var peer: SecCode?
      let team = #"anchor apple generic and certificate leaf[subject.OU] = "53Q6R32WPB""#
      // Desktop can own the IPC endpoint in its signed Electron renderer.
      let names = ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"]
      let choices = names.flatMap { [$0, $0 + ".helper.Renderer"] }
        .map { "identifier \"\($0)\"" }
      let clients = "(" + choices.joined(separator: " or ") + ")"
      guard let rule = requirement(team + " and " + clients),
        SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer
      else { return false }
      return SecCodeCheckValidity(peer, [], rule) == errSecSuccess
    }
  }
#endif
