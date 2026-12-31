import AppKit
import ComposableArchitecture
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Agents → Profiles → native drill-in editor for one profile. The feature
/// owns the alert presentation because its state lives with this destination.
struct AgentProfileEditorView: View {
  @Bindable var store: StoreOf<AgentProfileEditorFeature>
  @State private var isIconPickerPresented = false
  @State private var isHoveringIconTile = false
  @State private var loadedModelCatalog: LoadedModelCatalog?

  var body: some View {
    Form {
      profileSection
      launchPreviewSection
      detailsSection
      advancedSection
      removalSection
    }
    .formStyle(.grouped)
    .navigationTitle(store.profile.name)
    .task { store.send(.task) }
    .task(id: modelCatalogKey) {
      let key = modelCatalogKey
      guard runtimeAdapter?.supportsModelSelection == true else { return }
      let catalog = await AgentModelCatalogLoader.load(for: key.runtime, dedicatedHome: key.dedicatedHome)
      loadedModelCatalog = LoadedModelCatalog(key: key, catalog: catalog)
    }
    .alert($store.scope(state: \.alert, action: \.alert))
    .sheet(isPresented: $isIconPickerPresented) {
      TabIconPickerView(
        initialIcon: store.profile.icon?.symbolName,
        defaultIcon: AgentProfileIconResolver.brandIcon(for: store.profile.runtime),
        title: "Agent Icon",
        subtitle: "Pick a preset or enter any SF Symbol name. Clearing restores the runtime brand icon.",
        resetHelp: "Restore the runtime brand icon",
        onApply: { icon in
          store.send(.setIcon(icon.map(RepositoryIconSource.sfSymbol)))
          isIconPickerPresented = false
        },
        onCancel: { isIconPickerPresented = false }
      )
    }
  }

  private var profileSection: some View {
    Section("Profile") {
      TextField("Name", text: $store.profile.name)
      Picker(
        "Agent",
        selection: Binding(
          get: { store.profile.runtime },
          set: { store.send(.runtimeChanged($0)) }
        )
      ) {
        ForEach(AgentProfileRuntime.selectableCases(including: store.profile.runtime)) { runtime in
          Text(AgentRuntimeAdapterRegistry.displayName(for: runtime)).tag(runtime)
        }
      }
      iconRow
      colorRow
      descriptionRow
    }
  }

