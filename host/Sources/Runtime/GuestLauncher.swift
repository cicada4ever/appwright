import AgentKit
import EditRunKit
import Darwin
import Foundation
import notify
import Observation
import UIKit

/// How the last guest ended, for the editor's "App stopped" notice.
struct GuestExit: Equatable, Sendable {
    let projectID: UUID
    let build: Int
    let reason: GuestSession.ExitReason
    /// How long the guest ran; nil if it never started.
    let ranForMs: Double?
}

/// Why the last guest died, read from its capture files, for the crash notice and the Show log sheet.
struct GuestCrashDetail: Equatable, Sendable {
    let projectID: UUID
    let build: Int
    let report: GuestCrashReport
}

/// A launch's record and the project it belongs to.
struct GuestLaunchReport: Equatable, Sendable {
    let projectID: UUID
    let record: GuestLaunchRecord
}

/// Where a launch's guest is shown: the full-screen cover, or inside a container the caller puts on screen itself.
enum GuestPresentationTarget: Equatable, Sendable { case cover, inline }

/// Runs one guest at a time: preflight → install → sign → launch in the runtime, driven by `GuestSession`.
/// Build & Run and the agent's success launch share it. Writes each launch to the run's `result.json`
/// (`launch`) and `log.txt` (`launch:` lines), scrubbed of certificate material.
///
/// Logic lives in `GuestSession`, `LaunchPreflight` and `GuestLaunchRecord` (unit-tested); this is the glue.
@MainActor @Observable
final class GuestLauncher {
    /// How long a terminated guest gets to exit before SIGKILL, and how long SIGKILL gets to be confirmed.
    static let exitWaitTimeout: Duration = .seconds(5)
    static let killWaitTimeout: Duration = .seconds(2)
    static let exitPollInterval: Duration = .milliseconds(100)
    /// How long a launched guest gets to show its first scene before the launch is failed and the guest stopped.
    static let defaultFirstSceneTimeout: Duration = .seconds(15)

    private(set) var runningProjectID: UUID?
    private(set) var lastExit: GuestExit?
    /// The project whose preview guest is launching or running, from the launch call itself. A preview is never the
    /// app: `runningProjectID`, `lastExit`, `lastReport` and `lastCrash` stay the app's.
    private(set) var previewProjectID: UUID?
    /// Preview launches begun in this process, so a scenario can tell that none began.
    @ObservationIgnored private(set) var previewLaunchCount = 0
    /// How the last preview guest ended; cleared by the next preview launch.
    private(set) var previewExit: GuestExit?
    /// The newest preview launch, and the newest one whose guest has drawn its first frame (the scene's first
    /// appearance comes about 1.6 s earlier). Observed by the pane, which covers the guest until the two match.
    private(set) var previewLaunchSerial = 0
    private(set) var previewDrawnSerial = 0
    /// What the preview pane keeps over the guest while its launch hasn't drawn (see `PreviewStill`).
    let previewCover = PreviewStillModel()
    private(set) var isShowingGuest = false
    /// Where the latest launch's guest belongs. The cover presenter acts only on `.cover`.
    private(set) var presentation = GuestPresentationTarget.cover
    /// Whether the full-screen cover should be up.
    var wantsCover: Bool { isShowingGuest && presentation == .cover }
    /// Whether a guest cover is actually on screen (reported by the cover view), as opposed to `isShowingGuest`,
    /// which only says one should be: SwiftUI can refuse a presentation, e.g. while a sheet is open.
    private(set) var isCoverOnScreen = false
    /// The running guest's scene controller; nil once it exits.
    private(set) var guestController: UIViewController?
    private(set) var lastRecord: GuestLaunchRecord?
    /// `lastRecord` with its project: updated when the launch settles and again when the guest ends.
    private(set) var lastReport: GuestLaunchReport?
    /// Set shortly after a guest crashes or fails to launch, once its capture files are read; cleared by the next launch.
    private(set) var lastCrash: GuestCrashDetail?
    /// The same for a preview, for its pane.
    private(set) var previewCrash: GuestCrashDetail?

    /// The agent's app check, while it runs and through its Done hand-over: the cover shows a banner and blocks
    /// touches. Only `AgentAppCheckRunner` (through `agentChecks.perform`) sets it, so a user's Run never shows one.
    @ObservationIgnored let agentChecks: AgentCheckTracker
    /// Told before any full-screen launch (Run, tests, a link, an intent) so an open preview pane gives way to the user's. The
    /// build that precedes a Run announces too (`ProjectBuildModel`); a launch is the last chance, for the ones with no build.
    @ObservationIgnored let appTakeover: AppTakeover
    var agentCheck: AgentCheckPresentation? { agentChecks.current }

    /// Set by the presenter: rebuilds the running project (the old guest is terminated first).
    @ObservationIgnored var rebuild: (@MainActor () -> Void)?
    /// Receives every record written: once at launch, again when the guest ends.
    @ObservationIgnored var recordSink: (@MainActor (GuestLaunchRecord) -> Void)?
    /// Called with the project's ID each time its guest shows its first scene, for both Build & Run and home
    /// launches (the home screen orders its tiles by it).
    @ObservationIgnored var onLaunched: (@MainActor (UUID) -> Void)?
    /// Takes a screenshot the guest captured of itself to the agent chat (set by the root view): the project, the PNG.
    /// Returns what became of it, so the run bar can say when the chat couldn't take it.
    @ObservationIgnored var screenshotHandler: (@MainActor (UUID, Data) -> IncomingAttachments.Outcome)?
    /// Nudges the guest to answer request `n` in the capture folder named `runId`. On a device the guest also watches
    /// the folder, so the nudge may not arrive and the capture still works.
    @ObservationIgnored var shotTrigger: @MainActor (String) -> Void = { runId in notify_post("osw.shot.\(runId)") }
    /// The scene's exit callback may not fire while the guest is off screen, so check the process directly.
    @ObservationIgnored var hiddenPollInterval: Duration = .seconds(1)

