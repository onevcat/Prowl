import SwiftUI

/// The sheet that creates or edits an Agent Profile on the Mac (docs-ai 099).
struct MirrorProfileEditorView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var model: MirrorProfileEditorModel
  @State private var saving: Task<Void, Never>?
  /// A new Profile first asks what it starts from: an agent, or a Profile to copy. The form
  /// follows, and the Mac stores nothing before Save.
  @State private var choosesStart: Bool
  let onSaved: (MirrorLaunchProfile) -> Void

  init(model: MirrorProfileEditorModel, onSaved: @escaping (MirrorLaunchProfile) -> Void) {
    _model = State(initialValue: model)
    _choosesStart = State(initialValue: !model.isEditing && model.source == nil)
    self.onSaved = onSaved
  }

  var body: some View {
    NavigationStack {
      Form {
        switch model.loadState {
        case .loading:
          Section {
            HStack(spacing: 8) {
              ProgressView().controlSize(.small)
              Text("Asking the Mac what each agent can set…").foregroundStyle(.secondary)
            }
          }
        case .failed(let reason):
          Section {
            MirrorFailureLabel(text: reason)
            Button("Try Again") { Task { await model.load() } }
              .accessibilityIdentifier("profile-editor-retry")
              .help("Ask the Mac again")
          }
        case .loaded:
          // The form is locked while a save waits for the Mac: the answer, and a
          // confirmation that follows it, are about the draft that was sent.
          if choosesStart {
            startChoices
          } else {
            fields.disabled(model.isSaving)
          }
        }
      }
      .navigationTitle(model.isEditing ? "Edit Profile" : "Add Profile")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
            .accessibilityIdentifier("profile-editor-cancel")
            .help("Close without saving")
        }
        ToolbarItem(placement: .confirmationAction) {
          if model.isSaving {
            ProgressView()
          } else if !choosesStart {
            Button("Save") { run { await model.save() } }
              .disabled(!model.canSave)
              .accessibilityIdentifier("profile-editor-save")
              .help("Save this Profile on the Mac")
          }
        }
      }
      .confirmationDialog(
        "Let this Profile run unrestricted?",
        isPresented: Binding(
          get: { model.confirmation != nil },
          set: { if !$0 { model.confirmation = nil } }
        ),
        titleVisibility: .visible,
        presenting: model.confirmation
      ) { _ in
        Button("Save as Unrestricted", role: .destructive) { run { await model.confirmUnrestricted() } }
          .accessibilityIdentifier("profile-editor-confirm-unrestricted")
      } message: { confirmation in
        Text(
          confirmation.fromMacSettings
            ? """
            The settings that this Profile keeps on the Mac make the agent run unrestricted: it may \
            run commands and change files on the Mac without asking.
            """
            : "The agent may run commands and change files on the Mac without asking."
        )
      }
      .task { await model.load() }
      .onDisappear { saving?.cancel() }
    }
  }

  /// The first step of a new Profile: the agents of the Mac, and the Profiles to copy.
  @ViewBuilder private var startChoices: some View {
    Section {
      if model.runtimeChoices.isEmpty {
        Text("The Mac reports no agent.").foregroundStyle(.secondary)
      }
      ForEach(model.runtimeChoices) { runtime in
        startChoice(
          icon: runtime.runtime, title: runtime.name,
          detail: runtime.isInstalled ? nil : String(localized: "Not installed"),
          identifier: "profile-editor-choose-\(runtime.runtime)"
        ) {
          model.source = nil
          model.runtimeID = runtime.runtime
        }
      }
    } header: {
      Text("Agent")
    }
    if !model.sources.isEmpty {
      Section {
        ForEach(model.sources) { profile in
          startChoice(
            icon: profile.runtime, title: profile.name, detail: nil,
            identifier: "profile-editor-copy-\(profile.id)"
          ) {
            model.source = profile
          }
        }
      } header: {
        Text("Copy a Profile")
      } footer: {
        Text("A copy keeps the other settings of its Profile on the Mac, except a Dedicated Home.")
      }
    }
  }

  private func startChoice(
    icon: String, title: String, detail: String?, identifier: String, choose: @escaping () -> Void
  ) -> some View {
    Button {
      choose()
      choosesStart = false
    } label: {
      HStack(spacing: 10) {
        MirrorAgentIcon(agent: icon)
        Text(title)
        Spacer(minLength: 4)
        if let detail { Text(detail).font(.footnote).foregroundStyle(Color.secondary) }
        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(Color(.tertiaryLabel))
      }
      // A choice reads as a row of the list, not as an action in the tint.
      .foregroundStyle(Color.primary)
      .contentShape(Rectangle())
    }
    .accessibilityIdentifier(identifier)
  }

  @ViewBuilder private var fields: some View {
    if !model.isEditing, !model.sources.isEmpty {
      Section {
        Picker(
          "Start From",
          selection: Binding(
            get: { model.source?.id },
            set: { id in model.source = model.sources.first { $0.id == id } }
          )
        ) {
          ForEach(model.sources) { profile in
            Text("Copy of \(profile.name)").tag(Optional(profile.id))
          }
          Text("Empty Profile").tag(String?.none)
        }
        .accessibilityIdentifier("profile-editor-source")
      } footer: {
        if model.source != nil {
          Text("A copy keeps the other settings of its Profile on the Mac, except a Dedicated Home.")
        }
      }
    }
    Section {
      if model.canChooseRuntime {
        Picker("Agent", selection: $model.runtimeID) {
          ForEach(model.runtimeChoices) { runtime in
            Text(runtime.isInstalled ? runtime.name : "\(runtime.name) (not installed)").tag(runtime.runtime)
          }
        }
        .accessibilityIdentifier("profile-editor-agent")
      } else {
        LabeledContent("Agent", value: model.runtime?.name ?? MirrorAgentIcon.displayName(for: model.runtimeID))
      }
      HStack {
        Text("Name")
        TextField("Name", text: $model.name)
          .multilineTextAlignment(.trailing)
          .accessibilityIdentifier("profile-editor-name")
      }
    } footer: {
      if let runtime = model.runtime, !runtime.isInstalled {
        Text(runtime.availability.reason ?? String(localized: "This agent is not installed on the Mac."))
      }
    }
    if let runtime = model.runtime, runtime.supportsModel || runtime.supportsReasoningEffort || !model.executionModes.isEmpty {
      Section {
        if runtime.supportsModel {
          suggestedField(
            "Model", text: $model.model, suggestions: model.modelSuggestions, identifier: "profile-editor-model")
        }
        if runtime.supportsReasoningEffort {
          suggestedField(
            "Reasoning Effort", text: $model.effort, suggestions: model.effortSuggestions,
            identifier: "profile-editor-effort")
        }
        if !model.executionModes.isEmpty {
          Picker("Mode", selection: $model.executionMode) {
            ForEach(model.executionModes, id: \.self) { mode in
              Text(mode == MirrorProfileEditorModel.unrestrictedMode ? "Unrestricted" : "Standard").tag(mode)
            }
          }
          .accessibilityIdentifier("profile-editor-mode")
        }
      } footer: {
        if model.executionMode == MirrorProfileEditorModel.unrestrictedMode {
          Text("Unrestricted: the agent may run commands and change files on the Mac without asking.")
        }
      }
    }
    if let notice = model.notice {
      Section { Label(notice, systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange) }
        .accessibilityIdentifier("profile-editor-notice")
    }
    if !model.macValues.isEmpty {
      // The person edited these fields and the Mac changed them too. Shown after a conflict
      // and after a save that the Mac did not confirm.
      Section {
        VStack(alignment: .leading, spacing: 2) {
          Text("On the Mac now").font(.footnote.weight(.semibold))
          ForEach(model.macValues, id: \.self) { Text($0).font(.footnote) }
        }
        .foregroundStyle(.secondary)
      } footer: {
        Text("Save replaces these values with yours.")
      }
      .accessibilityIdentifier("profile-editor-mac-values")
    }
    if let error = model.error {
      Section { MirrorFailureLabel(text: error).textSelection(.enabled) }
        .accessibilityIdentifier("profile-editor-error")
    }
    Section {
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          model.isEditing
            ? "The change is saved on the Mac and applies to sessions that start later."
            : "The Profile is saved on the Mac.")
        if model.hasMacOnlySettings {
          Text("This Profile has more settings on the Mac.")
        }
      }
    }
  }

  /// A text field with the Mac's suggestions in a menu. The person can also type a value
  /// that is not in the list; an empty field means the default of the agent.
  private func suggestedField(
    _ title: LocalizedStringKey, text: Binding<String>, suggestions: [String], identifier: String
  ) -> some View {
    HStack {
      Text(title)
      TextField("Agent default", text: text)
        .multilineTextAlignment(.trailing)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .accessibilityIdentifier(identifier)
      if !suggestions.isEmpty {
        Menu {
          Button("Agent default") { text.wrappedValue = "" }
          ForEach(suggestions, id: \.self) { suggestion in
            Button(suggestion) { text.wrappedValue = suggestion }
          }
        } label: {
          Image(systemName: "chevron.up.chevron.down")
        }
        .accessibilityLabel("Suggestions")
        .accessibilityIdentifier("\(identifier)-suggestions")
        .help("Choose a value that the Mac suggests")
      }
    }
  }

  private func run(_ save: @escaping () async -> MirrorLaunchProfile?) {
    saving?.cancel()
    saving = Task {
      guard let saved = await save() else { return }
      onSaved(saved)
    }
  }
}
