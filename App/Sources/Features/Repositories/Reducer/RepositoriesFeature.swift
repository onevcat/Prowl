import AppKit
import ComposableArchitecture
import Foundation
import IdentifiedCollections
import PostHog
import ProwlCLIShared
import SwiftUI

nonisolated let githubIntegrationRecoveryInterval: Duration = .seconds(15)
nonisolated let worktreeCreationProgressLineLimit = 200
nonisolated let worktreeCreationProgressUpdateStride = 20
nonisolated let archiveScriptProgressLineLimit = 200
let secondsPerDay: Double = 86_400
let repositoriesLogger = ProwlLogger("RepositoriesFeature")

nonisolated struct WorktreeCreationProgressUpdateThrottle {
  private let stride: Int
  private var hasEmittedFirstLine = false
  private var unsentLineCount = 0

  init(stride: Int) {
    precondition(stride > 0)
    self.stride = stride
  }

  mutating func recordLine() -> Bool {
    unsentLineCount += 1
    if !hasEmittedFirstLine {
      hasEmittedFirstLine = true
      unsentLineCount = 0
      return true
    }
    if unsentLineCount >= stride {
      unsentLineCount = 0
      return true
    }
    return false
  }

  mutating func flush() -> Bool {
    guard unsentLineCount > 0 else {
      return false
    }
    unsentLineCount = 0
    return true
  }
}

struct PendingSidebarReveal: Equatable, Sendable {
  let id: Int
  let target: SidebarScrollID
}

/// The title prompt for a new or renamed sidebar group (docs-ai 086).
struct GroupTitlePrompt: Equatable, Identifiable, Sendable {
  enum Target: Equatable, Hashable, Sendable {
    case newGroup(containing: Repository.ID)
    case newEmptyGroup
    case rename(RepositoryGroup.ID)
  }

  let target: Target
  let currentTitle: String

  var id: Target { target }
}

/// The SF Symbol picker for a sidebar group icon (docs-ai 086).
struct GroupSymbolPicker: Equatable, Identifiable, Sendable {
  let groupID: RepositoryGroup.ID
  let currentSymbol: String?

  var id: RepositoryGroup.ID { groupID }
}

struct PendingRenameBranchRequest: Equatable, Identifiable, Sendable {
  let id: Int
  let worktreeID: Worktree.ID
  let currentName: String
}

struct DeleteWorktreeConfirmation: Equatable, Identifiable {
  let id: Int
  let title: String
  let message: String
  let targets: [RepositoriesFeature.DeleteWorktreeTarget]
  var deleteBranch: Bool
}

struct ForceDeleteBranchRequest: Equatable {
  let branchName: String
  let repositoryLocation: RepositoryLocation
  let errorMessage: String
}

// Result of refreshing one workspace child repository's live status: current
// branch, uncommitted diff counts, and (when GitHub integration is available)
// the PR for that branch.
nonisolated struct WorkspaceChildInfoUpdate: Equatable, Sendable {
  let id: String
  let branch: String?
  let lineChanges: GitLineChanges?
  let pullRequest: GithubPullRequest?
}

struct RemoveWorkspaceConfirmation: Equatable {
  struct BranchOption: Equatable, Identifiable {
    let id: String
    let repositoryName: String
    let branchName: String
    var isSelected = false
  }

  let repositoryID: Repository.ID
  let workspaceTitle: String
  let rootPath: String
  var deleteFiles = false
  var branchOptions: [BranchOption] = []
}

@Reducer
struct RepositoriesFeature {
  enum CancelID {
    static let load = "repositories.load"
    static let toastAutoDismiss = "repositories.toastAutoDismiss"
    static let githubIntegrationAvailability = "repositories.githubIntegrationAvailability"
    static let githubIntegrationRecovery = "repositories.githubIntegrationRecovery"
    static let worktreePromptLoad = "repositories.worktreePromptLoad"
    static let worktreePromptValidation = "repositories.worktreePromptValidation"
    static let workspaceCreation = "repositories.workspaceCreation"
    static let workspaceRootPathResolution = "repositories.workspaceRootPathResolution"
    static let workspaceChildrenRefresh = "repositories.workspaceChildrenRefresh"
    static let archivedWorktreesSave = "repositories.archivedWorktreesSave"
    static func archiveScript(_ worktreeID: Worktree.ID) -> String {
      "repositories.archiveScript.\(worktreeID)"
    }
    static func delayedPRRefresh(_ worktreeID: Worktree.ID) -> String {
      "repositories.delayedPRRefresh.\(worktreeID)"
    }
    static let branchNameSuggestion = "repositories.branchNameSuggestion"
    static let mergedWorktreeRemovalCheck = "repositories.mergedWorktreeRemovalCheck"
    static func remoteRefreshTimer(_ repositoryID: Repository.ID) -> String {
      "repositories.remoteRefreshTimer.\(repositoryID)"
    }
    static func remoteRefreshRun(_ repositoryID: Repository.ID) -> String {
      "repositories.remoteRefreshRun.\(repositoryID)"
    }
    static func remoteConnectionHold(_ repositoryID: Repository.ID) -> String {
      "repositories.remoteConnectionHold.\(repositoryID)"
    }
    static func iconDetection(_ repositoryID: Repository.ID) -> String {
      "repositories.iconDetection.\(repositoryID)"
    }
  }

