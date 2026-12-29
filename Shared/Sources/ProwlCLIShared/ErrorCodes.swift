// ProwlShared/ErrorCodes.swift
// Stable error codes matching schema.md contracts.

import Foundation

nonisolated public enum CLIErrorCode {
  // Common
  public static let appNotRunning = "APP_NOT_RUNNING"
  public static let invalidArgument = "INVALID_ARGUMENT"
  public static let targetNotFound = "TARGET_NOT_FOUND"
  public static let targetNotUnique = "TARGET_NOT_UNIQUE"

  // Open
  public static let pathNotFound = "PATH_NOT_FOUND"
  public static let pathNotDirectory = "PATH_NOT_DIRECTORY"
  public static let pathNotAllowed = "PATH_NOT_ALLOWED"
  public static let launchFailed = "LAUNCH_FAILED"
  public static let openFailed = "OPEN_FAILED"

  // List
  public static let listFailed = "LIST_FAILED"

  // Agents
  public static let agentsFailed = "AGENTS_FAILED"
  public static let agentNotFound = "AGENT_NOT_FOUND"
  public static let agentUnsupported = "AGENT_UNSUPPORTED"
  public static let agentReadFailed = "AGENT_READ_FAILED"
  public static let agentGone = "AGENT_GONE"
  /// `agents resume`: the runtime of the record has no resume form (docs-ai 103 A6a).
  public static let agentResumeUnsupported = "AGENT_RESUME_UNSUPPORTED"
  /// `agents resume` refused before it opened a pane; `details.reason` names why.
  public static let agentResumeRefused = "AGENT_RESUME_REFUSED"
  /// `agents resume` opened a pane that did not host the agent of the record. The record stays
  /// gone and the pane stays open; `details` has the pane and the cause.
  public static let agentResumeFailed = "AGENT_RESUME_FAILED"
  public static let taskIDRequired = "TASK_ID_REQUIRED"
  public static let taskStaleSubmission = "TASK_STALE_SUBMISSION"
  public static let taskInvalidDecision = "TASK_INVALID_DECISION"
  public static let taskReturnLimit = "TASK_RETURN_LIMIT"
  public static let taskHolderGone = "TASK_HOLDER_GONE"
  public static let taskIsBrief = "TASK_IS_BRIEF"
  public static let taskStaleAssignment = "TASK_STALE_ASSIGNMENT"
  public static let dispatchContextRequired = "DISPATCH_CONTEXT_REQUIRED"
  public static let dispatchSourceMismatch = "DISPATCH_SOURCE_MISMATCH"
  public static let dispatchNotFound = "DISPATCH_NOT_FOUND"
  public static let dispatchCapacityExceeded = "DISPATCH_CAPACITY_EXCEEDED"
  public static let dispatchAlreadyCompleted = "DISPATCH_ALREADY_COMPLETED"
  public static let dispatchAlreadyTerminal = "DISPATCH_ALREADY_TERMINAL"
  public static let dispatchFailed = "DISPATCH_FAILED"
  public static let dispatchAbandoned = "DISPATCH_ABANDONED"
  public static let dispatchNeedsInput = "DISPATCH_NEEDS_INPUT"
  public static let dispatchInterrupted = "DISPATCH_INTERRUPTED"
  public static let dispatchIncomplete = "DISPATCH_INCOMPLETE"
  /// A previous workflow activation has not settled yet.
  public static let dispatchPending = "DISPATCH_PENDING"
  /// Another delivery is in flight, or interactive input is protected.
  public static let dispatchTargetBusy = "DISPATCH_TARGET_BUSY"
  /// The caller cannot act on this pane, because one of them is in a Mission.
  public static let missionBoundary = "MISSION_BOUNDARY"
  public static let blockerUnreadable = "BLOCKER_UNREADABLE"
  public static let sessionUnresolved = "SESSION_UNRESOLVED"
  public static let resultNotFound = "RESULT_NOT_FOUND"
  public static let resultIncomplete = "RESULT_INCOMPLETE"
  public static let resultTooLarge = "RESULT_TOO_LARGE"

  // Profiles
  public static let profilesFailed = "PROFILES_FAILED"
  /// `profiles update` or a duplicate: the Profile changed after the caller read it.
  public static let profileConflict = "PROFILE_CONFLICT"
  /// The Profile that a write would store runs unrestricted, and the request has no
  /// `confirm_unrestricted`. Nothing is stored.
  public static let unrestrictedNeedsConfirmation = "UNRESTRICTED_NEEDS_CONFIRMATION"

  // Projects and folders (docs-ai 099)
  public static let projectsFailed = "PROJECTS_FAILED"
  /// The path is in a location that macOS protects, and Prowl does not read it for a remote
  /// caller. The person adds the folder on the Mac once.
  public static let folderNeedsMac = "FOLDER_NEEDS_MAC"
  /// `projects add`: the folder makes another root than the `expected_root` of the request.
  public static let projectTargetChanged = "PROJECT_TARGET_CHANGED"

  // Worktree
  /// `worktree create`: the branch name is empty, has a space, or is not a valid Git branch name.
  public static let branchNameInvalid = "BRANCH_NAME_INVALID"
  /// `worktree create`: the repository already has a branch or a worktree with the name.
  public static let branchAlreadyExists = "BRANCH_ALREADY_EXISTS"
  /// `worktree create`: the base ref does not name a commit. Nothing was created.
  public static let baseRefNotFound = "BASE_REF_NOT_FOUND"
  /// `worktree create`: the target is a plain folder or a workspace, which has no worktrees.
  public static let notGitRepository = "NOT_GIT_REPOSITORY"
  public static let worktreeCreateFailed = "WORKTREE_CREATE_FAILED"
  /// `worktree archive`: the target is the main worktree of its repository.
  public static let worktreeIsMain = "WORKTREE_IS_MAIN"
  /// `worktree archive`: another operation holds the worktree; `details.reason` names it.
  public static let worktreeBusy = "WORKTREE_BUSY"
  /// `worktree archive` without `--force`: the archive would close terminal work that Prowl
  /// protects. `details.panes` names the panes and the reasons. Nothing changed.
  public static let worktreeProtected = "WORKTREE_PROTECTED"
  /// `worktree archive`: the archive script of the repository failed. The worktree is not
  /// archived, and its terminals stay.
  public static let archiveScriptFailed = "ARCHIVE_SCRIPT_FAILED"
  public static let worktreeArchiveFailed = "WORKTREE_ARCHIVE_FAILED"
  public static let worktreeListFailed = "WORKTREE_LIST_FAILED"

  // Canvas
  public static let canvasFailed = "CANVAS_FAILED"
  /// `canvas layout|fit` while Canvas is hidden and `--show` was not given.
  public static let canvasNotShowing = "CANVAS_NOT_SHOWING"
  /// Canvas cannot open: there is no open worktree or folder to show.
  public static let canvasUnavailable = "CANVAS_UNAVAILABLE"

  // Skills
  public static let skillsFailed = "SKILLS_FAILED"
  public static let skillNotFound = "SKILL_NOT_FOUND"
  public static let skillNotInstallable = "SKILL_NOT_INSTALLABLE"
  public static let installConflict = "INSTALL_CONFLICT"
  public static let bundleNotFound = "BUNDLE_NOT_FOUND"

  // Inbox
  public static let inboxContextRequired = "INBOX_CONTEXT_REQUIRED"
  public static let inboxNotFound = "INBOX_NOT_FOUND"
  public static let inboxFailed = "INBOX_FAILED"

  // Events
  public static let eventsFailed = "EVENTS_FAILED"

  // Missions
  /// The experiment switch is off.
  public static let missionsDisabled = "MISSIONS_DISABLED"
  public static let missionNotFound = "MISSION_NOT_FOUND"
  public static let missionFailed = "MISSION_FAILED"
  /// The caller is not in a pane that can do this.
  public static let missionContextRequired = "MISSION_CONTEXT_REQUIRED"
  /// The seat of the caller does not permit this command.
  public static let missionNotPermitted = "MISSION_NOT_PERMITTED"
  public static let missionSeatNotFound = "MISSION_SEAT_NOT_FOUND"
  public static let missionMemberUnavailable = "MISSION_MEMBER_UNAVAILABLE"
  public static let missionBriefOpen = "MISSION_BRIEF_OPEN"
  /// A Mission has work that is not settled, so its result cannot be sent or accepted. Or a member has such work,
  /// so it cannot be dismissed.
  public static let missionOpenWork = "MISSION_OPEN_WORK"
  public static let missionLimit = "MISSION_LIMIT"
  public static let missionWorktreeInUse = "MISSION_WORKTREE_IN_USE"
  public static let missionStateConflict = "MISSION_STATE_CONFLICT"
  public static let missionParentNotDurable = "MISSION_PARENT_NOT_DURABLE"

  // Message
  /// The target already holds the maximum number of messages that wait for it.
  public static let messageQueueFull = "MESSAGE_QUEUE_FULL"
  public static let messageFailed = "MESSAGE_FAILED"

  // Focus
  public static let focusFailed = "FOCUS_FAILED"

  // Send
  public static let emptyInput = "EMPTY_INPUT"
  public static let sendFailed = "SEND_FAILED"
  public static let waitTimeout = "WAIT_TIMEOUT"
  public static let captureUnsupported = "CAPTURE_UNSUPPORTED"

  // Key
  public static let invalidRepeat = "INVALID_REPEAT"
  public static let noActivePane = "NO_ACTIVE_PANE"
  public static let unsupportedKey = "UNSUPPORTED_KEY"
  public static let keyDeliveryFailed = "KEY_DELIVERY_FAILED"

  // Read
  public static let readFailed = "READ_FAILED"

  // Lifecycle
  public static let createFailed = "CREATE_FAILED"
  public static let closeFailed = "CLOSE_FAILED"
  /// `close` from an agent without `--force`: the target has work that Prowl protects, or
  /// a workflow step waits for its agent. The details are `CloseProtectedDetails`. Nothing changed.
  public static let closeProtected = "CLOSE_PROTECTED"
  public static let profileNotFound = "PROFILE_NOT_FOUND"
  public static let profileNotUnique = "PROFILE_NOT_UNIQUE"

  // Tab
  public static let tabFailed = "TAB_FAILED"

  // Pane
  public static let paneFailed = "PANE_FAILED"

  // Retired commands
  public static let handoffRetired = "HANDOFF_RETIRED"

  // Source resolution
  public static let sourceRequired = "SOURCE_REQUIRED"

  // Workflow
  public static let workflowFailed = "WORKFLOW_FAILED"
  public static let workflowNotFound = "WORKFLOW_NOT_FOUND"
  /// The file parsed or validated with errors; `details` carries the validate payload.
  public static let workflowInvalid = "WORKFLOW_INVALID"
  /// `workflow run` named a definition the user switched off.
  public static let workflowDisabled = "WORKFLOW_DISABLED"
  // Run-time codes of the workflow runner (dsl-spec §9); emitted by `workflow run/deliver` from B3 on.
  public static let runNotFound = "RUN_NOT_FOUND"
  public static let paneBusy = "PANE_BUSY"
  /// The pane's agent runs on a remote host; it can be observed but not driven by receipts.
  public static let remoteAgentUnsupported = "REMOTE_AGENT_UNSUPPORTED"
  public static let roleMismatch = "ROLE_MISMATCH"
  public static let stepNotExpecting = "STEP_NOT_EXPECTING"
  public static let tokenRequired = "TOKEN_REQUIRED"
  public static let tokenInvalid = "TOKEN_INVALID"
  public static let outputInvalid = "OUTPUT_INVALID"
  public static let outputTooLarge = "OUTPUT_TOO_LARGE"
  public static let verdictRequired = "VERDICT_REQUIRED"
  /// A rendered `text` / pointer / `--input` value would not survive as one terminal line.
  public static let renderedTextInvalid = "RENDERED_TEXT_INVALID"
  public static let unsafePath = "UNSAFE_PATH"
  /// A rendered `launch` prompt above 32 KiB.
  public static let promptTooLarge = "PROMPT_TOO_LARGE"
  /// `agents dispatch-complete` from a pane whose pending record is a workflow activation.
  public static let workflowDeliveryRequired = "WORKFLOW_DELIVERY_REQUIRED"
  /// A socket client disconnected before its in-app workflow request completed.
  public static let requestCancelled = "REQUEST_CANCELLED"
  /// A duplicate in-app request UUID was registered; the original remains authoritative.
  public static let requestConflict = "REQUEST_CONFLICT"

  // Transport
  public static let transportFailed = "TRANSPORT_FAILED"
  public static let socketPermissionDenied = "SOCKET_PERMISSION_DENIED"
  public static let timeout = "TIMEOUT"
}
