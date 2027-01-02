// ProwlCLI/SubcommandHint.swift
// Names the closest commands when a command group has no such subcommand.

import ArgumentParser

enum SubcommandHint {
  /// Words that agents try, with the subcommands that do it. A group uses only those that it has.
  private static let related: [String: [String]] = [
    "show": ["status", "log", "timeline", "read", "list"],
    "get": ["status", "log", "read", "list"],
    "view": ["status", "log", "read", "list"],
    "info": ["status", "log", "read", "list"],
    "list": ["status", "read"],
    "ls": ["list", "status"],
    "new": ["create", "start", "add"],
    "create": ["start", "add"],
    "add": ["create", "start"],
    "stop": ["close", "cancel"],
    "end": ["close", "cancel"],
    "delete": ["close", "cancel", "archive", "uninstall"],
    "remove": ["close", "cancel", "archive", "uninstall"],
    "rm": ["close", "cancel", "archive", "uninstall"],
    "events": ["log"],
    "history": ["log"],
    "complete": ["done", "dispatch-complete"],
    "reject": ["return"],
  ]

  /// Nil when the arguments fail for a different reason. `prowl <word>` opens the path <word>, so this starts below it.
  static func message(
    for arguments: [String], root: ParsableCommand.Type = ProwlCommand.self
  ) -> String? {
    guard let first = arguments.first, var group = subcommand(first, of: root) else { return nil }
    var path = [name(of: root), first]
    for word in arguments.dropFirst() where !["--json", "--no-color"].contains(word) {
      let names = group.configuration.subcommands.filter { $0.configuration.shouldDisplay }.map { name(of: $0) }
      // An option can have a value, so a word after it is not always a subcommand.
      guard !names.isEmpty, !word.hasPrefix("-") else { return nil }
      guard let next = subcommand(word, of: group) else {
        return text(word, path: path.joined(separator: " "), names: names)
      }
      group = next
      path.append(word)
    }
    return nil
  }

  private static func text(_ word: String, path: String, names: [String]) -> String {
    let close = suggestions(for: word, in: names)
    let hint =
      close.isEmpty
      ? "Its subcommands are: " + names.joined(separator: ", ")
      : "Did you mean: " + close.map { "\(path) \($0)" }.joined(separator: ", ") + "?"
    return """
      Unknown subcommand '\(word)' of '\(path)'. \(hint)
        See '\(path) --help' for more information.
      """
  }

  private static func suggestions(for word: String, in names: [String]) -> [String] {
    let word = word.lowercased()
    let known = (related[word] ?? []).filter(names.contains)
    guard known.isEmpty else { return known }
    let limit = max(1, word.count / 3)
    let distances = names.map { (name: $0, distance: distance(word, $0)) }.filter { $0.distance <= limit }
    guard let best = distances.map(\.distance).min() else { return [] }
    return distances.filter { $0.distance == best }.map(\.name)
  }

  private static func subcommand(_ word: String, of group: ParsableCommand.Type) -> ParsableCommand.Type? {
    group.configuration.subcommands.first { name(of: $0) == word }
  }

  private static func name(of command: ParsableCommand.Type) -> String { command._commandName }

  /// The number of letters to add, remove or replace.
  private static func distance(_ left: String, _ right: String) -> Int {
    let right = Array(right)
    var row = Array(0...right.count)
    for (index, letter) in left.enumerated() {
      var diagonal = row[0]
      row[0] = index + 1
      for column in right.indices {
        let replaced = diagonal + (letter == right[column] ? 0 : 1)
        diagonal = row[column + 1]
        row[column + 1] = min(replaced, row[column] + 1, diagonal + 1)
      }
    }
    return row[right.count]
  }
}