  @CasePathable
  enum WorktreeCreationAction: Equatable {
    case promptCanceled
    case promptDismissed
    case createRandomWorktree
    case createRandomWorktreeInRepository(Repository.ID)
    case createWorktreeInRepository(
      repositoryID: Repository.ID,
      nameSource: WorktreeCreationNameSource,
      baseRefSource: WorktreeCreationBaseRefSource,
      fetchRemote: Bool,
      placement: WorktreePlacementOverride = WorktreePlacementOverride(),
      /// `.background` keeps the selection, shows no alert, checks the base ref, and keeps
      /// the outcome in `backgroundWorktreeCreationOutcomes` (docs-ai 013.003).
      origin: WorktreeCreationOrigin = .interactive
    )
    /// The prompt could not load, such as when a remote host's home could not be read.
    case promptLoadFailed(message: String)
    case promptedWorktreeCreationDataLoaded(
      repositoryID: Repository.ID,
      baseRefOptions: [String],
      automaticBaseRef: String,
      selectedBaseRef: String?,
      /// The host's home for a remote repository, which places its worktrees; nil when
      /// it could not be read, and for a local repository.
      remoteHomeDirectory: String? = nil
    )
    case startPromptedWorktreeCreation(
      repositoryID: Repository.ID,
      branchName: String,
      baseRef: String?,
      placement: WorktreePlacementOverride = WorktreePlacementOverride()
    )
    case promptedWorktreeCreationChecked(
      repositoryID: Repository.ID,
      branchName: String,
      baseRef: String?,
      fetchRemote: Bool,
      placement: WorktreePlacementOverride = WorktreePlacementOverride(),
      duplicateMessage: String?
    )
    case pendingWorktreeProgressUpdated(id: Worktree.ID, progress: WorktreeCreationProgress)
    case createRandomWorktreeSucceeded(
      Worktree,
      repositoryID: Repository.ID,
      pendingID: Worktree.ID,
      origin: WorktreeCreationOrigin = .interactive,
      /// The ref that the branch started at; empty for `HEAD`.
      baseRef: String = "",
      /// The message of the fetch that failed before the creation.
      fetchFailure: String? = nil
    )
    case createRandomWorktreeFailed(
      title: String,
      message: String,
      pendingID: Worktree.ID,
      previousSelection: Worktree.ID?,
      repositoryID: Repository.ID,
      repositoryLocation: RepositoryLocation,
      name: String?,
      /// The directory this attempt created, if any. Cleanup removes only this directory.
      worktreeLocation: RepositoryLocation?,
      failure: WorktreeCreationFailure = .creationFailed(""),
      origin: WorktreeCreationOrigin = .interactive,
      /// The last lines that the creation printed.
      outputTail: [String] = [],
      /// The branch that this attempt asked git to make; nil when it did not ask. The cleanup
      /// deletes only a branch that git made in this attempt (`.created`).
      branch: WorktreeCreationBranch? = nil
    )
    /// The caller took the outcome, or gave up. A later outcome of the request is not kept.
    case backgroundCreationOutcomeConsumed(UUID)
    /// The cleanup of the failed attempt with this pending row ID ended. A background attempt
    /// keeps its `outcome` only now, so that its caller does not answer while the worktree is
    /// on the disk.
    case creationCleanupFinished(Worktree.ID, origin: WorktreeCreationOrigin, outcome: WorktreeCreationOutcome)
    case consumeSetupScript(Worktree.ID)
    case consumeTerminalFocus(Worktree.ID)
  }

  @CasePathable
  enum WorktreeLifecycleAction: Equatable {
    case requestArchiveWorktree(Worktree.ID, Repository.ID)
    case requestArchiveWorktrees([ArchiveWorktreeTarget])
    case archiveWorktreeConfirmed(Worktree.ID, Repository.ID, automatic: Bool = false)
    case requestCloseWorktreeMissions([Worktree.ID])
    case closeWorktreeMissions(MissionProtection)
    case dismissMissionProtection
    /// Archives for a caller that waits (docs-ai 013.003): no alert and no toast, an alert
    /// that shows stays, and the outcome goes to `backgroundWorktreeArchiveOutcomes`.
    case archiveWorktreeInBackground(requestID: UUID, Worktree.ID, Repository.ID)
    /// The caller took the outcome, or gave up. A later outcome of the request is not kept.
    case backgroundArchiveOutcomeConsumed(UUID)
    case archiveScriptProgressUpdated(worktreeID: Worktree.ID, progress: ArchiveScriptProgress)
    case archiveScriptSucceeded(
      worktreeID: Worktree.ID, repositoryID: Repository.ID, identity: ArchivedWorktree.Identity? = nil)
    case archiveScriptFailed(worktreeID: Worktree.ID, message: String, exitCode: Int32? = nil)
    case archiveWorktreeApply(Worktree.ID, Repository.ID, identity: ArchivedWorktree.Identity? = nil)
    case unarchiveWorktree(Worktree.ID)
    case requestDeleteWorktree(Worktree.ID, Repository.ID)
    case requestDeleteWorktrees([DeleteWorktreeTarget])
    case deleteWorktreePromptDeleteBranchChanged(Bool)
    case deleteWorktreePromptConfirmed
    case deleteWorktreePromptDismissed
    case deleteWorktreeConfirmed(Worktree.ID, Repository.ID, deleteBranch: Bool, automatic: Bool = false)
    case worktreeDeleted(
      Worktree.ID,
      repositoryID: Repository.ID,
      selectionWasRemoved: Bool,
      nextSelection: Worktree.ID?,
      forceDeleteBranchRequest: ForceDeleteBranchRequest?
    )
    case deleteWorktreeFailed(String, worktreeID: Worktree.ID, expiry: ArchiveInspection? = nil)
    case forceDeleteBranchConfirmed(ForceDeleteBranchRequest)
    case forceDeleteBranchFailed(String)
  }

  @CasePathable
  enum WorktreeOrderingAction: Equatable {
    /// A sidebar drag of a repository or a group (docs-ai 086 S2).
    case sidebarItemMoved(SidebarDragItem, SidebarDropDestination)
    case pinnedWorktreesMoved(repositoryID: Repository.ID, IndexSet, Int)
    case unpinnedWorktreesMoved(repositoryID: Repository.ID, IndexSet, Int)
    case pinWorktree(Worktree.ID)
    case unpinWorktree(Worktree.ID)
    case worktreeNotificationReceived(Worktree.ID)
    case setSidebarDragActive(Bool)
    case setMoveNotifiedWorktreeToTop(Bool)
  }

