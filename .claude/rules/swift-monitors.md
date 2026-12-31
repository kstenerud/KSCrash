# Swift Monitor Layer

A Swifty way to write plugin monitors, so a monitor is a small protocol conformance instead of a
hand-rolled `KSCrashMonitorAPI` table with `@convention(c)` closures, `Unmanaged` context
recovery, strdup'd ids, and manual payload boxing.

**Scope boundary**: plugin monitors only, running in a healthy process (MetricKit, Corpse, UI,
Disk, Boot). Crash-time monitors (Signal, MachException) can never be Swift protocol dispatch;
they stay C. The layer sits on the C `KSCrashMonitorAPI` table.

**Access level**: the layer lives in its own target, `KSCrashMonitorPlugins` (product
`MonitorPlugins`), and its developer-facing types are Swift `public`. Conformers today: the
corpse monitor and MetricKit (`KSCrashMonitors`), and `UIMonitor`, `DiskMonitor` and `BootMonitor`
(each in its own module); third parties conform via the public surface below.

## The developer surface

```swift
final class CrashReportExtensionMonitor: ReportSectionWriting {
    typealias EventPayload = CorpseSnapshot
    static let id = "corpse"

    let host: MonitorHost<CorpseSnapshot>
    init(host: MonitorHost<CorpseSnapshot>, configuration: Void) {   // nothing to configure
        self.host = host
    }

    func writeReportSection(payload: CorpseSnapshot, writer: ReportSectionWriter) {
        try? writer.encode("snapshot", payload.forEmbedding())
    }
}
```

Registration hands over the type plus whatever configuration that type declares; the monitor is
instantiated immediately, alongside the bridge, before any registration:

```swift
config.plugins = [CrashReportExtensionMonitor.plugin()]  // Configuration == Void
var metricKit = MetricKitMonitor.Configuration()       // typed configuration
metricKit.dumpsPayloadsToDocuments = true
config.plugins = [MetricKitMonitor.plugin(metricKit)]
```

`.plugin(...)` is sugar over `Monitor(Type.self, configuration)`; the raw form still works and is
what `.plugin` calls under the hood.

## The protocol

```swift
public protocol CrashMonitor: AnyObject, Sendable {
    associatedtype EventPayload = Void    // typed per-event payload; Void when unused
    associatedtype Configuration = Void   // whatever the monitor needs at creation; Void when nothing
    static var id: String { get }
    static var flags: MonitorFlags { get }        // default .plugin

    init(host: MonitorHost<EventPayload>, configuration: Configuration)

    func install() -> Bool                        // default: nothing to start, returns true
    func uninstall()                              // default no-op
    func allMonitorsDidInstall()                  // default no-op (notifyAllMonitorsInstalled)
    func runContextDidBecomeReady()               // default no-op (notifyRunContextReady; never fires in extension mode)

    var unsafeCallbacks: UnsafeMonitorCallbacks { get }   // default none; read once, at creation
}

public protocol ReportSectionWriting: CrashMonitor {
    func writeReportSection(payload: EventPayload, writer: ReportSectionWriter)
}

public protocol ReportStitching: CrashMonitor {
    func stitchData(_ context: StitchContext) throws -> Metadata?   // the monitor's own data, set over
                                                                    // monitor_data.<id>; nil = nothing to add
}

public protocol ReportEditing: CrashMonitor {
    func editReport(_ report: inout ReportPatch, _ context: StitchContext) throws   // the whole report
}
```