    @ObservationIgnored let runtime: any GuestRuntime
    @ObservationIgnored private let certificate: @MainActor () -> ImportedCertificate?
    @ObservationIgnored private let installRoot: URL
    @ObservationIgnored private let firstSceneTimeout: Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var session = GuestSession.State.idle
    @ObservationIgnored private var context: Context?
    /// Where the current (or last) launch's guest writes `output.log`; nil before a guest has been launched.
    var captureDirectory: URL? { context?.captureDirectory }
    @ObservationIgnored private var waiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Reading the latest guest's capture files; `awaitCapture()` waits for it.
    @ObservationIgnored private var captureTask: Task<Void, Never>?
    /// The caller waiting in `watch(for:)`, and the timer that ends its window.
    @ObservationIgnored private var watcher: CheckedContinuation<GuestWatchEnd, Never>?
    @ObservationIgnored private var watchTimer: Task<Void, Never>?
    /// Preview launches whose end a `launchPreview` call is still to report: the exit reason once it is known, and the
    /// caller waiting for it. `previewLaunchID` is the latest one (its project is `previewProjectID`).
    @ObservationIgnored private var previewLaunches: Set<Int> = []
    @ObservationIgnored private var previewEnds: [Int: GuestSession.ExitReason] = [:]
    @ObservationIgnored private var previewEndWaiters: [Int: CheckedContinuation<GuestSession.ExitReason, Never>] = [:]
    @ObservationIgnored private var previewLaunchID: Int?
    @ObservationIgnored private var drawnHandlers: [Int: @MainActor () -> Void] = [:]
    /// Bundles signed this run: their first install is force-signed with the current certificate.
    @ObservationIgnored private var signedBundles: Set<String> = []
    /// Tags session events. Build numbers repeat across projects, so they can't tell a late exit from a new guest's.
    @ObservationIgnored private var generation = 0
    /// Launches stopped by their owner (`stopLaunch`) before their guest started: they must never start it.
    @ObservationIgnored private var cancelledLaunches: Set<Int> = []
    /// Launches in flight (registered when requested, so queued ones count) and removals under way, by project.
    @ObservationIgnored private var claims = ProjectLaunchClaims()
    /// Every launched guest's controller until its exit is confirmed, by launch ID. A guest replaced before it
    /// started can still start later, and the runtime no longer holds it (a new `launch` only kills a guest that
    /// already started), so its stray start is terminated through its own controller.
    @ObservationIgnored private var controllers: [Int: UIViewController] = [:]
    /// How many launches back a controller is kept: a start that late is not a realistic race.
    private static let keptControllers = 8

    /// Everything about the launch in flight (or the last one).
    private struct Context {
        let generation: Int
        var record: GuestLaunchRecord
        let log: GuestLaunchLog
        let projectID: UUID
        let kind: GuestLaunchKind
        let runDirectory: URL
        /// Where this launch's guest writes `output.log` and `crash.txt`; nil until the guest is launched.
        var captureDirectory: URL?
        let editStartedAt: ContinuousClock.Instant?
        /// Launches from the home screen: when the tile was tapped.
        let tapStartedAt: ContinuousClock.Instant?
        var launchedAt: ContinuousClock.Instant?
        var isResolved = false
        /// A tests launch: told once when the guest process is up (its time budget starts then).
        var onStarted: (@Sendable () -> Void)?
        /// A preview launch: told once when the guest shows its first scene.
        var onFirstScene: (@MainActor () -> Void)?
        /// Launch request to guest process start, in ms.
        var launchToStartMs: Double?
    }

    init(runtime: any GuestRuntime, certificate: @escaping @MainActor () -> ImportedCertificate?,
         installRoot: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
         firstSceneTimeout: Duration = GuestLauncher.defaultFirstSceneTimeout,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         agentChecks: AgentCheckTracker? = nil, notifications: GuestNotificationScheduler? = nil,
         appTakeover: AppTakeover? = nil) {
        self.agentChecks = agentChecks ?? AgentCheckTracker()
        self.appTakeover = appTakeover ?? AppTakeover()
        self.notifications = notifications
        self.firstSceneTimeout = firstSceneTimeout
        self.sleep = sleep
        self.runtime = runtime
        self.certificate = certificate
        self.installRoot = installRoot
        previewCover.capture = { [weak self] in await self?.capturePreviewStill() }
    }

    // MARK: Controls

    func coverVisibilityChanged(_ visible: Bool) { isCoverOnScreen = visible }

    func stop() { apply(.stopRequested) }
    func back() { apply(.backRequested) }
    /// The user brings the running app back. Like their Run, it takes the screen from an open preview pane, whose next
    /// refresh (at the end of an agent's turn) would otherwise replace the app.
    func show() {
        appTakeover.announce(by: .user)
        apply(.showRequested)
    }
    func requestRebuild() { rebuild?() }

    // MARK: Screenshot for the agent

    /// A capture is under way (the run bar's button is disabled meanwhile).
    private(set) var isCapturingShot = false
    /// Why the last tap on the screenshot button gave nothing; cleared by the next tap and by the next launch.
    private(set) var shotError: String?
    /// How long the capture error stays under the run bar (the screenshot scenes hold it for the capture).
    @ObservationIgnored var shotErrorLingers: Duration = GuestCapsuleScreenshot.errorLingers
    static var shotFailedText: String { String(localized: "Couldn't capture the app's screen.") }
    static var shotChatBusyText: String { String(localized: "Stop the agent to attach a screenshot to this chat.") }
    @ObservationIgnored private var onDemandShot: (directory: URL, shot: OnDemandShot)?

    // MARK: Guest notifications (P-12)

    /// Schedules the running guest's notifications under Appwright's permission; nil leaves them unanswered.
    @ObservationIgnored let notifications: GuestNotificationScheduler?
    /// Serves the current launch's notification requests until its guest ends.
    @ObservationIgnored private var notifyWatch: GuestNotifyWatch?

    private func startNotifyWatch(directory: URL, projectID: UUID) {
        stopNotifyWatch()
        guard let notifications else { return }
        let channel = GuestNotifyChannel(captureDirectory: directory, projectID: projectID, scheduler: notifications,
                                         isAlive: { [weak self] in self?.runtime.isRunning ?? false })
        notifyWatch = GuestNotifyWatch(channel: channel, directory: directory, runId: directory.lastPathComponent)
    }

    private func stopNotifyWatch() {
        notifyWatch?.stop()
        notifyWatch = nil
    }

    /// The run bar's camera button is offered while the guest is up.
    var canShootScreen: Bool { guestController != nil && runningProjectID != nil && captureDirectory != nil }

    /// Asks the running guest for its screen and hands it to the agent chat. Never runs two at once.
    func shootScreenForAgent() async {
        guard canShootScreen, !isCapturingShot, let projectID = runningProjectID, let directory = captureDirectory else { return }
        isCapturingShot = true
        shotError = nil
        defer { isCapturingShot = false }
        let result = await onDemandShot(for: directory).capture()
        guard case .image(let png) = result else { shotError = Self.shotFailedText; return }
        switch screenshotHandler?(projectID, png) {
        case .queued: break
        case .chatBusy: shotError = Self.shotChatBusyText
        case .failed, nil: shotError = Self.shotFailedText
        }
    }