  @CasePathable
  enum SidebarGroupAction: Equatable {
    case newGroupRequested(containing: Repository.ID)
    case newEmptyGroupRequested
    case renameGroupRequested(RepositoryGroup.ID)
    case titlePromptSubmitted(String)
    case titlePromptCanceled
    case moveRepositoryToGroup(Repository.ID, RepositoryGroup.ID)
    case removeRepositoryFromGroup(Repository.ID)
    case setGroupColor(RepositoryGroup.ID, RepositoryColorChoice?)
    case setGroupIcon(RepositoryGroup.ID, RepositoryIconSource?)
    case chooseGroupSymbolRequested(RepositoryGroup.ID)
    case symbolPickerApplied(String?)
    case symbolPickerCanceled
    case importGroupImage(RepositoryGroup.ID, URL)
    case groupImageImported(RepositoryGroup.ID, importID: UUID, filename: String)
    case groupImageImportFailed(RepositoryGroup.ID, importID: UUID, message: String)
    case ungroup(RepositoryGroup.ID)
  }

  @CasePathable
  enum GithubIntegrationAction: Equatable {
    case delayedPullRequestRefresh(Worktree.ID)
    case repositoryPullRequestRefreshRequested(repositoryLocation: RepositoryLocation, worktreeIDs: [Worktree.ID])
    case refreshGithubIntegrationAvailability
    case githubIntegrationAvailabilityUpdated(Bool)
    case gitlabHostsFound
    case repositoryPullRequestRefreshCompleted(Repository.ID)
    case pullRequestRefreshBatchCountResolved(
      repositoryID: Repository.ID,
      hosts: Set<String>,
      remotePriorities: [String: Int]
    )
    case repositoryPullRequestsLoaded(
      repositoryID: Repository.ID,
      pullRequestsByWorktreeID: [Worktree.ID: GithubPullRequest?]
    )
    case setGithubIntegrationEnabled(Bool)
    case setMergedWorktreeAction(MergedWorktreeAction?)
    case pullRequestAction(Worktree.ID, PullRequestAction)
    case pullRequestRefreshBatchOutcome(PullRequestRefreshCoordinator.Outcome)
    case rateLimitBlocksChanged([GithubRateLimitBlock])
    case retryRateLimitedRequests
  }

  @CasePathable
  enum RepositoryManagementAction: Equatable {
    case openRepositories([URL])
    /// Folders that Finder or the Dock asked to open. They open through `openRepositories` once
    /// the saved list has restored and no other add/open is in flight.
    case openSystemFolders([URL])
    /// Adds a remote folder that the Add Remote Folder sheet checked (docs-ai 084 C1).
    case openRemoteRepository(RepositoryLocation, kind: Repository.Kind)
    /// Adds folders for a caller that waits for the outcomes, which go to
    /// `backgroundRepositoryAddOutcomes[requestID]`. It shows no alert and keeps the
    /// selection (docs-ai 099 A2).
    case addRepositoriesInBackground(requestID: UUID, [URL])
    /// As `addRepositoriesInBackground`, for entries that the caller already resolved and
    /// checked (docs-ai 099 B2): the add saves them as they are and resolves nothing again.
    case addRepositoryEntriesInBackground(requestID: UUID, [PersistedRepositoryEntry])
    case repositoriesAdded(RepositoryAddOrigin, [RepositoryAddOutcome])
    /// The caller took the outcomes, or gave up. Later outcomes of the request are not kept.
    case backgroundRepositoryAddOutcomesConsumed(UUID)
    case openRepositoriesFinished(
      [Repository],
      failures: [LoadFailure],
      roots: [RepositoryLocation],
      /// Remote repositories that the load kept as they were (docs-ai 084 B3f).
      reusedRemoteRepositoryIDs: Set<Repository.ID> = [],
      /// `State.worktreeCreationGeneration` when the load started.
      creationGeneration: Int = 0
    )
    case requestRemoveRepository(Repository.ID)
    case requestRemoveFailedRepository(Repository.ID)
    case removeFailedRepository(Repository.ID)
    case removeWorkspaceDeleteFilesChanged(Bool)
    case removeWorkspaceDeleteBranchChanged(String, Bool)
    case removeWorkspacePromptDismissed
    case removeWorkspacePromptConfirmed
    case workspaceCleanupReportedFailures(
      repositoryID: Repository.ID,
      rootPath: String,
      failedRepositoryNames: [String],
      selectionWasRemoved: Bool
    )
    case repositoryRemoved(Repository.ID, selectionWasRemoved: Bool)
    /// A removal saved the list without the project.
    case repositoryEntryRemoved
    case openRepositorySettings(Repository.ID)
    /// `filename` is the already-imported icon asset; scans that find
    /// no valid candidate end silently. Commit guards run in the
    /// reducer, which deletes the asset again when a guard fails.
    case repositoryIconDetected(Repository.ID, filename: String)
    case cancelPendingIconDetections
  }

  @CasePathable
  enum WorkspaceCreationAction: Equatable {
    case promptRequested
    case defaultRootPathResolved(path: String, requestedRootPath: String)
    case promptCanceled
    case promptDismissed
    case createWorkspace(ProjectWorkspaceCreationDraft)
    case workspaceCreated(URL)
    case workspaceCreationFailed(String)
  }

  @CasePathable
  enum WorkspaceEditingAction: Equatable {
    /// Opens the editor on an existing workspace. `removingChildID` is a
    /// child working-directory path (sidebar row id) to pre-mark for removal.
    case promptRequested(Repository.ID, removingChildID: String?)
    case promptLoaded(Repository.ID, ProjectWorkspace, removingChildID: String?)
    case promptCanceled
    case promptDismissed
    case saveWorkspace(ProjectWorkspaceUpdateRequest)
    case workspaceSaved(Repository.ID, cleanupFailures: [ProjectWorkspaceCleanupFailure])
    case workspaceSaveFailed(String)
  }

