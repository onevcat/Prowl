import ProjectDescription

// The macOS app. `make generate` turns this manifest into `App/Prowl.xcodeproj`; the generated
// project is not in Git. Build settings are in `Config/*.xcconfig`.

func configurations(
  _ name: String,
  debug: SettingsDictionary = [:],
  release: SettingsDictionary = [:]
) -> [Configuration] {
  [
    .debug(name: .debug, settings: debug, xcconfig: "Config/\(name)-Debug.xcconfig"),
    .release(name: .release, settings: release, xcconfig: "Config/\(name)-Release.xcconfig"),
  ]
}

// Folders that Xcode copies into the app bundle, each as one folder. The Makefile stages the
// ignored ones; `git-wt` is a submodule. They must exist before generation (`make generate`
// checks this).
let bundledFolders: [Path] = [
  "Resources/docs",
  "Resources/workflows",
  "Resources/skills",
  "Resources/ghostty",
  "Resources/terminfo",
  "Resources/prowl-cli",
  "Resources/agent-hooks",
  "../ThirdParty/git-wt",
]

let verifyGitWtScript = """
  WT_SCRIPT="${PROJECT_DIR}/../ThirdParty/git-wt/wt"
  if [ ! -f "$WT_SCRIPT" ]; then
    echo "error: Missing $WT_SCRIPT. Run: git submodule update --init ThirdParty/git-wt" >&2
    exit 1
  fi
  if [ ! -x "$WT_SCRIPT" ]; then
    echo "error: $WT_SCRIPT is not executable." >&2
    exit 1
  fi
  """

let verifyEmbeddedToolsScript = """
  for TOOL in prowl-cli/prowl prowl-mirror-relay/prowl-mirror-relay; do
    BIN="${PROJECT_DIR}/Resources/$TOOL"
    if [ ! -x "$BIN" ]; then
      echo "error: Missing executable $BIN. Run: make embed-cli-debug" >&2
      exit 1
    fi
  done
  """

// Ghostty's shell integration runs `$GHOSTTY_BIN_DIR/ghostty`, and libghostty sets that
// folder to `Contents/MacOS`. The app executable runs Ghostty CLI actions when it starts
// under this name (docs-ai 085). The symlink is relative so that the signed bundle can move.
let linkGhosttyCLIScript = """
  ln -sfh "$EXECUTABLE_NAME" "$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/ghostty"
  """

// The regular Prowl scheme keeps all tests in ProwlTests for Xcode and -only-testing.
// Make supplies a file partition to the hidden schemes. Keep the extra targets
// empty for indexing when the partition is absent.
let testTargets: [Target] = (0..<9).map { index in
  let name = index == 0 ? "ProwlTests" : "ProwlTests\(index)"
  let exclusions = index == 0 ? "$(PROWL_SKIP_ProwlTests)" : "$(PROWL_SKIP_\(name):default=*.swift)"
  return .target(
    name: name,
    destinations: .macOS,
    product: .unitTests,
    bundleId: "com.onevcat.prowlTests" + (index == 0 ? "" : String(index)),
    infoPlist: nil,
    // `Fixtures` goes into the test bundle as one folder, not as separate files.
    resources: [.folderReference(path: "Tests/Fixtures")],
    buildableFolders: [
      .folder("Tests", exceptions: .exceptions([.exception(excluded: ["Fixtures"])]))
    ],
    dependencies: [
      .target(name: "Prowl"),
      .package(product: "DependenciesTestSupport"),
      .package(product: "OrderedCollections"),
      .package(product: "ProwlCLIShared"),
    ],
    settings: .settings(
      base: [
        "EXCLUDED_SOURCE_FILE_NAMES": .string(exclusions),
        "OTHER_SWIFT_FLAGS": "$(inherited) $(PROWL_TEST_FLAGS)",
      ],
      configurations: configurations("Tests"),
      defaultSettings: .none
    )
  )
}

func checkScheme(_ name: String, targets: [Target]) -> Scheme {
  .scheme(
    name: name,
    hidden: true,
    buildAction: .buildAction(targets: ["Prowl"]),
    testAction: .targets(
      targets.map { .testableTarget(target: .target($0.name), parallelization: .enabled) },
      // Parallelize bundles. Within a host, TestStore can move unrelated work to the main thread.
      arguments: .arguments(environmentVariables: ["SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH": "1"]),
      configuration: .debug,
      options: .options(language: "en", region: "US")
    )
  )
}

