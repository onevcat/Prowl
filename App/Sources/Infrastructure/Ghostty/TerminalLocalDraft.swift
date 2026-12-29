import AppKit

/// Whether local input may have left text in a program's input line, estimated from the input
/// alone. Prowl reads the input box of a few agents only (`AgentComposerAdapters`); for the
/// others this estimate keeps an automatic line from submitting what a person typed. It errs
/// toward a draft: a paste counts until the line ends. It cannot see text that the program
/// itself puts in the line, such as a recalled prompt.
nonisolated struct TerminalLocalDraft: Equatable, Sendable {
  private var typedCharacters = 0
  private var hasPaste = false

  var mayExist: Bool { typedCharacters > 0 || hasPaste }

  /// Counts each Return that ended a line.
  private(set) var returns = 0
  private(set) var lastReturnHadText = false

  /// `text` is what the key sends to the program, `characters` the key without modifiers. A key
  /// that builds a composition changes only the preedit; its committed text comes later.
  mutating func pressed(
    keyCode: UInt16, modifiers: NSEvent.ModifierFlags, text: String?, characters: String?, composing: Bool
  ) {
    guard !composing else { return }
    if TerminalEditingActivity.isEditingKey(keyCode: keyCode, modifiers: modifiers, text: text) {
      switch keyCode {
      case 51: deletedBackward()
      case 117: break
      default: typed(text ?? "")
      }
    } else if Self.isReturn(keyCode: keyCode, modifiers: modifiers) {
      returned()
    } else if Self.isControlC(modifiers: modifiers, characters: characters) {
      ended()
    }
  }

  mutating func typed(_ text: String) {
    typedCharacters += text.count
  }

  mutating func deletedBackward() {
    typedCharacters = max(0, typedCharacters - 1)
  }

  /// An agent can collapse a paste to a marker, so its size in the line is unknown.
  mutating func pasted() {
    hasPaste = true
  }

  mutating func ended() {
    typedCharacters = 0
    hasPaste = false
  }

  mutating func returned() {
    lastReturnHadText = mayExist
    returns += 1
    ended()
  }

  /// Bytes that a mirror client writes to the terminal.
  mutating func wrote(_ bytes: Data) {
    // An escape sequence is a navigation key or a bracketed paste, not typed text.
    if bytes.first == 0x1B {
      if bytes.starts(with: Data("\u{1B}[200~".utf8)) { pasted() }
      return
    }
    // A client can split one character over two writes; each part then counts as typed text.
    guard let text = String(bytes: bytes, encoding: .utf8) else {
      typedCharacters += 1
      return
    }
    for character in text {
      switch character {
      case "\r": returned()
      case "\u{3}": ended()
      case "\u{7F}", "\u{8}": deletedBackward()
      case _ where character.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains): break
      default: typed(String(character))
      }
    }
  }

  /// Return submits the line. Return with a modifier usually inserts a line break.
  private static func isReturn(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
    (keyCode == 36 || keyCode == 76) && modifiers.isDisjoint(with: [.command, .control, .option, .shift])
  }

  /// Control-C clears or ends the line.
  private static func isControlC(modifiers: NSEvent.ModifierFlags, characters: String?) -> Bool {
    modifiers.intersection([.command, .control, .option, .shift]) == .control && characters?.lowercased() == "c"
  }
}