  private var descriptionRow: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Description")
      Text("What this profile is for, and when to use it. The coordinator of a Mission reads it to choose a team.")
        .font(.caption)
        .foregroundStyle(.secondary)
      TextEditor(
        text: Binding(
          get: { store.profile.description ?? "" },
          set: { $store.profile.description.wrappedValue = AgentProfile.limitedDescription($0) }
        )
      )
      .font(.body)
      .scrollContentBackground(.hidden)
      .padding(6)
      .frame(height: 90)
      .background(.background, in: .rect(cornerRadius: 6))
      .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
      .accessibilityLabel("Description")
      .accessibilityIdentifier("agent-profile-description")
      if store.profile.description?.count == AgentProfile.maximumDescriptionLength {
        Text("The description has at most \(AgentProfile.maximumDescriptionLength) characters.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var detailsSection: some View {
    Section("Details") {
      if runtimeAdapter?.supportsModelSelection == true {
        suggestedTextRow(
          title: String(localized: "Model"),
          prompt: String(localized: "Runtime default"),
          text: $store.profile.model,
          suggestions: displayedModelCatalog?.primary.map(\.id) ?? [],
          moreSuggestions: displayedModelCatalog?.overflow.map(\.id) ?? []
        )
      }
      if runtimeAdapter?.supportsReasoningEffort == true {
        suggestedTextRow(
          title: String(localized: "Reasoning Effort"),
          prompt: String(localized: "Runtime default"),
          text: $store.profile.reasoningEffort,
          suggestions: effortSuggestions
        )
      }
      if let executionModeOptions = runtimeAdapter?.executionModeOptions,
        !executionModeOptions.isEmpty
      {
        Picker(
          "Execution Mode",
          selection: Binding(
            get: { store.profile.executionMode },
            set: { store.send(.executionModeChanged($0)) }
          )
        ) {
          ForEach(executionModeOptions) { mode in
            Text(mode.title).tag(mode)
          }
        }
      }
      switch store.profile.effectiveExecutionMode {
      case .standard:
        EmptyView()
      case .unrestricted:
        Text(
          store.profile.executionMode == .unrestricted
            ? """
            Requests the runtime's least-restricted mode. \
            It may execute commands and modify files without prompting.
            """
            : "Extra arguments request the runtime's least-restricted mode."
        )
        .font(.caption)
        .foregroundStyle(.red)
      case .followsExtraArguments:
        Text("Effective execution mode follows your extra arguments.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if let projectTrust = runtimeAdapter?.projectTrust {
        Toggle(isOn: $store.profile.trustsProjectFolders) {
          Text("Trust Project Folders")
          Text(
            """
            In a Git repository or worktree that you added to Prowl, the agent starts without asking \
            to trust the folder, also in a new worktree. Other folders still ask. Needs \
            \(AgentRuntimeAdapterRegistry.displayName(for: store.profile.runtime)) \
            \(projectTrust.minimumVersion) or later.
            """
          )
        }
        .help("Skip the folder trust prompt of the runtime in your Prowl projects")
      }
      Picker("Open In", selection: $store.profile.placement) {
        Text("New Tab").tag(AgentProfilePlacement.tab)
        Text("New Split").tag(AgentProfilePlacement.split)
      }
      if store.profile.placement == .split {
        Picker("Split Direction", selection: $store.profile.splitDirection) {
          ForEach(UserCustomSplitDirection.allCases) { direction in
            Text(direction.title).tag(direction)
          }
        }
      }
    }
  }

  private var advancedSection: some View {
    Section("Advanced") {
      optionalTextRow(
        title: String(localized: "Extra Arguments"),
        prompt: "--flag value",
        text: Binding(
          get: { store.profile.extraArguments.isEmpty ? nil : store.profile.extraArguments },
          set: { $store.profile.extraArguments.wrappedValue = $0 ?? "" }
        )
      )
      environmentOverridesHeader
      ForEach(store.profile.environmentOverrides) { override in
        environmentOverrideRow(
          environmentOverrideBinding(for: override),
          id: override.id
        )
      }
      if runtimeAdapter?.supportsAccountIsolation == true {
        Toggle(isOn: $store.profile.bindsDedicatedHome) {
          Text("Use Dedicated Home")
          if store.profile.bindsDedicatedHome {
            Text(
              """
              This profile gets its own runtime home: separate login and usage, \
              but also separate skills, global instructions, and session history. \
              The first launch signs in through the agent itself.
              """
            )
          }
        }
        .help("Keep a separate login, usage, and configuration for this profile")
      }
      if runtimeAdapter?.supportsAccountIsolation == true, store.profile.bindsDedicatedHome {
        LabeledContent(
          "Profile Home",
          value: store.homeInitialized
            ? String(localized: "Initialized") : String(localized: "Not initialized yet")
        )
        Button("Reveal Profile Files") {
          store.send(.revealProfileFiles)
        }
        .help("Open the profile's home folder in Finder")
      }
    }
  }

  private var removalSection: some View {
    Section {
      Button(role: .destructive) {
        store.send(.removeTapped)
      } label: {
        Text("Remove Profile…")
      }
      .help("Remove this profile")
    }
  }

  private var environmentOverridesHeader: some View {
    LabeledContent {
      Button {
        store.send(.addEnvironmentOverride)
      } label: {
        Label("Add Variable", systemImage: "plus")
      }
      .help("Add an environment variable override for this profile's launches")
    } label: {
      Text("Environment Variables")
      Text("Applied only to the launched agent — the pane's shell keeps your normal environment.")
    }
  }

  private func environmentOverrideRow(
    _ override: Binding<AgentProfileEnvironmentOverride>,
    id: AgentProfileEnvironmentOverride.ID
  ) -> some View {
    HStack(spacing: 8) {
      TextField("NAME", text: override.name)
        .font(.body.monospaced())
        .frame(width: 180)
        .accessibilityLabel("Variable name")
      TextField("value", text: override.value)
        .font(.body.monospaced())
        .accessibilityLabel("Variable value")
      if let issue = AgentProfileEnvironmentPolicy.issue(for: override.wrappedValue) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.yellow)
          .help(issueDescription(issue))
          .accessibilityLabel(issueDescription(issue))
      }
      Button {
        store.send(.removeEnvironmentOverride(id))
      } label: {
        Label("Remove Variable", systemImage: "minus.circle")
          .labelStyle(.iconOnly)
      }
      .buttonStyle(.plain)
      .help("Remove this environment variable")
    }
  }