  @ObservableState
  struct State: Equatable {
    var repositories: IdentifiedArrayOf<Repository> = []
    var repositoryRoots: [RepositoryLocation] = []
    var sidebarLayout = SidebarLayout()
    var loadFailuresByID: [Repository.ID: String] = [:]
    var gitUnavailableRepositoryIDs: Set<Repository.ID> = []
    /// Remote folders whose host did not answer at the last load (docs-ai 084 B3e).
    var loadUnreachableRepositoryIDs: Set<Repository.ID> = []
    /// Loaded remote repositories whose last poll did not reach the host (B3f). A reload
    /// that keeps a repository as it was does not touch this mark; a poll does.
    var pollUnreachableRepositoryIDs: Set<Repository.ID> = []
    /// Loaded remote repositories whose last poll reached no usable connection for a reason
    /// the user must fix (a refused login, a changed host key, the kill switch), with that
    /// reason (docs-ai 084 C1).
    var pollConnectionFailures: [Repository.ID: String] = [:]
    /// Remote repositories whose host answered since Prowl started: a live load read them
    /// through the host, or a poll reached it. Until then a folder shows from the snapshot
    /// or as a reload kept it, and the toolbar says that Prowl is connecting.
    var answeredRemoteRepositoryIDs: Set<Repository.ID> = []
    /// Remote folders whose host could not be reached, at the last load or poll.
    var unreachableRepositoryIDs: Set<Repository.ID> {
      loadUnreachableRepositoryIDs.union(pollUnreachableRepositoryIDs)
    }
    /// Host profiles whose SSH configuration resolved to another user, host or port
    /// (docs-ai 084 C1). Every folder on such a host pauses until the user rebinds it. A
    /// load or poll that passes the authority check, or the rebind, clears the mark.
    var rebindHostProfileIDs: Set<HostProfile.ID> = []
    /// The remote git repositories that the refresh cadence polls (B3f).
    var remoteRefreshRepositoryIDs: Set<Repository.ID> = []
    var remoteRefreshInFlightIDs: Set<Repository.ID> = []
    /// Failed polls in a row, for the backoff.
    var remoteRefreshFailureCounts: [Repository.ID: Int] = [:]
    /// The remote URL fingerprint of the last poll; a change refreshes pull requests.
    var remoteRefreshFingerprints: [Repository.ID: String] = [:]
    /// True while the app is inactive or in the background.
    var isRemoteRefreshPaused = false
    /// User-defined display titles indexed by `Repository.ID`. Resolved
    /// once on repo discovery (and refreshed when settings change) so
    /// hot-path display sites — sidebar, shelf spine, canvas card,
    /// toolbar notifications, settings list — read a plain dictionary
    /// instead of subscribing to `@Shared(.repositorySettings(...))`
    /// per row per frame. Absent entries fall back to `repository.name`.
    var repositoryCustomTitles: [Repository.ID: String] = [:]
    var selection: SidebarSelection?
    var newMissionOrigin: NewMissionOrigin?
    var worktreeInfoByID: [Worktree.ID: WorktreeInfoEntry] = [:]
    // Live status for workspace child repositories, keyed by the child's
    // working-directory path. Kept separate from `worktreeInfoByID` (which is
    // pruned to tracked worktrees) because workspace children are not tracked
    // worktrees — they are metadata entries materialized inside the workspace
    // folder. Refreshed by `refreshWorkspaceChildrenEffect` on each repo reload.
    var workspaceChildInfoByID: [String: WorktreeInfoEntry] = [:]
    var workspaceChildBranchByID: [String: String] = [:]
    var selectedWorkspaceChildID: String?
    var worktreeOrderByRepository: [Repository.ID: [Worktree.ID]] = [:]
    var isOpenPanelPresented = false
    var isInitialLoadComplete = false
    var pendingWorktrees: [PendingWorktree] = []
    var pendingSetupScriptWorktreeIDs: Set<Worktree.ID> = []
    var pendingTerminalFocusWorktreeIDs: Set<Worktree.ID> = []
    var missionProtection: MissionProtection?
    var archivingWorktreeIDs: Set<Worktree.ID> = []
    var archiveScriptProgressByWorktreeID: [Worktree.ID: ArchiveScriptProgress] = [:]
    var deletingWorktreeIDs: Set<Worktree.ID> = []
    var removingRepositoryIDs: Set<Repository.ID> = []
    var pinnedWorktreeIDs: [Worktree.ID] = []
    var archivedWorktrees: [ArchivedWorktree] = []
    var archivedAutoDeletePeriod: AutoDeletePeriod?
    var archiveInspections: [Worktree.ID: ArchiveInspection] = [:]
    var archiveHolds: [Worktree.ID: ArchiveHold] = [:]
    var mergedWorktreeAction: MergedWorktreeAction?
    var moveNotifiedWorktreeToTop = true
    var lastFocusedWorktreeID: Worktree.ID?
    var preCanvasWorktreeID: Worktree.ID?
    var preCanvasTerminalTargetID: Worktree.ID?
    var preArchivedSelection: SidebarSelection?
    var preArchivedWorkspaceChildID: String?
    var preArchivedCanvasCard: CanvasCardRef?
    /// Layout (Normal / Canvas / Shelf) that was showing when the archived
    /// list was opened, so leaving the list can return to it.
    var preArchivedTopSegment: TopSegment?
    var isShelfActive: Bool = false
    var worktreeHistoryBackStack: [Worktree.ID] = []
    var worktreeHistoryForwardStack: [Worktree.ID] = []
    /// IDs of worktrees (and plain-folder repositories) that have been
    /// "opened" at least once in this session — i.e., had their
    /// terminal state created by a user selection or CLI activation.
    /// The Shelf's book list is derived from this set so a sidebar
    /// worktree that's never been touched does not appear as a spine.
    var openedWorktreeIDs: Set<Worktree.ID> = []
    /// Set while the launch layout restore re-creates tabs. `openedWorktreeIDs` fills only
    /// as tabs come back, so nothing folds until the restore finishes.
    var isLaunchLayoutRestorePending = false
    var launchRestoreMode: LaunchRestoreMode = .lastFocusedWorktree
    var shouldRestoreLastFocusedWorktree = false
    var shouldSelectFirstAfterReload = false
    var isRefreshingWorktrees = false
    /// A refresh must not cancel an add/open before it has persisted the folders.
    var isOpeningRepositories = false
    /// A refresh that arrived during an add/open runs after it instead of cancelling it.
    var needsReloadAfterOpen = false
    /// The number of worktree creations that ended with a worktree. A load or a poll carries
    /// the value from its start: a list that it read before a creation lacks the new worktree.
    var worktreeCreationGeneration = 0
    /// The `worktreeCreationGeneration` of the last creation in each repository.
    var lastWorktreeCreationGenerations: [Repository.ID: Int] = [:]
    /// Folders from Finder or the Dock that wait for the saved list to restore or an add/open to finish.
    var pendingSystemFolderURLs: [URL] = []
    /// Projects that an add from the Mac saved. The load after the add selects the first one.
    var repositoryIDsToSelectAfterAdd: [Repository.ID] = []
    /// What each background add did, by request, until its caller takes it.
    var backgroundRepositoryAddOutcomes: [UUID: [RepositoryAddOutcome]] = [:]
    /// The background adds whose caller still waits. An outcome is kept only for one of them.
    var awaitedBackgroundRepositoryAddIDs: Set<UUID> = []
    /// The branch name that each worktree creation holds, by the ID of its pending row, from
    /// the start of the attempt until its cleanup ends. A second creation of a held name in
    /// the repository is refused, so two attempts never make, or clean up, one branch.
    var worktreeCreationReservations: [Worktree.ID: WorktreeCreationReservation] = [:]
    /// What each background worktree creation did, by request, until its caller takes it.
    var backgroundWorktreeCreationOutcomes: [UUID: WorktreeCreationOutcome] = [:]
    /// The background worktree creations whose caller still waits. An outcome is kept only
    /// for one of them.
    var awaitedBackgroundWorktreeCreationIDs: Set<UUID> = []
    /// The background request that owns the archive of each worktree in flight. Only one
    /// archive runs for a worktree, so an entry tells an archive for a caller that waits
    /// from an archive that the person started.
    var backgroundWorktreeArchives: [Worktree.ID: BackgroundWorktreeArchive] = [:]
    /// What each background archive did, by request, until its caller takes it.
    var backgroundWorktreeArchiveOutcomes: [UUID: WorktreeArchiveOutcome] = [:]
    /// The background archives whose caller still waits. An outcome is kept only for one
    /// of them.
    var awaitedBackgroundWorktreeArchiveIDs: Set<UUID> = []
    var canOpenSystemFolders: Bool {
      snapshotPersistencePhase.hasLoadedLiveRepositories && !isOpeningRepositories
    }
    var statusToast: StatusToast?
    var snapshotPersistencePhase: SnapshotPersistencePhase = .idle
    var githubIntegrationAvailability: GithubIntegrationAvailability = .unknown
    /// GitHub's last complete answer for each worktree: the branch it was for, when it arrived, and
    /// how long it stays good. A periodic refresh skips a worktree whose pull request has settled
    /// until its cadence comes round, and asks at once about one that moved to another branch.
    var pullRequestRefreshCheckpointByWorktreeID: [Worktree.ID: PullRequestRefreshCadence.Checkpoint] = [:]
    /// Worktrees the next refresh must ask about whatever their cadence says: after a pull
    /// request action, or a remote change that can point a branch at other pull requests. A mark
    /// clears only when a refresh that asks about the worktree is sent, so an answer to an older
    /// request cannot undo it.
    var pullRequestRefreshForcedWorktreeIDs: Set<Worktree.ID> = []
    /// Marks a sent refresh carries until GitHub answers for their branches. Whatever is left when
    /// the refresh completes, because it failed or never reached GitHub, is marked again.
    var sentPullRequestRefreshMarks: [Repository.ID: Set<Worktree.ID>] = [:]
    /// The hosts and APIs that GitHub is refusing for their rate limit; empty while requests flow.
    var githubRateLimitBlocks: [GithubRateLimitBlock] = []
    /// The GitHub hosts of each repository's remotes, as its last pull request refresh found them.
    var githubHostsByRepositoryID: [Repository.ID: Set<String>] = [:]
    var pendingPullRequestRefreshByRepositoryID: [Repository.ID: PendingPullRequestRefresh] = [:]
    var inFlightPullRequestRefreshRepositoryIDs: Set<Repository.ID> = []
    var prRefreshBatchCountsByRepositoryID: [Repository.ID: Int] = [:]
    var prRefreshResultsByRepositoryID: [Repository.ID: [String: GithubPullRequest]] = [:]
    /// Branches confirmed as having no PR (all repos succeeded, none returned a PR).
    /// Used to clear stale PR state without flashing when only some repos succeed.
    var prRefreshNoPrBranchesByID: [Repository.ID: Set<String>] = [:]
    /// Repositories with at least one failed host batch in the current refresh cycle.
    /// A failure means branch status on that host is unknown, so confirmed-no-PR
    /// clears from the healthy hosts must be suppressed regardless of arrival order.
    var prRefreshFailedBatchRepositoryIDs: Set<Repository.ID> = []
    /// The GitLab host that did not answer in the current refresh cycle.
    var prRefreshUncheckedHostByRepositoryID: [Repository.ID: String] = [:]
    /// Cross-host PR refresh batches complete independently; keep the intended remote
    /// order so same-branch collisions are resolved by priority, not arrival time.
    var prRefreshRemotePrioritiesByRepositoryID: [Repository.ID: [String: Int]] = [:]
    var prRefreshResultPrioritiesByRepositoryID: [Repository.ID: [String: Int]] = [:]
    var queuedPullRequestRefreshByRepositoryID: [Repository.ID: PendingPullRequestRefresh] = [:]
    var codeHostByRepositoryID: [Repository.ID: CodeHost] = [:]
    var sidebarSelectedWorktreeIDs: Set<Worktree.ID> = []
    @Shared(.appStorage("prowlCreatedWorktreeIDs")) var prowlCreatedWorktreeIDs: [Worktree.ID] = []
    /// Last "Also delete local branch" choice confirmed in the manual delete
    /// dialog; preselects the toggle next time.
    @Shared(.appStorage("deleteBranchOnManualWorktreeDelete")) var deleteBranchOnManualWorktreeDelete = false
    var nextDeleteWorktreeConfirmationID = 0
    var deleteWorktreeConfirmation: DeleteWorktreeConfirmation?
    var mergedWorktreeCleanup: MergedWorktreeCleanup?
    var removeWorkspaceConfirmation: RemoveWorkspaceConfirmation?
    var pendingForceDeleteBranchRequests: [ForceDeleteBranchRequest] = []
    var nextPendingSidebarRevealID = 0
    var pendingSidebarReveal: PendingSidebarReveal?
    var nextPendingRenameBranchRequestID = 0
    var pendingRenameBranchRequest: PendingRenameBranchRequest?
    var isSidebarDragActive = false
    var pendingSidebarNotifyReorderIDs: [Worktree.ID] = []
    var showActiveAgentTabTitles = false
    var showActiveAgentNames = true
    var showSidebarChangeCounts = true
    var nextCanvasFocusRequestID = 0
    var pendingCanvasFocusRequest: CanvasFocusRequest?
    var nextCanvasCommandRequestID = 0
    var pendingCanvasCommandRequest: CanvasCommandRequest?
    /// The last request Canvas actually ran (not dropped), so a caller can tell
    /// its request ran rather than being replaced or discarded.
    var lastPerformedCanvasCommandRequestID: Int?
    var activeAgents = ActiveAgentsFeature.State()
    var missions = SidebarMissionsFeature.State()
    /// `in <workflow> · <role>` labels for panes bound to an active run, synced by AppFeature
    /// from WorkflowRunsFeature state (docs-ai 063 C2).
    var workflowRoleBadgesBySurfaceID: [UUID: String] = [:]
    @Shared(.appStorage("sidebarCollapsedRepositoryIDs")) var collapsedRepositoryIDs: [Repository.ID] = []
    /// Repositories whose worktree list shows every row. Absent means collapsed: rows past
    /// the first few that have no open tab are hidden (docs-ai 094).
    @Shared(.appStorage("sidebarShowAllWorktreesRepositoryIDs"))
    var showAllWorktreesRepositoryIDs: [Repository.ID] = []
    /// Collapsed sidebar groups, as UUID strings (docs-ai 086).
    @Shared(.appStorage("sidebarCollapsedGroupIDs")) var collapsedGroupIDs: [String] = []
    var groupTitlePrompt: GroupTitlePrompt?
    var groupSymbolPicker: GroupSymbolPicker?
    /// The latest image import of each group. A completion with another ID is stale.
    var pendingGroupImageImports: [RepositoryGroup.ID: UUID] = [:]
    @Presents var worktreeCreationPrompt: WorktreeCreationPromptFeature.State?
    @Presents var workspaceEditor: WorkspaceEditorFeature.State?
    /// The Add Remote Folder sheet (docs-ai 084 C1), unless `PROWL_REMOTE_FOLDERS=0`.
    @Presents var addRemoteFolder: AddRemoteFolderFeature.State?
    @Presents var alert: AlertState<Alert>?
  }

