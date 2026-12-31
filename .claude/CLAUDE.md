# CLAUDE.md

## Take Every Earlier Decision Into Account

Everything done in this repo takes every decision already made into account:
proposing, designing, building, reviewing, answering a question, filing an issue. A
question the repo already answers wastes the maintainer's time, a design that ignores a
settled decision is work that gets thrown away, and a review finding against one is
noise.

Before working in an area, read what is already decided about it, on `origin/develop`
(a local checkout can be behind):

- `.github/instructions/*.instructions.md`: the settled decisions of each area, with
  their reasons. Each names the files it covers in `applyTo`; read every one that
  touches the area, not only those matching the files you edit.
- `.claude/rules/`: how each subsystem works and the rules it keeps. These load only
  when you touch a matching file, so a design discussion or a review never sees them
  unless you read them.
- `docs/wiki/`: what 3.0 does and why. Start with `Whats-New-in-KSCrash-3.0.md` and
  `Install-Modes-and-Report-Areas.md`.
- `docs/design/` and `docs/plans/`: designs and their rulings.
- Open PRs and issues in the area (`gh pr list`, `gh issue list`): work in flight
  changes what is missing.

What taking them into account means:

- Do not propose what a decision rejected, and do not flag what one accepts on purpose.
- Raise a decision only when the work breaks it or depends on it in a way that fails:
  name the file, quote the decision, and say how the work collides with it.
- When two records disagree, say which says what rather than silently picking one.
- An agent or reviewer you brief starts with none of this: tell it to read these
  places and hold to the same rules.

Ask only what none of these answer, and say what you read. When something you read
seems to answer the question but you are not sure it applies, confirming is fine: say
what you found and ask whether it holds here.

## Hot-Path Principle

KSCrash runs inside someone else's app and must never change that app's
efficiency or performance. Any path the host app drives while running
(metadata writes, monitor callbacks, recording) does as little as possible.
Defer interpretation, normalization, and cleanup to read/send time, which
happens later, off the hot path.

## Diagnostics Principle

KSCrash reports what happened. It never decides for the app which events
matter: a hang still in progress when the app ended is reported as a hang,
whatever ended the app, and each report says what it was (recovered or not,
fatal or not) so the app can judge. What KSCrash does follow is the app's own
configuration, such as turning off reports of hangs that did not end the app.

## Event Settings Principle

An event uses the settings from when it started. A change made while it is in
progress (a setting flipped, its monitor uninstalled) applies to the next event,
never to the one in flight: a hang that started with the watchdog installed
finishes as though it still were. An event captures what it needs at its start,
so nothing has to record updated state at its end to work out what to do.

## Join the Pipeline, Don't Rebuild It

New code that takes part in something KSCrash already does (writing a report,
stitching, sending) joins it the way existing code does. Find how the current
participants are called and be called the same way: a report write is one pass
the pipeline owns from start to finish, and code that adds to a report runs as
a callout inside it. A design that takes control away from the pipeline part
way through has to rebuild every step that comes after, outside it, and each
rebuilt step can drift from how every other report is handled. A step the
pipeline already does that is missing from a new path, and needs patching back
in, means the path left the pipeline too early. Move where the code runs; do
not rebuild the step.

## Concurrency Primitives

No Swift `actor`s or global actors in KSCrash. This is low-level code running
inside someone else's app; an actor adds executor hops, hidden suspension
points and scheduling we neither see nor control. Guard shared state with
`UnfairLock` and keep critical sections synchronous. When two callers
contend for the same work, let the first one own it and have the other skip
(the `ClaimSet` pattern) rather than queue it to wait. `async` functions
and `@concurrent` are fine; actor types are not. `@MainActor` on code that
must run on the main thread is fine when it is entered synchronously
(`MainActor.assumeIsolated`, or the main queue), never through a `Task` or
`await`.

## Build and Test Commands

- Build (debug): `swift build`
- Build (release): `swift build -c release`
- Build specific product: `swift build --product Recording`
- Run tests: `swift test`
- Run specific test target: `swift test --filter KSCrashCore_Tests`
- Run specific test case: `swift test --filter KSCrash_Tests/testUserInfo`
- List tests: `swift test list`
- Tests with code coverage: `swift test --enable-code-coverage`
- Tests in parallel: `swift test --parallel`
- Update dependencies: `swift package update`
- Resolve dependencies: `swift package resolve`