  private func environmentOverrideBinding(
    for override: AgentProfileEnvironmentOverride
  ) -> Binding<AgentProfileEnvironmentOverride> {
    Binding(
      get: {
        store.profile.environmentOverrides.first { $0.id == override.id } ?? override
      },
      set: { updatedOverride in
        var overrides = store.profile.environmentOverrides
        guard let index = overrides.firstIndex(where: { $0.id == override.id }) else { return }
        overrides[index] = updatedOverride
        $store.profile.environmentOverrides.wrappedValue = overrides
      }
    )
  }

  private func issueDescription(_ issue: AgentProfileEnvironmentPolicy.RowIssue) -> String {
    switch issue {
    case .invalidName:
      String(localized: "Not a valid environment variable name — this row is ignored at launch.")
    case .reservedName:
      String(localized: "Reserved by Prowl — this row is ignored at launch.")
    case .invalidValue:
      String(localized: "The value contains an unsupported character — this row is ignored at launch.")
    case .missingValue:
      String(localized: "No value on this Mac — enter one, or this row is ignored at launch.")
    }
  }

  private var launchPreviewSection: some View {
    Section("Launch Preview") {
      Text(
        """
        Prowl types this command into the new pane. \
        Override values travel in hidden PROWL_ENV variables, never in the command text.
        """
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      Text(previewText)
        .font(.callout.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .lineLimit(nil)
    }
  }

  private var iconRow: some View {
    HStack(alignment: .center, spacing: 12) {
      iconMenu
      VStack(alignment: .leading, spacing: 4) {
        Text("Icon")
          .font(.headline)
        Text(iconDescription)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
    }
  }

  private var iconDescription: String {
    switch store.profile.icon {
    case nil:
      String(localized: "\(AgentRuntimeAdapterRegistry.displayName(for: store.profile.runtime)) brand icon")
    case .sfSymbol:
      String(localized: "Custom SF Symbol")
    case .some(let icon) where icon.isTintable:
      String(localized: "Custom SVG image. It takes the color of the profile.")
    case .some:
      String(localized: "Custom image. It keeps its own colors.")
    }
  }

  private var colorRow: some View {
    HStack {
      Text("Color")
      Spacer(minLength: 0)
      ColorChoiceSwatches(selection: store.profile.color) {
        store.send(.setColor($0))
      }
    }
    .help("Tints the brand icon, a symbol, or an SVG image")
  }

  private func presentImageImporter() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image, .svg]
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.prompt = String(localized: "Choose")
    panel.message = String(localized: "Choose an image to use as the icon of this profile.")
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      store.send(.importIconImage(url))
    }
  }

  private var iconMenu: some View {
    Menu {
      Button("Choose Symbol…") {
        isIconPickerPresented = true
      }
      Button("Choose Image…") {
        presentImageImporter()
      }
      if store.profile.icon != nil {
        Divider()
        Button("Clear Icon", role: .destructive) {
          store.send(.setIcon(nil))
        }
      }
    } label: {
      iconPreviewTile
    }
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .overlay {
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .stroke(Color.accentColor.opacity(isHoveringIconTile ? 0.65 : 0), lineWidth: 1.5)
    }
    .onHover { isHoveringIconTile = $0 }
    .pointerStyle(.link)
    .animation(.easeOut(duration: 0.12), value: isHoveringIconTile)
    .help("Click the icon preview to pick a symbol or import an image")
  }

  private var iconPreviewTile: some View {
    AgentProfileIconImage(source: store.profile.iconSource, pointSize: 22)
      .frame(width: 40, height: 40)
      .background(Color.secondary.opacity(0.12), in: .rect(cornerRadius: 8))
      .contentShape(.rect(cornerRadius: 8))
      .accessibilityLabel("Agent icon picker")
  }