  enum GithubIntegrationAvailability: Equatable {
    case unknown
    case checking
    case available
    case unavailable
    case disabled
  }

  struct PendingPullRequestRefresh: Equatable {
    var repositoryLocation: RepositoryLocation
    var worktreeIDs: [Worktree.ID]
  }

  enum WorktreeCreationNameSource: Equatable {
    case random
    case explicit(String)
  }

  enum WorktreeCreationBaseRefSource: Equatable {
    case repositorySetting
    case explicit(String?)
  }

  enum Action {
    case worktreeCreation(WorktreeCreationAction)
    case worktreeLifecycle(WorktreeLifecycleAction)
    case mergedWorktreeCleanup(MergedWorktreeCleanupAction)
    case worktreeOrdering(WorktreeOrderingAction)
    case sidebarGroups(SidebarGroupAction)
    case githubIntegration(GithubIntegrationAction)
    case repositoryManagement(RepositoryManagementAction)
    case workspaceCreation(WorkspaceCreationAction)
    case workspaceEditing(WorkspaceEditingAction)
    case activeAgents(ActiveAgentsFeature.Action)
    case missions(SidebarMissionsFeature.Action)
    case showPane(AgentPane)
    /// A coordinator starts, or its pane opened.
    case newMissionPlaceRead(NewMissionOrigin, pane: AgentPane?, replacing: UUID? = nil)
    case task
    case repositorySnapshotLoaded([Repository]?)
    case setOpenPanelPresented(Bool)
    case loadPersistedRepositories
    case pinnedWorktreeIDsLoaded([Worktree.ID])
    case archivedWorktreesLoaded([ArchivedWorktree])
    case setArchivedAutoDeletePeriod(AutoDeletePeriod?, initialTargets: [ArchivedAutoDeleteTarget]? = nil)
    case autoDeleteExpiredArchivedWorktrees
    case deleteExpiredArchivedWorktree(ArchivedAutoDeleteTarget, period: AutoDeletePeriod)
    case reconsiderMerge(ReleasedMerge)
    case blockedMergeChecked(BlockedMergeCheck, Bool)
    case archiveInspected(ArchiveInspection, ArchiveInspection.Outcome)
    case sidebarLayoutLoaded(SidebarLayout)
    case worktreeOrderByRepositoryLoaded([Repository.ID: [Worktree.ID]])
    case lastFocusedWorktreeIDLoaded(Worktree.ID?)
    case refreshWorktrees
    case reloadRepositories(animated: Bool)
    /// `reusedRemoteRepositoryIDs` are the remote repositories that the load kept as they
    /// were; the reducer keeps its current version of them, which a poll may have updated
    /// while the load ran (docs-ai 084 B3f).
    ///
    /// `readRepositoryIDs` are the repositories that the sender read from git. Nil means each
    /// repository of the list; a refresh of one remote repository names only that one, because
    /// it carries the others as the state has them.
    ///
    /// `creationGeneration` is `State.worktreeCreationGeneration` when the load started. A
    /// load of each repository that read one before a creation in it ended is not applied.
    case repositoriesLoaded(
      [Repository], failures: [LoadFailure], roots: [RepositoryLocation], animated: Bool,
      reusedRemoteRepositoryIDs: Set<Repository.ID> = [],
      readRepositoryIDs: Set<Repository.ID>? = nil,
      creationGeneration: Int = 0)
    case refreshAllCustomTitles
    case refreshCustomTitle(RepositoryLocation)
    case customTitlesLoaded([Repository.ID: String])
    case customTitleUpdated(Repository.ID, String?)
    case codeHostsDetected([Repository.ID: CodeHost])
    case selectArchivedWorktrees
    case selectCanvas
    case selectShelf
    case selectTabbed
    case setTopSegment(TopSegment)
    case toggleCanvas
    case toggleShelf
    case selectNextShelfBook
    case selectPreviousShelfBook
    case selectShelfBook(Int)
    case markWorktreeOpened(Worktree.ID)
    case markWorktreeClosed(Worktree.ID)
    case setSidebarSelectedWorktreeIDs(Set<Worktree.ID>)
    case selectRepository(Repository.ID?)
    case openWorkspaceChild(String)
    case selectWorktree(Worktree.ID?, focusTerminal: Bool = false, recordHistory: Bool = true)
    case newTerminalTab(Worktree.ID)
    case newTerminalTabCreatedInCanvas(Worktree.ID, TerminalTabID)
    case focusCanvasRepository(Repository.ID)
    case focusCanvasWorktree(Worktree.ID)
    case selectNextWorktree
    case selectPreviousWorktree
    case enterCanvasAtLaunch
    case consumeCanvasFocusRequest(Int)
    case requestCanvasCommand(CanvasCommandRequest.Command)
    case consumeCanvasCommandRequest(Int)
    /// Canvas closed without running the pending request.
    case dropCanvasCommandRequest(Int)
    case worktreeHistoryBack
    case worktreeHistoryForward
    case revealSelectedWorktreeInSidebar
    case toggleShowAllWorktrees(Repository.ID)
    case consumePendingSidebarReveal(Int)
    case requestRenameBranchPrompt(Worktree.ID)
    case consumePendingRenameBranchRequest(Int)
    case requestRenameBranch(Worktree.ID, String)
    case showRepositoryLoadFailure(Repository.ID)
    case presentAlert(title: String, message: String)
    case worktreeInfoEvent(WorktreeInfoWatcherClient.Event)
    case worktreeBranchNameLoaded(worktreeID: Worktree.ID, name: String)
    case worktreeLineChangesLoaded(worktreeID: Worktree.ID, changes: GitLineChanges)
    /// A remote repository's next poll is due, or its worktree was selected (B3f).
    case remoteRepositoryRefreshDue(Repository.ID)
    /// `creationGeneration` is `State.worktreeCreationGeneration` when the poll started.
    case remoteRepositoryRefreshed(Repository.ID, RemoteRefreshResult, creationGeneration: Int = 0)
    /// The user asked to rebind a host profile whose SSH configuration changed (C1).
    case remoteHostRebindRequested(HostProfile.ID)
    case remoteHostRebindResolved(RemoteHostTarget)
    case remoteHostRebindFailed(String)
    case remoteHostRebound(HostProfile.ID)
    /// The app became active (true) or inactive (false).
    case setRemoteRefreshActive(Bool)
    case workspaceChildrenInfoLoaded([WorkspaceChildInfoUpdate])
    case showToast(StatusToast)
    case dismissToast
    case worktreeCreationPrompt(PresentationAction<WorktreeCreationPromptFeature.Action>)
    case addRemoteFolder(PresentationAction<AddRemoteFolderFeature.Action>)
    /// Opens the Add Remote Folder sheet; nothing happens while remote folders are off.
    case addRemoteFolderRequested
    case workspaceEditor(PresentationAction<WorkspaceEditorFeature.Action>)
    case alert(PresentationAction<Alert>)
    case delegate(Delegate)
  }