### Sanitizers

Run sanitizers frequently, especially after changes to crash handling, threading, or memory management:

```bash
swift test --sanitize address    # memory errors
swift test --sanitize thread     # data races
swift test --sanitize undefined  # undefined behavior
```

**Known Issue**: Do not use `--filter` with sanitizers due to a bug in Xcode's xctest helper. Run the full test suite instead. See: https://github.com/swiftlang/swift-package-manager/issues/9546

### Formatting

```bash
make all              # format everything (C/C++/ObjC + Swift) — PREFERRED
make format           # C/C++/ObjC only
make check-format     # check C/C++/ObjC only
make swift-format     # Swift only
make check-swift-format  # check Swift only
make namespace        # regenerate KSCrashNamespace.h (required after adding/removing C symbols)
swift format format --in-place --configuration .swift-format <file>  # single Swift file
```

## Project Structure

- `Package.swift`: KSCrash framework with multiple library products
- `Samples/`: Sample app (Tuist-based) and integration tests
- `.mise.toml`: Tool version management (Tuist). Setup: `mise install && mise trust`
- `Example-Reports/`: Reference crash reports
- `Samples/CLAUDE.md`: Instructions for generating crash reports with the sample app

## Architecture Overview

KSCrash is a layered crash reporting framework:

- **Install & Runtime**: Swift-owned in the `KSCrash` module: `KSCrash.shared.install(InstallConfiguration)`, plugins by instance, `metadata` (LiveMetadata), `SessionRecorder`, `hangEvents`, `Backtrace`
- **Recording**: Core crash detection and reporting (C, driven by the Swift install)
- **Send**: The Swift async send in the `KSCrash` module (`sendReports`, `sendRunSummaries`): pending items walk a `PipelineStage` pipeline one at a time
- **Monitors**: Crash detection mechanisms (see `.claude/rules/monitors.md` for the full reference)
- **Binary image cache**: lock-free, syscall-free image and symbol lookup inside the handler; what it defends against and what it deliberately does not (see `.claude/rules/binary-image-cache.md`)
- **Report JSON**: a report holds no nulls; absence is its only "no value" (see `.claude/rules/report-nulls.md`)
- **RunContext**: Cross-monitor shared state and previous-run analysis (see `.claude/rules/run-context.md`)
- **Sessions & Run Summaries**: Per-run `.sessions` log, `.run` telemetry, session_id stitching, and orphan reclaim (see `.claude/rules/sessions.md`)
- **Metadata**: App data recorded live to a per-run key-value sidecar and read back at delivery into both the report and the run summary (see `.claude/rules/metadata-store.md`)

Public modules (API surface): KSCrashRecording, KSCrashDiskMonitor, KSCrashBootMonitor, KSCrashUIMonitor (Swift, UIKit lives here), KSCrash (Swift umbrella, the async send), KSCrashMonitors (Swift), KSCrashMonitorPlugins (Swift, the plugin base), KSCrashReportModel (Swift), KSCrashProfiler (Swift), KSCrashCrashReportExtension (Swift, the iOS 27 crash extension support). Public headers: `Sources/[ModuleName]/include/*.h`.

## Source-Breaking Changes

A change is source-breaking **only if it breaks code that compiled against the most recent tagged release** (`git describe --tags --abbrev=0`), not against master. Symbols, types, or shapes that do not exist at the release tag cannot be source-breaking, no matter how they evolve on master. Always verify against the release tag before acting on a review comment, automated flag, or memory note that calls something source-breaking. See `.claude/rules/api-stability.md` for the full rule and the list of changes that warrant flagging.

`develop` is the 3.0.0 line: source-breaking changes are expected and fine here. The public Objective-C API is being replaced by Swift and is going away, so removing or renaming ObjC declarations and dropping `NS_SWIFT_NAME` are normal on `develop` and must not be reported as problems. The tagged-release stability check above applies only to changes destined for a `release/*` maintenance branch.

## Verbose Logging

KSLogger uses compile-time log levels for async-signal-safety:

```bash
swift build -Xcc -DKSLogger_Level=50
swift test -Xcc -DKSLogger_Level=50
```

Log levels: `ERROR=10`, `WARN=20`, `INFO=30`, `DEBUG=40`, `TRACE=50`.
