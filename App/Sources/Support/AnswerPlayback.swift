#if DEBUG
  import Foundation

  /// A private copy of the acceptance cannot click in Needs You. It answers a question of the cue file as the app does.
  @MainActor
  enum AnswerPlayback {
    private struct Cue: Decodable {
      let question: String
      let text: String
    }

    static func start(_ list: NeedsYouList) {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_REMINDERS"] == "1",
        let cue = PrivateAcceptanceCopy.root?.appending(path: "answer.json")
      else { return }
      Task { [weak list] in
        while (try? await Task.sleep(for: .milliseconds(100))) != nil {
          guard let data = try? Data(contentsOf: cue), let answer = try? JSONDecoder().decode(Cue.self, from: data)
          else { continue }
          try? FileManager.default.removeItem(at: cue)
          _ = await list?.answer(.text(question: answer.question, answer.text))
        }
      }
    }
  }
#endif