    /// Captures the running guest for the external AppWright bridge without sending it to the AI chat.
    func captureRunningScreenshot() async -> Data? {
        guard canShootScreen, !isCapturingShot, let directory = captureDirectory else { return nil }
        isCapturingShot = true
        defer { isCapturingShot = false }
        guard case .image(let png) = await onDemandShot(for: directory).capture() else { return nil }
        return png
    }

    func dismissShotError() { shotError = nil }

    /// One counter per launch: its numbering must not restart inside a capture folder the guest already answered in.
    private func onDemandShot(for directory: URL) -> OnDemandShot {
        if let existing = onDemandShot, existing.directory == directory { return existing.shot }
        let runId = directory.lastPathComponent
        let sleep = sleep
        let shot = OnDemandShot(captureDirectory: directory,
                                trigger: { [weak self] _ in self?.shotTrigger(runId) },
                                isAlive: { [weak self] in self?.runtime.isRunning ?? false },
                                tick: { try? await sleep(.milliseconds(OnDemandShot.pollMs)) })
        onDemandShot = (directory, shot)
        return shot
    }

    // MARK: Launch

    /// Returns once the guest shows its first scene, or the launch failed or was superseded.
    @discardableResult
    func launch(guest: GuestPackage, projectID: UUID, runDirectory: URL,
                editStartedAt: ContinuousClock.Instant?, shotAtMs: Int? = nil,
                agentCheck: GuestAgentCheck? = nil, testRun: GuestTestRun? = nil,
                presentation: GuestPresentationTarget = .cover, initiator: LaunchInitiator = .user,
                onStarted: (@Sendable () -> Void)? = nil) async -> GuestLaunchRecord {
        let root = installRoot
        let request = LaunchRequest(source: .build, projectID: projectID, bundleId: guest.bundleId, build: guest.buildNumber,
                                    runDirectory: runDirectory, editStartedAt: editStartedAt, tapStartedAt: nil, shotAtMs: shotAtMs,
                                    agentCheck: agentCheck, testRun: testRun, presentation: presentation,
                                    kind: testRun == nil ? .app : .tests, initiator: initiator, onStarted: onStarted)
        return await run(request) {
            do {
                let installed = try GuestInstaller(root: root)
                    .install(app: URL(fileURLWithPath: guest.appPath), bundleId: guest.bundleId, stamp: guest.stamp)
                return Resolved(guest: installed, build: guest.buildNumber, logLine: "installed \(installed.folderName)")
            } catch {
                throw ResolveFailure(message: "install failed: \(error)")
            }
        }
    }

    /// Why a build couldn't be installed without launching it.
    enum InstallRefusal: Error, Equatable {
        case beingDeleted, launchPending, running
        case installFailed(String)

        var message: String {
            switch self {
            case .beingDeleted: String(localized: "This app is being deleted.")
            case .launchPending: String(localized: "The app is starting. Try again in a moment.")
            case .running: String(localized: "Stop the running app, then try again.")
            case .installFailed(let detail): String(localized: "Couldn't install the new build: \(detail)")
            }
        }
    }

    /// Installs `guest` as the project's current build without launching it, which is what refreshes the snapshot Export
    /// reads. Refuses while a launch is queued or the app is running, since replacing a live bundle underneath it is
    /// unsafe. Synchronous on the main actor, so no launch can start between the checks and the install.
    func installWithoutLaunching(guest: GuestPackage, projectID: UUID) throws {
        if claims.isRemoving(projectID) { throw InstallRefusal.beingDeleted }
        if claims.hasPendingLaunch(for: projectID) { throw InstallRefusal.launchPending }
        if runningProjectID == projectID { throw InstallRefusal.running }
        do {
            try GuestInstaller(root: installRoot)
                .install(app: URL(fileURLWithPath: guest.appPath), bundleId: guest.bundleId, stamp: guest.stamp)
        } catch {
            throw InstallRefusal.installFailed(error.localizedDescription)
        }
    }

    /// Whether a tests launch now would stop the user's app. The runtime also runs a preview, which isn't the app.
    var testsLaunchStopsRunningApp: Bool { runningProjectID != nil }

    /// Runs a tests build's guest in test mode (P-13) and returns once it has ended, with its event stream (also copied
    /// to the run folder as `tests-events.jsonl`) and install, sign and launch times. The guest installs in its own slot
    /// (`BuildMode.testsBundleID`). The time budget is the caller's (`TestRun`), which stops this launch alone: `onLaunchID` hands it the ID for
    /// `stopLaunch`. A launch that replaced it mid-run makes the end `.interrupted`. A guest that was running when this
    /// launch began is stopped for it, and the end says so (`stoppedRunningApp`).
    func launchTests(guest: GuestPackage, projectID: UUID, runDirectory: URL, filter: String?,
                     initiator: LaunchInitiator = .user, onLaunchID: @escaping (Int) -> Void, onStarted: @escaping @Sendable () -> Void) async -> TestGuestEnd {
        let request = LaunchRequest(source: .build, projectID: projectID, bundleId: guest.bundleId, build: guest.buildNumber,
                                    runDirectory: runDirectory, editStartedAt: nil, tapStartedAt: nil,
                                    testRun: GuestTestRun(filter: filter), kind: .tests, initiator: initiator, onStarted: onStarted, onLaunchID: onLaunchID)
        // One guest runs at a time: a running app (the user's) is stopped to make room for the tests guest.
        let stoppedRunningApp = testsLaunchStopsRunningApp
        let root = installRoot
        let record = await run(request) {
            do {
                let installed = try GuestInstaller(root: root)
                    .install(app: URL(fileURLWithPath: guest.appPath), bundleId: guest.bundleId)
                return Resolved(guest: installed, build: guest.buildNumber, logLine: "installed \(installed.folderName)")
            } catch {
                throw ResolveFailure(message: "install failed: \(error)")
            }
        }
        await awaitCapture()
        let ours = context?.runDirectory == runDirectory ? context : nil
        let final = ours?.record ?? record
        let events = ours?.captureDirectory.flatMap { try? Data(contentsOf: $0.appendingPathComponent(GuestTestRun.eventsFileName)) }
        if let events { try? events.write(to: runDirectory.appendingPathComponent(GuestTestRun.eventsFileName), options: .atomic) }
        let phases = TestLaunchPhases(installMs: final.installMs, signMs: final.signMs, launchMs: ours?.launchToStartMs)
        let kind: TestGuestEnd.Kind
        switch final.outcome {
        // A tests guest exits on its own, which the session counts as a crash; only a crash report makes it one.
        case .crashed: kind = final.crash.map { .crashed($0) } ?? .exited(code: nil)
        case .replaced: kind = .interrupted
        case .stopped, .launched: kind = .exited(code: nil)
        case .launchFailed, .signFailed, .signatureRejected, .certificateMissing, .extensionMissing:
            kind = .launchFailed(final.detail ?? final.outcome.rawValue)
        }
        return TestGuestEnd(kind: kind, events: events, phases: phases, stoppedRunningApp: stoppedRunningApp)
    }

