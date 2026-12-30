import ComposableArchitecture

@testable import Prowl

extension DependencyValues {
  mutating func useCleanArchive() {
    uuid = .incrementing
    gitClient.archiveRevision = { .init(head: "abc", branch: $0.name) }
    gitClient.githubRemoteInfos = { _ in [] }
    gitClient.removalRisks = { _, _ in [] }
  }
}
