import ComposableArchitecture
import ProwlCLIShared
import SwiftUI

struct ClosedMissionLogView: View {
  let store: StoreOf<ClosedMissionLogFeature>

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Log of “\(store.mission.name)”")
          .font(.title3)
          .lineLimit(2)
        Text("The events up to this close, as in prowl mission log.")
          .foregroundStyle(.secondary)
      }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 6) {
          ForEach(store.events, id: \.sequence) { ClosedMissionEventView(event: $0) }
          if store.didFail {
            Text("Prowl could not read the log.")
              .foregroundStyle(.red)
          }
          if store.hasMore || store.didFail {
            Button(store.didFail ? "Try Again" : "Show More") { store.send(.showMoreTapped) }
              .controlSize(.small)
              .disabled(store.isReading)
              .help(store.didFail ? "Read the log again" : "Show the next events")
              .accessibilityIdentifier("mission-log-more")
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
      }
      .background(.background.secondary, in: .rect(cornerRadius: 6))
      HStack {
        Spacer()
        Button("Done") { store.send(.doneTapped) }
          .keyboardShortcut(.defaultAction)
          .help("Close the log (Return)")
          .accessibilityIdentifier("mission-log-done")
      }
    }
    .padding(20)
    .frame(width: 560, height: 440)
    // Escape too. A button can have only one shortcut.
    .onExitCommand { store.send(.doneTapped) }
    .task { store.send(.task) }
  }
}

private struct ClosedMissionEventView: View {
  let event: MissionLogEvent

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(verbatim: time)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .frame(width: 130, alignment: .leading)
      VStack(alignment: .leading, spacing: 1) {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(verbatim: event.kind)
            .fontDesign(.monospaced)
          if let member = event.member { Text(verbatim: member).foregroundStyle(.secondary) }
        }
        Text(verbatim: [event.task, event.actor].compactMap(\.self).joined(separator: " · "))
          .foregroundStyle(.tertiary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
    }
    .font(.caption)
    .textSelection(.enabled)
    .accessibilityElement(children: .combine)
  }

  private var time: String {
    guard let date = try? Date(event.time, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else {
      return event.time
    }
    return date.formatted(.dateTime.month().day().hour().minute().second())
  }
}