`StitchContext` carries the scope, the sidecar's URL (nil for `.final`, the post-sidecar pass over
every stitching monitor), the report's id and run id, and `report()`, the report as stitched so far,
decoded on first use. A throw from either is nothing to add (an edit's patch is discarded), except
`StitchError.tryAgain`, which asks the store for another try. The rules and their reasons are under
"The stitch protocols" in `.github/instructions/stitching.instructions.md`.

**The three report-producing callbacks are conformances, not defaulted methods, and that is
load-bearing twice over.** Swift has no optional protocol requirements, so the alternative is a
default implementation, and a default cannot distinguish a monitor that meant to implement the
method and got the signature wrong from one that had nothing to say. The first of those compiles
clean and writes nothing for the life of the monitor. Second, the C hooks are nullable: the
bridge leaves `writeInReportSection`, `stitchData` or `createEditedReport` NULL for a monitor that
does not conform, and every caller already guards on NULL, so a monitor that writes nothing produces no
key at all (rather than an empty object) and a monitor that does not stitch drops out of every
stitch pass (rather than retaining and returning the report unchanged on each one). Conformance
is checked once in `Monitor<M>.init` with a runtime cast; calling through the resulting
existential goes via a small generic free function, which opens it so `EventPayload` can be
named. `.plugin()` and the raw `Monitor(Type.self, config)` are both unaffected.

The three notifications keep their no-op defaults on purpose: a notification that never arrives
shows up the first time a monitor is exercised, and splitting them out would buy no nullable hook.

`MonitorFlags`, `SidecarScope` and `EventRequirements` are the C types themselves, imported
under Swift names: `KSCrashMonitorFlag` is a `CF_OPTIONS` (so it lands as an option set),
`KSCrashSidecarScope` a `CF_CLOSED_ENUM` (an exhaustive Swift enum), and
`KSCrash_ExceptionHandlingRequirements` carries a `CF_SWIFT_NAME`, with `.fatalRemoteSubject`
and `.nonFatal` added as presets in an extension. There are no Swift-side copies of them; a
conformer that names one imports `KSCrashRecordingCore`.

**Inside a crash handler no monitor's Swift runs.** A crash handler cannot touch the Swift
runtime, so the system never calls a plugin there to learn anything about it: its id, flags and
kind are read once when it is added, and whether it is running is the system's own. The one way a
monitor takes part in a crash is `unsafeCallbacks.willHandleEvent`, a C function called for every
event while the monitor is running, inside the crash handler when the event has one. A monitor
that sets none has no hook at all.

The monitor is created in `init`, before any registration; an event raised from inside
`init(host:configuration:)` is written without the monitor's report section (the bridge isn't
registered with the pipeline until installation, so `host.handle` throws `.notRegistered` there).

**Threading**: callbacks arrive on whatever thread the pipeline uses. The bridge's own state
(its callbacks) is lock-guarded, and whether it is running is the system's, but a monitor owns its
internal thread safety, exactly as hand-rolled monitors did.

Design decisions, and why:

- **Constructor injection, no base class.** A monitor never exists without its host, so there is
  no lifecycle ceremony (`didInstall` + stashing) and no inheritance. The one stored `let host`
  is the visible dependency, and tests can inject a fake host with no global state.
- **Configuration is typed data, not a factory closure.** `Monitor(Type.self, configuration)`
  carries the monitor's own `Configuration` associatedtype value and delivers it at
  instantiation, so a monitor's dependencies are all visible in its `init`.
- **A monitor has no enabled state: the system installs it, and it is running until it is
  uninstalled.** The system decides whether a monitor runs, so it alone holds that; the monitor
  is told through `install()` and `uninstall()`, and there is no way to read the state back. A
  monitor starts its work in `install()` and stops it in `uninstall()`, so it never needs to ask.
  `install()` returns whether it started: a monitor that returns false has left itself stopped
  and is not counted as running. The system counts a monitor as running only once `install()`
  has returned true, and stops counting it before `uninstall()` runs, so a crash handler never
  runs the hook of a monitor that is half started. A readable state would have to read true during that callback,
  which is what the order rules out. A monitor whose events arrive from outside its control
  keeps its own flag if it needs one.
- **`EventPayload` formalizes the callbackContext pattern.** Per-event data travels boxed
  through `KSCrash_MonitorContext.callbackContext` to `writeInReportSection`. The host boxes on
  `handle(payload:...)`, the bridge unboxes before `writeReportSection(payload:)`, typed end to
  end, so no monitor builds that box by hand.
- **Eager instantiation, no replay window.** The monitor is built in `Monitor<M>.init`, before
  the bridge is registered anywhere, so there is no interval where an install/notify can arrive
  with no instance to receive it (the earlier install-time instantiation needed a replay of the
  state for exactly that window; eager instantiation removes the window and the replay).

## MonitorHost

The typed face of `KSCrash_ExceptionHandlerCallbacks`. Its centerpiece collapses the
notify → fillMonitorContext → field setup → payload boxing → handleWithResult dance:

```swift
public struct MonitorHost<Payload> {
    public func handle(payload: Payload?, requirements: EventRequirements,
                offendingThread: thread_t? = nil, finalize: Bool = false,
                configure: (UnsafeMutablePointer<KSCrash_MonitorContext>) -> Void) throws -> WrittenReport
    public func handle(requirements: EventRequirements, ...) throws -> WrittenReport   // Payload == Void only
    public func reportSidecarURL(reportID: Int64) -> URL?
    public func reportSidecarURL(name: String, extension: String) -> URL?
    public func runSidecarURL() -> URL?

    public struct WrittenReport {
        public let id: Int64?  // the store's ID; nil for caller-supplied reportPath writes
        public let url: URL?   // the report file's location, when the pipeline reported one
    }
}
```