  struct LoadFailure: Equatable {
    let rootID: Repository.ID
    let message: String
    var isGitUnavailable: Bool = false
    /// A remote folder whose host could not be reached (docs-ai 084 B3e).
    var isHostUnreachable: Bool = false
    /// What the failure says about the host profile's target (C1).
    var authority: RemoteAuthorityCheck = .unknown
  }

  struct DeleteWorktreeTarget: Equatable {
    let worktreeID: Worktree.ID
    let repositoryID: Repository.ID
  }

  struct ArchiveWorktreeTarget: Equatable {
    let worktreeID: Worktree.ID
    let repositoryID: Repository.ID
  }

  /// Where a repository list for `applyRepositories` comes from. It sets how much
  /// ID-keyed state the list can prune.
  enum RepositoryListOrigin: Equatable {
    /// A live load. `failedRootIDs` are the roots that did not load: their
    /// worktrees are unknown, so only worktrees that left a loaded repository
    /// count as removed.
    case live(failedRootIDs: Set<Repository.ID>)
    /// The snapshot cache. It is not rewritten while a root fails, so it can be
    /// out of date; the live load that follows does the pruning.
    case snapshot
  }

  struct ApplyRepositoriesResult {
    let didPrunePinned: Bool
    let didPruneRepositoryOrder: Bool
    let didPruneWorktreeOrder: Bool
    let didPruneArchivedWorktrees: Bool
  }

