import Sharing
import SwiftUI

/// A notice at the top of a Settings page that edits the user-global settings: Prowl does not
/// save a change that belongs to a file that it cannot read or write, so the page must say so
/// (docs-ai 101).
struct UserSettingsProblemsSection: View {
  @SharedReader(.userGlobalSettingsProblemFiles) private var paths

  var body: some View {
    if !paths.isEmpty {
      Section {
        VStack(alignment: .leading, spacing: 6) {
          Label("Some changes are not saved", systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          Text(
            """
            Prowl cannot read or write these files. It does not change them, and it does not save \
            the settings that belong to them. Repair the files: Prowl reads them again at once.
            """
          )
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          ForEach(paths, id: \.self) { path in
            HStack(spacing: 8) {
              Text(Self.displayPath(path))
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
              Spacer(minLength: 0)
              Button {
                WorkflowSettingsClient.reveal(URL(filePath: path))
              } label: {
                Label("Show in Finder", systemImage: "folder")
                  .labelStyle(.iconOnly)
              }
              .buttonStyle(.borderless)
              .help("Show this file in Finder")
            }
          }
        }
      }
    }
  }

  /// The path with the home folder as `~`.
  nonisolated static func displayPath(_ path: String, home: String = NSHomeDirectory()) -> String {
    guard path.hasPrefix(home + "/") else { return path }
    return "~" + path.dropFirst(home.count)
  }
}