  private func optionalTextRow(
    title: String,
    prompt: String,
    text: Binding<String?>
  ) -> some View {
    LabeledContent(title) {
      TextField("", text: optionalTextBinding(for: text), prompt: Text(prompt))
        .accessibilityLabel(title)
    }
  }

  private func suggestedTextRow(
    title: String,
    prompt: String,
    text: Binding<String?>,
    suggestions: [String],
    moreSuggestions: [String] = []
  ) -> some View {
    let selection = suggestionSelection(for: text, suggestions: suggestions + moreSuggestions)
    return HStack {
      Text(title)
      Spacer()
      HStack(spacing: 4) {
        TextField("", text: optionalTextBinding(for: text), prompt: Text(prompt))
          .textFieldStyle(.plain)
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .accessibilityLabel(title)
        Menu {
          Picker("", selection: selection) {
            Text("Runtime Default").tag(AgentProfileSuggestionSelection.runtimeDefault)
            ForEach(suggestions, id: \.self) { suggestion in
              Text(suggestion).tag(AgentProfileSuggestionSelection.suggestion(suggestion))
            }
            if case .custom = selection.wrappedValue {
              Text("Custom Value").tag(selection.wrappedValue)
            }
          }
          .pickerStyle(.inline)
          .labelsHidden()
          if !moreSuggestions.isEmpty {
            Menu("More Models") {
              Picker("", selection: selection) {
                ForEach(moreSuggestions, id: \.self) { suggestion in
                  Text(suggestion).tag(AgentProfileSuggestionSelection.suggestion(suggestion))
                }
              }
              .pickerStyle(.inline)
              .labelsHidden()
            }
          }
        } label: {
          Image(systemName: "chevron.up.chevron.down")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("\(title) suggestions")
        .help("Pick a known value, or type any value.")
      }
    }
  }

  private func optionalTextBinding(for text: Binding<String?>) -> Binding<String> {
    Binding(
      get: { text.wrappedValue ?? "" },
      set: { value in
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        text.wrappedValue = trimmed.isEmpty ? nil : value
      }
    )
  }

  private func suggestionSelection(
    for text: Binding<String?>,
    suggestions: [String]
  ) -> Binding<AgentProfileSuggestionSelection> {
    Binding(
      get: { AgentProfileSuggestionSelection(value: text.wrappedValue, suggestions: suggestions) },
      set: { text.wrappedValue = $0.value }
    )
  }

  private var previewText: String {
    let plan = try? AgentProfileLaunchPlanner.plan(
      for: store.profile,
      homeBaseDirectory: ProwlPaths.agentProfileHomesDirectory
    )
    return plan?.previewText ?? String(localized: "Unavailable")
  }

  /// The selected model's own effort levels when the catalog knows them, so
  /// the menu does not offer an effort that the model rejects.
  private var effortSuggestions: [String] {
    displayedModelCatalog?.reasoningEfforts(for: store.profile.model)
      ?? runtimeAdapter?.reasoningEffortSuggestions ?? []
  }

  /// The built-in list stands in until the installed agent's catalog loads.
  private var displayedModelCatalog: AgentModelCatalog? {
    guard let loadedModelCatalog, loadedModelCatalog.key == modelCatalogKey else {
      return AgentModelCatalog.builtIn(for: store.profile.runtime)
    }
    return loadedModelCatalog.catalog
  }

  private var modelCatalogKey: ModelCatalogKey {
    ModelCatalogKey(
      runtime: store.profile.runtime,
      dedicatedHome: store.profile.bindsDedicatedHome
        ? AgentProfileLaunchPlanner.dedicatedHomeDirectory(
          for: store.profile.id,
          base: ProwlPaths.agentProfileHomesDirectory
        )
        : nil
    )
  }

  private var runtimeAdapter: (any AgentRuntimeAdapter)? {
    AgentRuntimeAdapterRegistry.profileAdapter(for: store.profile.runtime)
  }
}

private struct ModelCatalogKey: Hashable {
  let runtime: AgentProfileRuntime
  let dedicatedHome: URL?
}

private struct LoadedModelCatalog {
  let key: ModelCatalogKey
  let catalog: AgentModelCatalog?
}