    /// Launches a built preview guest inline, in place of whatever guest is running (one guest at a time), and returns
    /// once its own guest has ended, with why. A preview is not the app: it stamps no last launch, never counts as the
    /// running app, serves no notifications and leaves `lastReport`, `lastCrash` and `lastExit` to the app. Its state is
    /// `previewProjectID`, which is set before the first suspension (so `stop()` can always end the launch), and
    /// `previewExit`. `onLaunchID` hands over the launch's ID for `stopLaunch`; `onFirstScene` fires once the guest has
    /// shown a scene (the first frame can still be a moment away) and `onDrawn` once that frame is up.
    func launchPreview(guest: GuestPackage, projectID: UUID, runDirectory: URL,
                       onLaunchID: @escaping (Int) -> Void = { _ in },
                       onFirstScene: @escaping @MainActor () -> Void = {},
                       onDrawn: @escaping @MainActor () -> Void = {}) async -> GuestSession.ExitReason {
        var launchID = 0
        let request = LaunchRequest(source: .build, projectID: projectID, bundleId: guest.bundleId, build: guest.buildNumber,
                                    runDirectory: runDirectory, editStartedAt: nil, tapStartedAt: nil,
                                    presentation: .inline, kind: .preview, onFirstScene: onFirstScene,
                                    onLaunchID: { [self] id in
            launchID = id
            previewLaunches.insert(id)
            previewLaunchCount += 1
            previewLaunchID = id
            previewProjectID = projectID
            drawnHandlers[id] = onDrawn
            previewLaunchSerial = id
            previewCover.send(.launching)
            onLaunchID(id)
        })
        let root = installRoot
        let record = await run(request) {
            do {
                let installed = try GuestInstaller(root: root)
                    .install(app: URL(fileURLWithPath: guest.appPath), bundleId: guest.bundleId)
                return Resolved(guest: installed, build: guest.buildNumber, logLine: "installed \(installed.folderName)")
            } catch {
                throw ResolveFailure(message: "install failed: \(error)")
            }
        }
        return await endOfPreview(launchID, firstResult: record)
    }

    /// Ends the latest preview launch at whatever stage it is at, and returns at once (its `launchPreview` call reports
    /// `.stopped`). Unlike `stop()` it also reaches a launch still queued behind the guest it replaces, which would
    /// otherwise start anyway. Does nothing when no preview is launching or running, so it never stops the app.
    func stopPreview() {
        guard let launchID = previewLaunchID else { return }
        if launchID == generation || isLive(launchID) { cancelledLaunches.insert(launchID) }
        if isLive(launchID) { apply(.stopRequested) }
    }

    /// The reason preview launch `launchID` ended. Every launch the session ran reports its exit (`perform`); one that
    /// was superseded or abandoned before it had a guest never does, so it is read off its record.
    private func endOfPreview(_ launchID: Int, firstResult record: GuestLaunchRecord) async -> GuestSession.ExitReason {
        if let reason = previewEnds.removeValue(forKey: launchID) {
            previewLaunches.remove(launchID)
            return reason
        }
        guard isLive(launchID) else {
            previewLaunches.remove(launchID)
            clearPreview(ifLatest: launchID)
            return record.outcome == .replaced ? .replaced : .launchFailed(record.detail ?? record.outcome.rawValue)
        }
        return await withCheckedContinuation { previewEndWaiters[launchID] = $0 }
    }

    /// The newest preview launch is over, however it ended (a launch that fails at once never had a guest to end): the
    /// pane's cover goes with it, from here and not from a view's observation, which can miss a set-and-cleared pair.
    private func clearPreview(ifLatest launchID: Int) {
        guard previewLaunchID == launchID else { return }
        previewLaunchID = nil
        previewProjectID = nil
        previewCover.send(.guestEnded)
    }

    /// Hands a preview launch's exit to the call waiting on it (or keeps it for `endOfPreview`), and drops the preview's
    /// state if this was the latest preview launch.
    private func noteLaunchEnded(_ launchID: Int, _ reason: GuestSession.ExitReason) {
        guard previewLaunches.contains(launchID) else { return }
        drawnHandlers[launchID] = nil
        clearPreview(ifLatest: launchID)
        if let waiter = previewEndWaiters.removeValue(forKey: launchID) {
            previewLaunches.remove(launchID)
            waiter.resume(returning: reason)
        } else {
            previewEnds[launchID] = reason
        }
    }

    /// Launches an app that is already installed (the Apps home screen): no build, no reinstall. Same preflight, sign
    /// and one-guest rules as `launch(guest:)`; the record is written to `runs/<stamp>-<executable>-home`.
    /// `requestedAt` is the tap, for `tapToFirstSceneMs`.
    @discardableResult
    func launchInstalled(bundleId: String, projectID: UUID,
                         requestedAt: ContinuousClock.Instant = .now) async -> GuestLaunchRecord {
        let installer = GuestInstaller(root: installRoot)
        let request = LaunchRequest(source: .home, projectID: projectID, bundleId: bundleId, build: 0,
                                    runDirectory: homeRunDirectory(bundleId: bundleId, installer: installer),
                                    editStartedAt: nil, tapStartedAt: requestedAt)
        return await run(request) {
            do {
                let app = try installer.installed(bundleId: bundleId)
                return Resolved(guest: app.guest, build: app.buildNumber ?? 0,
                                logLine: "opened installed app \(app.guest.folderName)")
            } catch GuestInstallerError.notInstalled {
                throw ResolveFailure(message: Self.notInstalledMessage)
            } catch {
                throw ResolveFailure(message: "Can't open the installed app: \(error)")
            }
        }
    }

    /// What tapping an installed app does anywhere (the Apps tile, a run link, the Open App intent): a running app of
    /// this project is brought back, anything else is launched from its installed build.
    func openInstalled(bundleId: String, projectID: UUID, requestedAt: ContinuousClock.Instant = .now) async {
        if runningProjectID == projectID { show(); return }
        await launchInstalled(bundleId: bundleId, projectID: projectID, requestedAt: requestedAt)
    }

