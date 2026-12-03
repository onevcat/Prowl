import Testing

@testable import Prowl

struct CodexScreenProfileTests {
  @Test func liveComposerRejectsDraftsImagesAndMissingFooter() {
    for draft in ["my unsent request", "[Image #1]", "[Pasted Content 12 chars]", "hello\nworld"] {
      #expect(
        !CodexScreenProfile.composerIsEmpty(
          in: .init(text: "› " + draft + "\n\n  gpt-5.6 · ~/work")))
    }
    #expect(!CodexScreenProfile.composerIsEmpty(in: .init(text: "› Ask Codex to do anything")))
    #expect(
      CodexScreenProfile.composerIsEmpty(
        in: .init(text: "› Ask Codex to do anything\n\n  gpt-5.6 · ~/work")))
  }

  @Test func dimHintIsNotConfusedWithIdenticallyWordedDraft() {
    let footer = "\n  gpt-5.6 · ~/work"
    #expect(
      CodexScreenProfile.composerHasNoDraft(
        styledSnapshot: "› \u{1B}[2mAsk Codex to do anything\u{1B}[0m" + footer))
    #expect(
      !CodexScreenProfile.composerHasNoDraft(styledSnapshot: "› Ask Codex to do anything" + footer))
    #expect(
      !CodexScreenProfile.composerHasNoDraft(
        styledSnapshot: "› \u{1B}[38;2;2;0;22mAsk Codex to do anything" + footer))
    #expect(
      !CodexScreenProfile.composerHasNoDraft(styledSnapshot: "› \u{1B}[2m[Image #1]" + footer))
    #expect(CodexScreenProfile.composerHasNoDraft(styledSnapshot: "› " + footer))
    // Codex rotates its placeholder; the dim rendering, not the words, makes it a hint.
    #expect(
      CodexScreenProfile.composerHasNoDraft(
        styledSnapshot: "› \u{1B}[2mDescribe what to build next\u{1B}[0m" + footer))
    #expect(
      !CodexScreenProfile.composerHasNoDraft(styledSnapshot: "› Describe what to build next" + footer))
    #expect(
      !CodexScreenProfile.composerHasNoDraft(styledSnapshot: "› \u{1B}[2mhello\u{1B}[0m\nworld" + footer))
    // A dim paste chip is content, like an image.
    #expect(
      !CodexScreenProfile.composerHasNoDraft(
        styledSnapshot: "› \u{1B}[2m[Pasted Content 12 chars]\u{1B}[0m" + footer))
    // Codex 0.167 shows this dim notice while a parent-owned sub-agent view is selected; the box
    // takes no input there, so it must not pass as empty (review R1).
    #expect(
      !CodexScreenProfile.composerHasNoDraft(
        styledSnapshot: "› \u{1B}[2mViewing sub-agent — direct input is disabled\u{1B}[0m" + footer))
    #expect(
      !CodexScreenProfile.composerIsEmpty(
        in: .init(text: "› Viewing sub-agent — direct input is disabled" + footer)))
  }

  @Test func formatterPaletteIsNotComposerText() {
    let palette = "\u{1B}]4;0;rgb:1d/1f/21\u{1B}\\\u{1B}]10;rgb:ff/ff/ff\u{7}"
    let hint = "› \u{1B}[2mAsk Codex to do anything\u{1B}[0m\n  gpt-5.6 · ~/work"
    #expect(CodexScreenProfile.composerHasNoDraft(styledSnapshot: palette + hint))
    #expect(!CodexScreenProfile.composerHasNoDraft(styledSnapshot: "\u{1B}]unterminated" + hint))
  }

  @Test func workingFooterTakesPriorityOverEmptyComposer() {
    let result = CodexScreenProfile.detect(
      in: .init(
        text:
          "• Working (2s • esc to interrupt)\n› Ask Codex to do anything\n  gpt-5.6 · ~/work"))
    #expect(result.state == .working)
  }

  @Test func starfieldComposerKeepsLiveWorkingFooter() {
    for marker in ["•", "◦"] {
      for activity in ["Working", "Waiting for background terminal"] {
        let detection = DetectedAgent.codex.detectScreen(
          in: """
            › hello
            \(marker) \(activity) (1s • esc to interrupt)
                ⠈                 ⠐       ⢀    ⠄ ⠄⠈   ⠠
            ›⠁Ask Codex to do anything⡀    ⠈    ⠁ ⠁
                    ⠠          ⢀      ⠠  ⠂  ⡀
              gpt-6-astra medium · Context 5% used
            """
        )
        #expect(detection.state == .working)
        #expect(
          detection.reason
            == .matched(
              activity == "Working"
                ? CodexScreenProfile.RuleID.workingFooter : CodexScreenProfile.RuleID.backgroundTerminalFooter
            )
        )
      }
    }
  }

  @Test func starfieldDoesNotMakeIdleOrHistoricalOutputWorking() {
    for output in ["", "• Working (1s • esc to interrupt)\n• Done\n  Result one\n  Result two"] {
      let detection = DetectedAgent.codex.detectScreen(
        in: """
          \(output)
              ⠈                 ⠐       ⢀    ⠄ ⠄⠈   ⠠
          ›⠁Ask Codex to do anything⡀    ⠈    ⠁ ⠁
                  ⠠          ⢀      ⠠  ⠂  ⡀
            gpt-6-astra medium · Context 5% used
          """
      )
      #expect(detection.state == .idle)
      #expect(detection.reason == .matched(CodexScreenProfile.RuleID.emptyComposer))
    }
  }

  @Test func starfieldComposerRejectsDraftsAndAttachments() {
    for draft in ["my unsent request", "[Image #1]", "[Pasted Content 12 chars]", "hello\nworld", "⠁⠂"] {
      let snapshot = AgentScreenSnapshot(
        text: "⠈  ⠐\n›⠁\(draft)⡀\n  ⠠ ⢀\n  gpt-6-astra medium · Context 0% used")
      #expect(!CodexScreenProfile.composerIsEmpty(in: snapshot))
    }
  }

  @Test func capturedAstraStartupComposerIsRecognized() {
    let detection = DetectedAgent.codex.detectScreen(
      in: """
                                 ⢀              ⠁               ⡀ ⠂ ⠄
        › Ask Codex to do anything   ⠈
                ⠐                 ⠄                    ⢀      ⠄
          gpt-6-astra medium · Context 0% used · weekly 00% left · ~/Sync/githu…
        """)
    #expect(detection.state == .idle)
    #expect(detection.reason == .matched(CodexScreenProfile.RuleID.emptyComposer))
  }

  @Test func shortcutHintRowBelowStatusLineKeepsEmptyComposer() {
    let detection = DetectedAgent.codex.detectScreen(
      in: """
        › Ask Codex to do anything

          gpt-6-astra medium · Context 0% used · ~/work
          ← for agents · ? for shortcuts
        """
    )

    #expect(detection.state == .idle)
    #expect(detection.reason == .matched(CodexScreenProfile.RuleID.emptyComposer))
  }

  @Test func wrappedStatusLineKeepsEmptyComposer() {
    let detection = DetectedAgent.codex.detectScreen(
      in: """
        › Ask Codex to do anything

          GPT-6.2-Astra medium · Context 0% used · weekly 100% left
          · ~/Sync/github/Prowl · main · 872K window
          ← for agents · ? for shortcuts
        """
    )
    #expect(detection.state == .idle)
    #expect(detection.reason == .matched(CodexScreenProfile.RuleID.emptyComposer))
    // A draft of two paragraphs is not a wrapped status line.
    #expect(
      !CodexScreenProfile.composerIsEmpty(
        in: .init(text: "› Ask Codex to do anything\n\n  a · ~/b\n\n  gpt-5.6 · ~/work")))
  }

  @Test func composerRejectsUnknownOrInterruptibleRowBelowStatusLine() {
    for row in ["world", "esc to interrupt · ? for shortcuts", "? for shortcuts · [Image #1]"] {
      #expect(
        !CodexScreenProfile.composerIsEmpty(
          in: .init(text: "› Ask Codex to do anything\n\n  gpt-5.6 · ~/work\n  \(row)")))
    }
    #expect(
      !CodexScreenProfile.composerIsEmpty(
        in: .init(text: "› Ask Codex to do anything\n  gpt-5.6 · ~/work\n  ? for shortcuts\n  ? for shortcuts")))
  }

  @Test func detailRowsBetweenLiveFooterAndComposerKeepWorking() {
    for activity in ["Working", "Waiting for background terminal"] {
      let detection = DetectedAgent.codex.detectScreen(
        in: """
          • Ran make test
            └ Test Suite passed

          • \(activity) (3m 21s • esc to interrupt)
            └ sleep 25
            └ Tip: Use /export to save your conversation as Markdown.


          › Ask Codex to do anything

            gpt-6-astra medium · Context 34% used · ~/work · main · 258K window
            ← for agents · ? for shortcuts
          """
      )

      #expect(detection.state == .working)
    }
  }

  @Test func workingFooterFarAboveComposerIsHistory() {
    let detection = DetectedAgent.codex.detectScreen(
      in: """
        • Working (1s • esc to interrupt)
          Result one
          Result two
          Result three
        › Ask Codex to do anything
          gpt-6-astra medium · Context 5% used
          ← for agents · ? for shortcuts
        """
    )

    #expect(detection.state == .idle)
    #expect(detection.reason == .matched(CodexScreenProfile.RuleID.emptyComposer))
  }

  @Test func folderTrustBlockerStartsAtItsTitle() throws {
    let fixture = try #require(
      AgentScreenFixtureCorpus.load().first {
        $0.relativePath == "codex/0.158.0/blocked/folder-trust.txt"
      }
    )

    let blocker = CodexScreenProfile.blockerText(
      in: DetectedAgent.codex.detectionSnapshot(from: fixture.text)
    )

    #expect(blocker?.hasPrefix("  Folder access") == true)
    #expect(blocker?.contains("› 1. Trust and continue") == true)
    #expect(blocker?.contains("enter continue · esc back") == true)
  }

  @Test func ruleIDsAreUniqueAndRuntimePrefixed() {
    let ruleIDs = CodexScreenProfile.RuleID.all

    #expect(Set(ruleIDs).count == ruleIDs.count)
    #expect(ruleIDs.allSatisfy { $0.rawValue.hasPrefix("codex.") })
  }

  @Test func capturedFixturesHaveStableReasons() throws {
    let expectedReasons: [String: AgentScreenDetectionReason] = [
      "codex/0.146.1/blocked/command-permission.txt": .matched(
        CodexScreenProfile.RuleID.confirmationFooter
      ),
      "codex/0.146.1/blocked/directory-trust.txt": .matched(
        CodexScreenProfile.RuleID.directoryTrust
      ),
      "codex/0.146.1/blocked/hook-review.txt": .matched(CodexScreenProfile.RuleID.hookReview),
      "codex/0.146.1/blocked/sign-in-selection.txt": .matched(CodexScreenProfile.RuleID.signIn),
      "codex/0.146.1/idle/composer.txt": .matched(CodexScreenProfile.RuleID.emptyComposer),
      "codex/0.146.1/idle/quoted-directory-trust.txt": .matched(
        CodexScreenProfile.RuleID.emptyComposer),
      "codex/0.146.1/working/foreground-footer.txt": .matched(
        CodexScreenProfile.RuleID.workingFooter
      ),
      "codex/0.153.2/working/background-terminal-footer.txt": .matched(
        CodexScreenProfile.RuleID.backgroundTerminalFooter
      ),
      "codex/0.158.0/blocked/folder-trust.txt": .matched(CodexScreenProfile.RuleID.directoryTrust),
      "codex/0.158.0/idle/agents-hint-composer.txt": .matched(CodexScreenProfile.RuleID.emptyComposer),
      "codex/0.158.0/working/tip-below-footer.txt": .matched(CodexScreenProfile.RuleID.workingFooter),
    ]
    let fixtures = try AgentScreenFixtureCorpus.load().filter { $0.agent == .codex }

    #expect(fixtures.count == expectedReasons.count)
    for fixture in fixtures {
      let detection = DetectedAgent.codex.detectScreen(in: fixture.text)
      #expect(detection.state == fixture.currentState)
      #expect(detection.reason == expectedReasons[fixture.relativePath])
    }
  }

  @Test func structuredChoicesExplainBlockedWithoutAFooter() {
    let detection = CodexScreenProfile.detect(
      in: AgentScreenSnapshot(
        text: """
            Would you like to run the following command?
          › 1. Yes, proceed
            2. No, cancel
          """
      )
    )

    #expect(detection.state == .blocked)
    #expect(detection.reason == .matched(CodexScreenProfile.RuleID.confirmationChoices))
  }

  @Test func blockerTextCropsEveryCapturedBlockedFixture() throws {
    let fixtures = try AgentScreenFixtureCorpus.load().filter {
      $0.agent == .codex && $0.expectedState == .blocked
    }

    for fixture in fixtures {
      let blocker = CodexScreenProfile.blockerText(
        in: DetectedAgent.codex.detectionSnapshot(from: fixture.text)
      )

      #expect(blocker != nil)
      #expect(blocker?.contains("OpenAI Codex (v") == false)
      #expect(blocker?.contains("<USAGE_STATUS>") == false)
    }
  }

  @Test func blockerTextRejectsQuotedHistoricalPrompt() throws {
    let fixture = try #require(
      AgentScreenFixtureCorpus.load().first {
        $0.relativePath == "codex/0.146.1/idle/quoted-directory-trust.txt"
      }
    )

    let blocker = CodexScreenProfile.blockerText(
      in: DetectedAgent.codex.detectionSnapshot(from: fixture.text)
    )

    #expect(blocker == nil)
  }

  @Test func blockerTextKeepsQuestionAboveLongWrappedInteraction() {
    let filler = (1...14).map { "  wrapped command detail \($0)" }.joined(separator: "\n")
    let snapshot = DetectedAgent.codex.detectionSnapshot(
      from: """
        Historical output that must not be returned.

          Would you like to run the following command?
        \(filler)
        › 1. Yes, proceed (y)
          2. No, cancel (esc)

          Press enter to confirm or esc to cancel
        """
    )

    let blocker = CodexScreenProfile.blockerText(in: snapshot)

    #expect(blocker?.contains("Would you like to run the following command?") == true)
    #expect(blocker?.contains("wrapped command detail 14") == true)
    #expect(blocker?.contains("Historical output") == false)
  }

  @Test func blockerTextPreservesCodexQuestionChoicesAndKeyboardHints() throws {
    let fixture = try AgentScreenFixtureCorpus.load()
      .first { $0.relativePath == "codex/0.146.1/blocked/command-permission.txt" }
    let text = try #require(fixture).text

    let blocker = CodexScreenProfile.blockerText(
      in: DetectedAgent.codex.detectionSnapshot(from: text))

    #expect(blocker?.contains("Would you like to run the following command?") == true)
    #expect(blocker?.contains("Environment: local") == true)
    #expect(blocker?.contains("$ touch permission-probe.txt") == true)
    #expect(blocker?.contains("› 1. Yes, proceed (y)") == true)
    #expect(blocker?.contains("3. No, and tell Codex what to do differently (esc)") == true)
    #expect(blocker?.contains("Press enter to confirm or esc to cancel") == true)
    #expect(blocker?.contains("OpenAI Codex") == false)
    #expect(blocker?.contains("Run touch permission-probe.txt using the shell now.") == false)
  }
}
