# 099.002 — A3: one `MirrorCommand.swift`

## Context

Finding F10 of [000-plan.md](000-plan.md): the Mac app and the iOS client each had a copy of
`MirrorCommand.swift`, and the copies differed. Each command of this entry would be added
twice. This slice has no behaviour change.

## Change

- `Mirror/Shared/MirrorCommand.swift` (moved from `App/Sources/Features/RemoteMirror/`): the
  Mac app and the iOS client now compile one file. Both targets already compile
  `Mirror/Shared/*.swift`, so no manifest changes.
- `Mirror/iOS/ProwlMirror-iOS/Infrastructure/MirrorCommand.swift`: removed.
- The copies differed only in `MirrorCommandRequest.Dispatch`. The Mac copy had explicit
  `init(from:)` and `encode(to:)` with file-private coding keys; the iOS copy had nested
  `CodingKeys`. Both write `on_draft` and omit it when nil. The shared file keeps the Mac
  form: it compiles in both modules and the wire bytes do not change.

## Verification

The existing wire tests cover both sides: `MirrorCommandServiceTests` and
`MirrorCommandChannelTests` on the Mac, `MirrorCommandTransportTests` on iOS.

## Refs

PR: #1194.