let project = Project(
  name: "Prowl",
  options: .options(
    automaticSchemesOptions: .disabled,
    defaultKnownRegions: ["en", "Base", "zh-Hans"],
    developmentRegion: "en",
    disableBundleAccessors: true,
    disableSynthesizedResourceAccessors: true
  ),
  packages: [
    .package(path: "../Shared"),
    .package(url: "https://github.com/pointfreeco/swift-case-paths", from: "1.7.2"),
    .package(url: "https://github.com/sparkle-project/Sparkle", .exact("2.9.2")),
    .package(url: "https://github.com/pointfreeco/swift-dependencies", from: "1.10.1"),
    .package(url: "https://github.com/pointfreeco/swift-composable-architecture", from: "1.0.0"),
    .package(url: "https://github.com/getsentry/sentry-cocoa/", from: "9.0.0"),
    .package(url: "https://github.com/PostHog/posthog-ios.git", from: "3.38.0"),
    .package(url: "https://github.com/onevcat/YiTong.git", from: "0.2.0"),
    .package(url: "https://github.com/onevcat/GlyphonKit.git", from: "0.1.0"),
  ],
  settings: .settings(configurations: configurations("Project"), defaultSettings: .none),
  targets: [
    .target(
      name: "Prowl",
      destinations: .macOS,
      product: .app,
      productName: "Prowl",
      bundleId: "com.onevcat.prowl",
      infoPlist: .file(path: "Config/Info.plist"),
      // Sources that the app shares with the mirror clients and the relay process. The app
      // compiles them into its own module.
      sources: [
        "../Mirror/Shared/*.swift",
        "../Mirror/Relay/Sources/MirrorRelayProtocol/*.swift",
      ],
      // `Credits.rtf` at the bundle root is what the standard About panel shows: the
      // license terms that redistribution must carry, and the Ghostty notice.
      resources: .resources(
        bundledFolders.map { .folderReference(path: $0) } + [.glob(pattern: "Resources/Credits.rtf")]
      ),
      buildableFolders: ["Sources"],
      copyFiles: [
        .resources(
          name: "Embed mirror relay",
          subpath: "prowl-mirror-relay",
          files: [.glob(pattern: "Resources/prowl-mirror-relay/prowl-mirror-relay", codeSignOnCopy: true)]
        )
      ],
      scripts: [
        .pre(script: verifyGitWtScript, name: "Verify git-wt script", basedOnDependencyAnalysis: false),
        .pre(
          script: verifyEmbeddedToolsScript,
          name: "Verify prowl-cli binary",
          basedOnDependencyAnalysis: false
        ),
        .post(
          script: linkGhosttyCLIScript,
          name: "Link ghostty CLI entry",
          outputPaths: ["$(TARGET_BUILD_DIR)/$(EXECUTABLE_FOLDER_PATH)/ghostty"],
          basedOnDependencyAnalysis: false
        ),
      ],
      dependencies: [
        .package(product: "ProwlCLIShared"),
        .package(product: "ComposableArchitecture"),
        .package(product: "Dependencies"),
        .package(product: "CasePaths"),
        .package(product: "Sentry"),
        .package(product: "PostHog"),
        .package(product: "Sparkle"),
        .package(product: "YiTong"),
        .package(product: "GlyphonKit"),
        .xcframework(path: "Frameworks/GhosttyKit.xcframework"),
        .sdk(name: "Carbon", type: .framework),
      ],
      settings: .settings(
        // Tuist derives the product name and the bundle identifier from the target, and its
        // values override the xcconfig files. The Debug app has its own name and identifier
        // so that it can be installed next to the release app.
        configurations: configurations(
          "App",
          debug: ["PRODUCT_NAME": "Prowl Debug", "PRODUCT_BUNDLE_IDENTIFIER": "com.onevcat.prowl.debug"]
        ),
        defaultSettings: .none
      )
    ),
  ] + testTargets,
  schemes: [
    checkScheme("ProwlChecks", targets: testTargets),
    checkScheme("ProwlCIChecks", targets: Array(testTargets.prefix(3))),
    .scheme(
      name: "Prowl",
      buildAction: .buildAction(targets: ["Prowl"]),
      testAction: .targets(
        [.testableTarget(target: "ProwlTests", parallelization: .enabled)],
        // Most suites run on the main actor, so wider parallelism only queues tests behind it:
        // the total time stays the same, but each test's reported duration then holds a minute
        // of queue time. Eight keeps the total within a few percent and the durations real.
        arguments: .arguments(environmentVariables: ["SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH": "8"]),
        configuration: .debug,
        // Tests assert on English copy.
        options: .options(language: "en", region: "US")
      ),
      runAction: .runAction(configuration: .debug, executable: "Prowl"),
      archiveAction: .archiveAction(configuration: .release),
      profileAction: .profileAction(configuration: .debug, executable: "Prowl"),
      analyzeAction: .analyzeAction(configuration: .debug)
    )
  ]
)