    /// Why an app can't be removed right now.
    enum RemoveError: Error, Equatable, LocalizedError {
        case launchInProgress, didNotExit
        var errorDescription: String? {
            switch self {
            case .launchInProgress: String(localized: "This app is starting. Try again in a moment.")
            case .didNotExit: String(localized: "The app didn't exit. Try again in a moment.")
            }
        }
    }

    /// Uninstalls the app and its data container (`GuestInstaller.uninstall`). If this project's guest is running it
    /// is stopped first and its exit confirmed; while a launch of the project is still preparing the removal is
    /// refused, because that launch would run (or reinstall) what is being deleted.
    func removeInstalled(bundleId: String, projectID: UUID) async throws -> UninstallReport {
        // From here until the uninstall is done, `run` fails any launch of this project (see there). A launch that was
        // already requested, queued behind a replacement or not, would run what is being deleted: refuse instead.
        claims.beginRemoval(of: projectID)
        defer { claims.endRemoval(of: projectID) }
        if claims.hasPendingLaunch(for: projectID) { throw RemoveError.launchInProgress }
        try await quiesce(projectID: projectID)
        // A request may have been made during the exit wait; nothing suspends between this check and the uninstall.
        if claims.hasPendingLaunch(for: projectID) { throw RemoveError.launchInProgress }
        signedBundles.remove(bundleId)
        // The project's tests slot goes with it (absent unless the agent ran tests). First, so a missing app slot
        // can't leave it behind.
        // So does its preview slot (absent unless a preview ran).
        for slot in [BuildMode.testsBundleID(for: bundleId), BuildMode.previewBundleID(for: bundleId)] {
            signedBundles.remove(slot)
            _ = try? GuestInstaller(root: installRoot).uninstall(bundleId: slot)
        }
        if previewExit?.projectID == projectID { previewExit = nil }
        return try GuestInstaller(root: installRoot).uninstall(bundleId: bundleId)
    }

    private func quiesce(projectID: UUID) async throws {
        guard let context, context.projectID == projectID else { return }
        let launchID = context.generation
        if case .preparing(let build) = session, build == launchID { throw RemoveError.launchInProgress }
        guard isLive(launchID) else { return }
        guard await stopAndConfirm(launchID) == .confirmed else { throw RemoveError.didNotExit }
        // A launch of this project may have started while we waited.
        if self.context?.projectID == projectID, case .preparing = session { throw RemoveError.launchInProgress }
        if lastExit?.projectID == projectID { lastExit = nil }
    }

    /// Stops the launch's guest if it is still live and waits for its exit to be confirmed. `.confirmed` also when it
    /// had already ended.
    private func stopAndConfirm(_ launchID: Int) async -> TerminationWait.Result {
        guard isLive(launchID) else { return .confirmed }
        apply(.stopRequested)
        let ticks = { (window: Duration) in Int(window / Self.exitPollInterval) }
        return await TerminationWait.run(
            terminateTicks: ticks(Self.exitWaitTimeout), killTicks: ticks(Self.killWaitTimeout),
            isConfirmed: { [self] in
                confirmExitIfProcessIsGone()
                return !isLive(launchID)
            },
            kill: { [runtime] in runtime.kill() },
            tick: { try? await Task.sleep(for: Self.exitPollInterval) })
    }

    /// Stops launch `launchID` only, and waits until its guest is gone; any other launch (the user's app) is left
    /// alone. A launch that hasn't started its guest yet is marked so it never does. False if the exit didn't confirm.
    func stopLaunch(_ launchID: Int) async -> Bool {
        if launchID == generation || isLive(launchID) { cancelledLaunches.insert(launchID) }
        return await stopAndConfirm(launchID) == .confirmed
    }

    /// Stops the guest of the latest launch and waits until it is gone. False if it did not confirm in time.
    /// For callers that own the guest they launched (the agent's app check).
    func stopLatestAndWait() async -> Bool {
        guard let launchID = context?.generation else { return true }
        return await stopAndConfirm(launchID) == .confirmed
    }

    // A launch record's detail is written to the run's files and read by the agent, so these stay English.
    static let beingDeletedMessage = GuestSession.beingDeleted
    static let notInstalledMessage = GuestSession.notInstalled

    private struct LaunchRequest {
        let source: GuestLaunchRecord.Source
        let projectID: UUID
        let bundleId: String
        /// The record's build number until the install is known (home launches read it from the bundle).
        let build: Int
        let runDirectory: URL
        let editStartedAt: ContinuousClock.Instant?
        let tapStartedAt: ContinuousClock.Instant?
        /// The guest captures its screen this many ms after it reads the launch; nil for no capture.
        var shotAtMs: Int? = nil
        /// See `GuestLaunchSpec.agentCheck`.
        var agentCheck: GuestAgentCheck? = nil
        /// See `GuestLaunchSpec.testRun`.
        var testRun: GuestTestRun? = nil
        var presentation = GuestPresentationTarget.cover
        var kind = GuestLaunchKind.app
        /// An agent's launch leaves an open preview pane open (see `AppTakeover`).
        var initiator = LaunchInitiator.user
        /// See `Context.onStarted`.
        var onStarted: (@Sendable () -> Void)? = nil
        /// See `Context.onFirstScene`.
        var onFirstScene: (@MainActor () -> Void)? = nil
        /// Told the launch's ID as soon as it has one, so its owner can stop exactly this launch (`stopLaunch`).
        var onLaunchID: ((Int) -> Void)? = nil
    }

    private struct Resolved {
        let guest: InstalledGuest
        let build: Int
        let logLine: String
    }

    /// Why the guest couldn't be put in place; `message` is shown and logged as is.
    private struct ResolveFailure: Error { let message: String }