  enum StatusToast: Equatable {
    case inProgress(String)
    case success(String)
    case warning(String)
  }

  enum SnapshotPersistencePhase: Equatable {
    case idle
    case restoring
    /// The first live load finished, but some repositories failed. The cached snapshot
    /// stays as is until a complete load, so it does not lose the failed repositories.
    case withheld
    case active

    /// Whether the live load replaced the cached snapshot in the repository list.
    var hasLoadedLiveRepositories: Bool {
      self == .withheld || self == .active
    }

    /// The phase after a live load finished with these failures.
    func afterLiveLoad(hasFailures: Bool) -> Self {
      if !hasFailures { return .active }
      return self == .restoring ? .withheld : self
    }
  }

  enum Alert: Equatable {
    case retryRepositoryLoad
    case copyRepositoryLoadFailure(String)
    case confirmArchiveWorktree(Worktree.ID, Repository.ID)
    case confirmArchiveWorktrees([ArchiveWorktreeTarget])
    case confirmForceDeleteBranch(ForceDeleteBranchRequest)
    case confirmRemoveRepository(Repository.ID)
    case rebindRemoteHost(HostProfile.ID, ConnectionKey)
    case confirmRemoveFailedRepository(Repository.ID)
    case confirmWorkspaceRootDeletion(
      repositoryID: Repository.ID, rootPath: String, selectionWasRemoved: Bool)
    case keepWorkspaceFolderAfterCleanupFailure(
      repositoryID: Repository.ID, selectionWasRemoved: Bool)
  }