A nil `payload` writes the report without the monitor's values (`writeReportSection` never runs;
the writer still opens the section, so the key is present and empty unless a stitch sweeps it, as
the corpse monitor's does for snapshot-less captures); the payload-less overload is constrained to `Payload == Void`
monitors, whose `writeReportSection` still runs. `handle` throws rather than write: `.notRegistered`
before the bridge joins the pipeline, `.refused` when the pipeline is shutting down or returns the
shared exit-immediately bail-out context, `.yielded` when a report was already being written and
the event declared `yieldsToReportInFlight`, and `.suspendsThisProcess` for an event that asks to
record every thread of this process. That one is refused before the pipeline sees it: recording
them suspends them for the whole write, the monitor's Swift (its id and flags, `configure`,
`writeReportSection`) runs inside that write, and a suspended thread can hold a lock that Swift
needs. Recording all threads stays open to a remote subject, whose threads are suspended in
their own task. The cases are separate because `.yielded` means the
event was dropped exactly as it asked to be, and the others mean something went wrong. `configure`
receives the raw monitor context on purpose: the low-level per-event fields (mach codes,
provided images, machine context, processName) are genuinely low-level, and wrapping them would
just rename them. `EventRequirements` has three presets: `.fatalRemoteSubject`, `.nonFatal`, and
`.opportunistic`, which sets `yieldsToReportInFlight` so the event is dropped rather than written
alongside a report already in flight (more land with the monitors that need them).

## ReportSectionWriter

The wrapper that handles the C-struct quirks (re-passing the writer pointer to its own function
pointers, `withCString` bridging, nil-name array-element convention, and the naming collision
with the C `ReportWriter` typedef). Its name carries no "unsafe" prefix, which would read as a
warning about report-section writing specifically when the whole layer is equally unsafe under
the hood. `encode(_ key:, _ value: some Encodable)` writes an `Encodable` (JSONEncoder →
`addJSONElement`).

## The bridge (the only unsafe code, written once)

`MonitorCore` (public, the implementation base) is an NSObject conforming to
`KSCrashMonitorPlugin` (so `config.plugins` and the C registration path are unchanged); it holds
the api table, the lock-guarded callbacks, and type-erased hook closures. The system calls a
plugin's `onInstall` and `onUninstall` only when its state changes, so the bridge forwards each call as is. `Monitor<M>: MonitorCore` (public, final) fills those hooks with closures that
may capture `M` where `@convention(c)` trampolines cannot; the trampolines themselves are literal
non-capturing closures that recover the (non-generic) base from the api context pointer.

The monitor is built in `Monitor<M>.init`, right after `super.init()` (which is also where
`api.context` escapes `self` via `Unmanaged.passUnretained`; the C side cannot call back before
registration, which cannot precede this initializer returning, so the escape is sound). `monitor`
is a non-optional computed property over a `private var _monitor: M!` backing, not `let monitor:
M`: building it needs `self` as the host's bridge, and Swift's definite-initialization rules
forbid using `self` before `super.init()` returns, so it can't be a `let` assigned in the same
phase as delegating up. The backing is set before `init` returns, so every external access sees
a non-nil monitor for the object's whole observable lifetime. `isRegistered` (`callbacks != nil`,
lock-guarded) is the separate question of whether the bridge has been added to the pipeline yet;
`host.handle` throws `.notRegistered` and the sidecar accessors return nil before then.

Ids are unique per process, enforced in C by `kscmr_addPluginMonitor`, which refuses an id already
registered (and asserts in debug) for every plugin language, not just Swift. Ids route report
sections, sidecar directories and stitching, so a duplicate would misroute one monitor's data
into another's.

## Port status

| Monitor | Status |
|---|---|
| Corpse (CrashReportExtension) | Born on this layer |
| UI (`UIMonitor`) | Born on this layer; reads UIKit on the main thread |
| Disk (`DiskMonitor`) | Ported: its event-time free-storage refresh is a C function handed over as `unsafeCallbacks.willHandleEvent` |
| Boot (`BootMonitor`) | Ported: records the boot time in `allMonitorsDidInstall()` |
| MetricKit | Ported: `MetricKitMonitor: CrashMonitor` (writes no section and does not stitch, so its three report hooks stay NULL), registered via `MetricKitMonitor.plugin(.init())` (it has a real `Configuration`) |
| Profiler | Not a monitor: a profile is written with `KSCrash.shared.report(.profile, id: .profile, capturing: .snapshot(...))` |

**Module placement**: the layer lives in its own target, `KSCrashMonitorPlugins` (product
`MonitorPlugins`), which each module that defines a monitor depends on.