    private func homeRunDirectory(bundleId: String, installer: GuestInstaller) -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let name = HomeLaunchRun.directoryName(stamp: stamp, executable: try? installer.installed(bundleId: bundleId).executable,
                                               bundleId: bundleId)
        return installRoot.appendingPathComponent("runs/\(name)", isDirectory: true)
    }

    /// The shared path: generation bump → wait for the previous guest → preflight → resolve (install, or read the
    /// installed app) → sign → sign verdict → launch.
    private func run(_ request: LaunchRequest, resolve: () throws -> Resolved) async -> GuestLaunchRecord {
        // Before anything waits: a preview must not build or launch over this guest. A preview's own launch is not one.
        if request.kind != .preview { appTakeover.announce(by: request.initiator) }
        if request.kind.reportsToEditor { agentChecks.launchStarted() }
        generation += 1
        let launchID = generation
        claims.request(generation: launchID, projectID: request.projectID)
        defer { claims.finish(generation: launchID); cancelledLaunches.remove(launchID) }
        request.onLaunchID?(launchID)
        apply(.launchRequested(build: launchID))
        let waited = await waitForPreviousGuest()
        // A newer launch may have taken over while we waited: it owns the context now.
        guard launchID == generation else { return currentRecord(launchID) }

        let redactor = CertificateRedactor(certificate: certificate())
        if request.kind.reportsToEditor {
            lastExit = nil
            lastCrash = nil
            shotError = nil
        } else {
            previewExit = nil
            previewCrash = nil
        }
        let record = GuestLaunchRecord(runtime: runtime.kind, build: request.build, outcome: .launchFailed,
                                       source: request.source, redactor: redactor)
        let log = GuestLaunchLog(runDirectory: request.runDirectory, redactor: redactor)
        context = Context(generation: launchID, record: record, log: log, projectID: request.projectID, kind: request.kind,
                          runDirectory: request.runDirectory, editStartedAt: request.editStartedAt, tapStartedAt: request.tapStartedAt,
                          onStarted: request.onStarted, onFirstScene: request.onFirstScene)
        presentation = request.presentation
        // `fail` needs the context, so this is the first point it can run. Before any install or sign.
        if claims.isRemoving(request.projectID) { return fail(launchID, .launchFailed, Self.beingDeletedMessage) }
        if waited == .timedOut { return abandon(launchID, GuestSession.previousDidNotExit) }
        if cancelledLaunches.contains(launchID) { return endCancelled(launchID) }

        let preflight = LaunchPreflight.check(requiresCertificate: runtime.requiresCertificate,
                                              hasCertificate: certificate() != nil,
                                              extensionBundleId: runtime.extensionBundleId)
        if let outcome = GuestLaunchRecord.Outcome(preflight) {
            return fail(launchID, outcome, "preflight: \(outcome.rawValue)")
        }

        let clock = ContinuousClock()
        var started = clock.now
        let resolved: Resolved
        do {
            resolved = try resolve()
        } catch let failure as ResolveFailure {
            return fail(launchID, .launchFailed, failure.message)
        } catch {
            return fail(launchID, .launchFailed, "install failed: \(error)")
        }
        update {
            // A home launch installs nothing, so it has no install time.
            if request.source == .build { $0.installMs = started.duration(to: clock.now).milliseconds }
            $0.build = resolved.build
        }
        log.line(resolved.logLine)
        let installed = resolved.guest

        let force = SignPolicy.forcesSign(bundleId: request.bundleId, alreadySigned: signedBundles.contains(request.bundleId))
        let signed = await runtime.sign(installed, force: force)
        guard isPreparing(launchID) else { return currentRecord(launchID) }
        if cancelledLaunches.contains(launchID) { return endCancelled(launchID) }
        update {
            $0.signMs = signed.signMilliseconds
            $0.verifyMs = signed.verifyMilliseconds
            $0.signatureValid = signed.signatureValid
        }
        log.line("signed in \(Int(signed.signMilliseconds)) ms (force \(force)); checkCodeSignature \(signed.signatureValid ? "OK" : "REJECTED")")
        if let outcome = GuestLaunchRecord.Outcome(signError: signed.error, signatureValid: signed.signatureValid) {
            let detail = signed.error.map { "sign failed: \($0)" } ?? "checkCodeSignature rejected the signature"
            return fail(launchID, outcome, detail)
        }
        signedBundles.insert(request.bundleId)

        started = clock.now
        context?.launchedAt = started
        let spec = captureSpec(for: installed, shotAtMs: request.shotAtMs, agentCheck: request.agentCheck, testRun: request.testRun)
        context?.captureDirectory = spec.captureDirectory
        pruneCaptureFolders(of: installed)
        if request.kind.servesNotifications {
            startNotifyWatch(directory: spec.captureDirectory, projectID: request.projectID)
        } else {
            stopNotifyWatch()
        }
        let controller = runtime.launch(spec) { [weak self] event in self?.handle(event, launchID: launchID) }
        controllers[launchID] = controller
        controllers = controllers.filter { $0.key > launchID - Self.keptControllers }
        // Present at once: the extension request only starts when the controller's view loads.
        guestController = controller
        if request.kind.countsAsRunningApp { runningProjectID = request.projectID }
        startHiddenPoll(launchID: launchID)
        if request.kind == .preview { watchForDrawn(launchID, directory: spec.captureDirectory) }
        apply(.controllerReady(build: launchID, resolvesOnExit: request.testRun != nil))
        // A tests run resolves only when its guest ends (`TestRun` owns the time budget once it starts); it may show no
        // scene, so the cap is on the process starting instead.
        await waitForResolution(launchID, timeout: firstSceneTimeout,
                                onTimeout: request.testRun == nil ? .firstSceneTimedOut(build: launchID) : .startTimedOut(build: launchID))
        return currentRecord(launchID)
    }

    // MARK: Preview drawn and still

    /// Reads the guest's output for the line its generated main prints after the first committed frame. Ends with the
    /// launch. Only an embedded guest runs code that prints it.
    private func watchForDrawn(_ launchID: Int, directory: URL) {
        guard runtime.kind == .embedded else { return }
        let log = directory.appendingPathComponent(GuestCaptureLocation.logFileName)
        Task { [weak self] in
            while let self, self.isLive(launchID), self.previewDrawnSerial < launchID {
                let drawn = await Task.detached(priority: .userInitiated) {
                    (try? Data(contentsOf: log)).map(GuestPreviewMain.hasDrawn(log:)) ?? false
                }.value
                if drawn { self.markDrawn(launchID); return }
                try? await Task.sleep(for: Self.drawnPollInterval)
            }
        }
    }

    private static let drawnPollInterval: Duration = .milliseconds(50)

    private func markDrawn(_ launchID: Int) {
        guard launchID == previewLaunchID, previewDrawnSerial < launchID else { return }
        previewDrawnSerial = launchID
        previewCover.send(.guestDrawn)
        drawnHandlers.removeValue(forKey: launchID)?()
    }

    /// The running preview's screen as a PNG, or nil (no preview guest, no answer, or a blank frame). Never the app's.
    func capturePreviewStill() async -> Data? {
        guard previewProjectID != nil, context?.kind == .preview, let directory = captureDirectory else { return nil }
        guard case .image(let png) = await onDemandShot(for: directory).capture() else { return nil }
        return png
    }

    // MARK: Events

    private func handle(_ event: GuestEvent, launchID: Int) {
        switch event {
        case .started(let pid):
            context?.log.line("guest started pid=\(pid)")
            if context?.generation == launchID {
                let launchedAt = context?.launchedAt
                context?.launchToStartMs = launchedAt.map { $0.duration(to: .now).milliseconds }
                context?.onStarted?()
                context?.onStarted = nil
            }
            apply(.started(build: launchID))
        case .firstScene:
            apply(.firstScene(build: launchID))
        case .failed(let message):
            context?.log.line("guest failed: \(message)")
            apply(.failed(build: launchID, message))
            controllers[launchID] = nil
        case .exited:
            apply(.exited(build: launchID))
            controllers[launchID] = nil
        }
    }

    /// `override` replaces the recorded outcome for failures that happen before the guest process exists.
    private func apply(_ event: GuestSession.Event, override: GuestLaunchRecord.Outcome? = nil) {
        let (next, effects) = GuestSession.reduce(session, event)
        session = next
        for effect in effects { perform(effect, override: override) }
    }

    private func perform(_ effect: GuestSession.Effect, override: GuestLaunchRecord.Outcome?) {
        switch effect {
        case .terminateCurrent: runtime.stop()
        case .terminateStray(let launchID): controllers[launchID].map(runtime.terminate)
        case .present: isShowingGuest = true
        case .dismiss:
            isShowingGuest = false
            // The app check and its watcher are about the app: a preview going away is not their dismissal.
            if context?.kind.reportsToEditor ?? true {
                agentChecks.guestDismissed()
                finishWatch(.hidden)
            }
        case .recordLaunched(let launchID): recordLaunched(launchID)
        case .recordExit(let launchID, let reason):
            noteLaunchEnded(launchID, reason)
            recordExit(launchID, reason, override: override)
        }
    }

    private func recordLaunched(_ launchID: Int) {
        guard var context, context.generation == launchID else { return }
        let now = ContinuousClock.now
        context.record.outcome = .launched
        context.record.launchToFirstSceneMs = context.launchedAt.map { $0.duration(to: now).milliseconds }
        context.record.editToRunMs = context.editStartedAt.map { $0.duration(to: now).milliseconds }
        context.record.tapToFirstSceneMs = context.tapStartedAt.map { $0.duration(to: now).milliseconds }
        context.log.line("first scene")
        resolve(&context)
        if context.kind.stampsLastLaunch { onLaunched?(context.projectID) }
        context.onFirstScene?()
        self.context?.onFirstScene = nil
        // The stub draws nothing and prints nothing: its first scene is as drawn as it gets.
        if context.kind == .preview, runtime.kind == .stub { markDrawn(launchID) }
    }

    private func recordExit(_ launchID: Int, _ reason: GuestSession.ExitReason, override: GuestLaunchRecord.Outcome?) {
        guard var context, context.generation == launchID else { return }
        let ranFor = context.launchedAt.map { $0.duration(to: .now).milliseconds }
        context.record.outcome = override ?? GuestLaunchRecord.Outcome(reason)
        context.record.ranForMs = ranFor
        context.record.setDetail(reason.detail, redactor: context.log.redactor)
        context.log.line("guest ended: \(context.record.outcome.rawValue)\(reason.detail.map { " (\($0))" } ?? "")")
        if reason != .replaced {
            let exit = GuestExit(projectID: context.projectID, build: context.record.build, reason: reason, ranForMs: ranFor)
            if context.kind.reportsToEditor { lastExit = exit } else { previewExit = exit }
        }
        guestController = nil
        if context.kind.countsAsRunningApp { runningProjectID = nil }
        if context.kind.servesNotifications { stopNotifyWatch() }
        resolve(&context)
        if context.kind.reportsToEditor { finishWatch(.exited) }
        startCapture(of: context)
    }

    /// Saves the record, tells the sink and wakes the launch that is waiting on it.
    private func resolve(_ context: inout Context) {
        context.isResolved = true
        publish(context)
        waiter?.resume()
        waiter = nil
    }

    /// Saves the record and tells the observers and the sink, without waking anyone.
    private func publish(_ context: Context) {
        context.log.write(context.record)
        if context.kind.reportsToEditor {
            lastRecord = context.record
            lastReport = GuestLaunchReport(projectID: context.projectID, record: context.record)
            recordSink?(context.record)
        }
        self.context = context
    }

    /// Ends a launch that was stopped before its guest started, as a stop and not a failed launch: its caller, and a
    /// preview's exit, say `.stopped`.
    private func endCancelled(_ launchID: Int) -> GuestLaunchRecord {
        guard isPreparing(launchID) else { return fail(launchID, .stopped, "stopped before it started") }
        context?.log.line("stopped before it started")
        apply(.stopRequested)
        return currentRecord(launchID)
    }

    private func fail(_ launchID: Int, _ outcome: GuestLaunchRecord.Outcome, _ message: String) -> GuestLaunchRecord {
        context?.log.line(message)
        apply(.failed(build: launchID, message), override: outcome)
        return currentRecord(launchID)
    }

    // MARK: Crash capture

    private struct CaptureJob: Sendable {
        let launchID: Int
        let record: GuestLaunchRecord
        let log: GuestLaunchLog
        let runDirectory: URL
        let captureDirectory: URL
        let readsCrash: Bool
    }

    private struct CaptureFiles: Sendable {
        var crash: Data?
        var log: Data?
        var problems: [String] = []
    }

    private func captureSpec(for installed: InstalledGuest, shotAtMs: Int?, agentCheck: GuestAgentCheck?,
                             testRun: GuestTestRun? = nil) -> GuestLaunchSpec {
        let runId = UUID().uuidString
        let container = GuestCaptureLocation.container(installRoot: installRoot, dataUUID: installed.dataUUID)
        return GuestLaunchSpec(guest: installed, runId: runId,
                               captureDirectory: GuestCaptureLocation.directory(container: container, runId: runId),
                               shotAtMs: shotAtMs, agentCheck: agentCheck, testRun: testRun)
    }

    /// Keeps the newest few launches' capture folders in the guest's container. Off the main actor.
    private func pruneCaptureFolders(of installed: InstalledGuest) {
        let container = GuestCaptureLocation.container(installRoot: installRoot, dataUUID: installed.dataUUID)
        Task.detached(priority: .utility) { GuestCaptureLocation.prune(container: container) }
    }

    /// After an exit: copy the guest's output into the run folder and, for a crash or failed launch, read why.
    private func startCapture(of context: Context) {
        guard let captureDirectory = context.captureDirectory else { return }
        let outcome = context.record.outcome
        let job = CaptureJob(launchID: context.generation, record: context.record, log: context.log,
                             runDirectory: context.runDirectory, captureDirectory: captureDirectory,
                             readsCrash: outcome == .crashed || outcome == .launchFailed)
        let previous = captureTask
        captureTask = Task { [weak self] in
            await previous?.value
            let files = await Task.detached(priority: .utility) { Self.readCapture(job) }.value
            self?.applyCapture(files, job)
        }
    }

    /// Waits for the latest exit's capture files to be read and applied.
    func awaitCapture() async { await captureTask?.value }

    /// File I/O only; runs off the main actor. Failures come back as text for the run's log, never as errors.
    private nonisolated static func readCapture(_ job: CaptureJob) -> CaptureFiles {
        var files = CaptureFiles()
        let manager = FileManager.default
        let logURL = job.captureDirectory.appendingPathComponent(GuestCaptureLocation.logFileName)
        let crashURL = job.captureDirectory.appendingPathComponent(GuestCaptureLocation.crashFileName)
        if manager.fileExists(atPath: logURL.path) {
            do {
                let data = try Data(contentsOf: logURL)
                files.log = data
                try manager.createDirectory(at: job.runDirectory, withIntermediateDirectories: true)
                try data.write(to: job.runDirectory.appendingPathComponent("guest-output.txt"), options: .atomic)
            } catch { files.problems.append("crash-capture: output.log: \(error.localizedDescription)") }
        }
        if job.readsCrash, manager.fileExists(atPath: crashURL.path) {
            do { files.crash = try Data(contentsOf: crashURL) } catch {
                files.problems.append("crash-capture: crash.txt: \(error.localizedDescription)")
            }
        }
        return files
    }

    private func applyCapture(_ files: CaptureFiles, _ job: CaptureJob) {
        for problem in files.problems { job.log.line(problem) }
        guard job.readsCrash, let report = GuestCrashParser.parse(crash: files.crash, log: files.log) else { return }
        var record = job.record
        record.crash = report.summary
        if var current = context, current.generation == job.launchID {
            current.record = record
            publish(current)
            let detail = GuestCrashDetail(projectID: current.projectID, build: record.build, report: report)
            if current.kind.reportsToEditor { lastCrash = detail }
            if current.kind == .preview { previewCrash = detail }
        } else {
            job.log.write(record)
        }
    }

    // MARK: Watching

    /// Waits for the running guest to end, be hidden (the user tapped Back), or `duration` to pass, whichever is
    /// first. Returns at once if the guest has already ended. One watcher at a time.
    func watch(for duration: Duration) async -> GuestWatchEnd {
        guard let context, context.isResolved, context.record.outcome == .launched, isLive(context.generation) else {
            return .exited
        }
        guard isShowingGuest else { return .hidden }
        let sleep = self.sleep
        return await withCheckedContinuation { continuation in
            watcher = continuation
            watchTimer = Task { [weak self] in
                try? await sleep(duration)
                guard !Task.isCancelled else { return }
                self?.finishWatch(.windowElapsed)
            }
        }
    }

    private func finishWatch(_ end: GuestWatchEnd) {
        watchTimer?.cancel()
        watchTimer = nil
        watcher?.resume(returning: end)
        watcher = nil
    }

    // MARK: Helpers

    private func update(_ change: (inout GuestLaunchRecord) -> Void) {
        guard var context else { return }
        change(&context.record)
        self.context = context
    }

    /// The record of launch `launchID`, or `.replaced` if a newer launch took over its context.
    private func currentRecord(_ launchID: Int) -> GuestLaunchRecord {
        if let context, context.generation == launchID { return context.record }
        return GuestLaunchRecord(runtime: runtime.kind, build: 0, outcome: .replaced,
                                 redactor: CertificateRedactor(certificate: nil))
    }

    private func isPreparing(_ launchID: Int) -> Bool { session == .preparing(build: launchID) }

    private func isLive(_ launchID: Int) -> Bool {
        switch session {
        case .preparing(let current): current == launchID
        case .running(let guest): guest.build == launchID
        case .replacing(let old, _): old.build == launchID
        case .idle, .exited: false
        }
    }

    /// Waits for the launch to resolve: the first scene (or a failure), or for a tests run its end. `onTimeout` is
    /// applied after the cap; the session ignores it once the scene showed (or, for tests, the process started).
    private func waitForResolution(_ launchID: Int, timeout cap: Duration, onTimeout: GuestSession.Event) async {
        guard context?.generation == launchID, context?.isResolved == false else { return }
        let timeout = Task { [weak self, sleep] in
            try? await sleep(cap)
            guard !Task.isCancelled else { return }
            self?.apply(onTimeout)
        }
        await withCheckedContinuation { waiter = $0 }
        timeout.cancel()
    }

    /// A replaced guest stays ours until its exit is confirmed (the exit event, or its process gone): the new
    /// guest can't start, or install over its files, before then. SIGKILL is only a request.
    private func waitForPreviousGuest() async -> TerminationWait.Result {
        guard case .replacing = session else { return .confirmed }
        let ticks = { (window: Duration) in Int(window / Self.exitPollInterval) }
        let result = await TerminationWait.run(
            terminateTicks: ticks(Self.exitWaitTimeout), killTicks: ticks(Self.killWaitTimeout),
            isConfirmed: { [self] in
                confirmExitIfProcessIsGone()
                if case .replacing = session { return false }
                return true
            },
            kill: { [runtime] in runtime.kill() },
            tick: { try? await Task.sleep(for: Self.exitPollInterval) })
        if result == .timedOut { apply(.terminationTimedOut) }
        return result
    }

    /// The scene's exit callback may not fire while the guest is off screen, so check the process directly.
    /// Only for a guest that did start: before that, `isRunning` is false for a guest that is still coming up.
    private func confirmExitIfProcessIsGone() {
        switch session {
        case .running(let guest) where !guest.shown && guest.hasStarted && !runtime.isRunning:
            apply(.exited(build: guest.build))
            controllers[guest.build] = nil   // its exit event won't come: off screen, the scene has no delegate
        case .replacing(let old, _) where old.hasStarted && !runtime.isRunning:
            apply(.exited(build: old.build))
            controllers[old.build] = nil
        default:
            break
        }
    }

    /// Ends launch `launchID` without a guest (the previous one never confirmed its exit).
    private func abandon(_ launchID: Int, _ message: String) -> GuestLaunchRecord {
        guard var context, context.generation == launchID else { return currentRecord(launchID) }
        context.record.outcome = .launchFailed
        context.record.setDetail(message, redactor: context.log.redactor)
        context.log.line(message)
        resolve(&context)
        return context.record
    }

    private func startHiddenPoll(launchID: Int) {
        pollTask?.cancel()
        pollTask = Task { [weak self, hiddenPollInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: hiddenPollInterval)
                guard let self, self.isLive(launchID) else { return }
                self.confirmExitIfProcessIsGone()
            }
        }
    }
}

private extension Duration {
    var milliseconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }
}