  enum PullRequestAction: Equatable {
    case openOnCodeHost
    case markReadyForReview
    case merge
    case close
    case copyFailingJobURL
    case copyCiFailureLogs
    case rerunFailedJobs
    case openFailingCheckDetails
  }

  @CasePathable
  enum Delegate: Equatable {
    case selectedWorktreeChanged(Worktree?)
    case repositoriesChanged(IdentifiedArrayOf<Repository>)
    case openRepositorySettings(Repository.ID)
    case showDiff(DiffTargetID)
    case showOutgoingChanges(DiffTargetID)
    case worktreeCreated(Worktree)
  }

  @Dependency(MissionWorktreeGuard.self) var missionGuard
  @Dependency(TerminalClient.self) var terminalClient
  @Dependency(AnalyticsClient.self) var analyticsClient
  @Dependency(GitClientDependency.self) var gitClient
  @Dependency(GithubCLIClient.self) var githubCLI
  /// Repository-scoped git operations go through the host (docs-ai 084);
  /// `gitClient` stays for local URLs that are not a repository's location.
  var repositoryHost: RepositoryHost { RepositoryHost(local: gitClient, remote: remoteRepositoryHosts) }
  @Dependency(RemoteRepositoryHostClient.self) var remoteRepositoryHosts
  @Dependency(RemoteFoldersEnabledKey.self) var remoteFoldersEnabled
  @Dependency(\.coordinatorFolder) var coordinatorFolder
  @Dependency(PullRequestRefreshCoordinatorClient.self) var pullRequestRefreshCoordinator
  @Dependency(GithubIntegrationClient.self) var githubIntegration
  @Dependency(OpenURLClient.self) var openURLClient
  @Dependency(RepositoryPersistenceClient.self) var repositoryPersistence
  @Dependency(RepositorySettingsCleanupClient.self) var repositorySettingsCleanup
  @Dependency(ShellClient.self) var shellClient
  @Dependency(\.date.now) var now
  @Dependency(\.continuousClock) var clock
  @Dependency(BranchNameSuggestionClient.self) var branchNameSuggestionClient
  @Dependency(\.uuid) var uuid
  @Dependency(\.repositoryIconDetector) var repositoryIconDetector
  @Dependency(\.repositoryIconAssetStore) var repositoryIconAssetStore
  @Dependency(\.groupIconAssetStore) var groupIconAssetStore

  var body: some Reducer<State, Action> {
    CombineReducers {
      Reduce { state, action in
        reduceCore(state: &state, action: action)
      }

      worktreeCreationReducer
      worktreeLifecycleReducer
      mergedWorktreeCleanupReducer
      worktreeOrderingReducer
      sidebarGroupsReducer
      githubIntegrationReducer
      repositoryManagementReducer
      workspaceCreationReducer
      workspaceEditingReducer
      Scope(state: \.activeAgents, action: \.activeAgents) {
        ActiveAgentsFeature()
      }
      Scope(state: \.missions, action: \.missions) {
        SidebarMissionsFeature()
      }

      // Presentation requests must never outlive their target. Keeping this
      // reducer last makes the invariant hold after every repository mutation,
      // including reloads, external pruning, archive, and delete flows.
      Reduce { state, _ in
        guard let request = state.pendingRenameBranchRequest,
          state.worktree(for: request.worktreeID) == nil
            || state.isWorktreeArchived(request.worktreeID)
        else {
          return .none
        }
        state.pendingRenameBranchRequest = nil
        return .none
      }
      Reduce { state, _ in
        if let prompt = state.groupTitlePrompt, !state.isGroupTitlePromptTargetAvailable(prompt.target) {
          state.groupTitlePrompt = nil
        }
        if let picker = state.groupSymbolPicker, state.sidebarLayout.group(id: picker.groupID) == nil {
          state.groupSymbolPicker = nil
        }
        return .none
      }
    }
    .onChange(of: \.activeAgentOrderInputs) { _, _ in
      Reduce { state, _ in
        state.refreshActiveAgentOrder()
        return .none
      }
    }
    .onChange(of: \.closedMissionInputs) { old, new in
      Reduce { _, _ in
        // The click that opens the section reads the history itself.
        old == nil || new == nil ? .none : .send(.missions(.closed(.worktreesChanged)))
      }
    }
    .ifLet(\.$worktreeCreationPrompt, action: \.worktreeCreationPrompt) {
      WorktreeCreationPromptFeature()
    }
    .ifLet(\.$addRemoteFolder, action: \.addRemoteFolder) {
      AddRemoteFolderFeature()
    }
    .ifLet(\.$workspaceEditor, action: \.workspaceEditor) {
      WorkspaceEditorFeature()
    }
  }

}

// Sub-reducers are in separate files:
// - RepositoriesFeature+WorktreeCreation.swift
// - RepositoriesFeature+WorktreeLifecycle.swift
// - RepositoriesFeature+MergedWorktreeCleanup.swift
// - RepositoriesFeature+WorktreeOrdering.swift
// - RepositoriesFeature+GithubIntegration.swift
// - RepositoriesFeature+RepositoryManagement.swift
// - RepositoriesFeature+WorkspaceCreation.swift
// - RepositoriesFeature+WorkspaceEditing.swift
