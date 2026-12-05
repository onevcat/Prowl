import CryptoKit
import Foundation

/// Makes the `revision` token of a stored Agent Profile (docs-ai 099): an HMAC of the whole
/// Profile with a random key. A caller sends the token back with a change, so the change is
/// stored only on the version the caller saw.
///
/// The token changes when any field changes, also a field that the caller cannot read
/// (environment values, Extra Arguments). The key is made at launch and never stored or
/// sent, so a token does not let a caller test guesses of those values, and every token of
/// an earlier run of the app gives a conflict and never a write.
nonisolated struct AgentProfileRevisionSigner: Sendable {
  private let key: SymmetricKey

  init(key: SymmetricKey = SymmetricKey(size: .bits256)) {
    self.key = key
  }

  func revision(of profile: AgentProfile) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let code = HMAC<SHA256>.authenticationCode(for: try encoder.encode(profile), using: key)
    return Data(code).base64EncodedString()
  }
}
