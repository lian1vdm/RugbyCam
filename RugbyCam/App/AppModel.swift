import AVFoundation
import Combine
import CoreMedia
import Foundation
import SwiftUI
import UIKit

/// Ties the camera, the recorder, the tracking, the mount and the stream
/// together, and holds everything the screen shows.
///
/// Threads: the @Published values change on the main thread only. Frames arrive
/// on the camera's capture queue. Tracking results arrive on the tracking queue.
final class AppModel: ObservableObject, CameraEngineDelegate {
    private static let streamKeyAccount = "streamKey"

    // MARK: - Shown on screen (main thread only)

    @Published var settings = AppSettings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            settingsChanged(from: oldValue)
            refreshWatermark()
        }
    }
    @Published var streamKey = Keychain.get(AppModel.streamKeyAccount) {
        didSet {
            Keychain.set(streamKey, for: AppModel.streamKeyAccount)
        }
    }
    @Published var cameraInfo = CameraInfo() {
        didSet {
            refreshScoreOverlay()
            refreshWatermark()
        }
    }
    @Published var cameraProblem: String?
    @Published var zoom = 1.0
    @Published var isRecording = false
    @Published var recordingSeconds = 0 {
        didSet {
            if recordingSeconds != oldValue {
                refreshScoreOverlay()
            }
        }
    }
    @Published var score = ScoreState.load() {
        didSet {
            guard score != oldValue else { return }
            score.save()
            refreshScoreOverlay()
        }
    }
    @Published var followEnabled = false
    @Published var autoZoomEnabled = false
    @Published var mountState = MountState.idle
    @Published var streamState = StreamState.off
    @Published var snapshot = TrackingSnapshot()
    @Published var ballModelStatus = "Looking for a ball model"
    @Published var playerModelStatus = ""
    @Published var hasBallModel = false
    @Published var captureFPS = 0
    @Published var droppedFrames = 0
    @Published var notice: String?
    @Published var mountLog: [String] = []
    @Published var isHot = false
    @Published var remoteConnected = false     // an iPad looked at the control panel in the last few seconds
    @Published var remoteProblem: String?
    @Published var remotePin = ""
    @Published var backupText: String?          // what the wide backup recording is doing

    // MARK: - Parts

    let camera = CameraEngine()
    let training = TrainingStore()
    let framing = FramingStore()
    private lazy var backupRecorder = Recorder(queue: camera.captureQueue)
    private var backupURL: URL?
    private var cameraBackupWanted = false       // what the camera was set up with
    private var autoZoomResume: DispatchWorkItem?
    private var remoteFramingCache: (id: String, ball: NBox?, result: PictureFraming)?
    private let scoreOverlay = ScoreOverlay()
    private let watermarkOverlay = WatermarkOverlay()
    private let remote = RemoteServer()
    private var remoteSeenWork: DispatchWorkItem?
    private lazy var recorder = Recorder(queue: camera.captureQueue)
    private let tracking = TrackingEngine()
    private let mount = MountController()
    private let streamer: LiveStreamer = Streamers.make()

    private var started = false
    private var settingsOpen = false
    private var clock: Timer?
    // Carrying on after an interruption.
    private var lastFrameUptime = ProcessInfo.processInfo.systemUptime   // capture queue only
    private var resumeWhenFramesReturn = false                          // capture queue only
    private var resumeWanted = false
    private var resumeDeadline = Date.distantPast
    private var resumeAfterForeground = false
    private var stallHandled = false
    private var lowSpaceWarned = false
    private var noticeWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    // Used on the capture queue only.
    private var streamWantsFrames = false
    private var frameCount = 0
    private var framesSinceRate = 0
    private var lastRateTime = 0.0
    private var cameraDrops = 0
    private var lastPublishedZoom = 0.0

    init() {
        camera.delegate = self
        tracking.trainingStore = training
        recorder.onFailure = { [weak self] error in
            DispatchQueue.main.async {
                self?.recordingBroke(error)
            }
        }
        backupRecorder.onFailure = { [weak self] error in
            DispatchQueue.main.async {
                self?.backupText = "Backup stopped: \(error.localizedDescription)"
            }
        }
        mount.onStateChange = { [weak self] state in
            DispatchQueue.main.async {
                self?.mountState = state
                self?.pushTrackingConfig()
            }
        }
        mount.onLog = { [weak self] line in
            DispatchQueue.main.async {
                self?.addMountLog(line)
            }
        }
        streamer.onStateChange = { [weak self] state in
            DispatchQueue.main.async {
                self?.streamChanged(state)
            }
        }
        tracking.onResult = { [weak self] snapshot, command in
            self?.apply(snapshot, command)
        }
        remotePin = remote.pin
        remote.statusProvider = { [weak self] in
            return self?.remoteStatus() ?? RemoteStatus()
        }
        remote.onCommand = { [weak self] command, value in
            self?.remoteCommand(command, value)
        }
        remote.settingsProvider = { [weak self] in
            return self?.remoteSettingsJSON() ?? Data("{}".utf8)
        }
        remote.onSet = { [weak self] key, value in
            return self?.remoteSet(key, value) ?? "The app is closing."
        }
        remote.onClientSeen = { [weak self] in
            self?.remoteSeen()
        }
        remote.onStateChange = { [weak self] problem in
            self?.remoteProblem = problem
        }
        remote.onRoute = { [weak self] path, query, reply in
            return self?.remoteRoute(path, query, reply) ?? false
        }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.enteredBackground()
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.cameToForeground()
        })
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateHeat()
        })
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Start-up

    /// Called once when the main screen appears.
    func start() {
        guard !started else { return }
        started = true
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateHeat()
        if settings.remoteEnabled {
            remote.start()
        }
        reloadModels()
        AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
            guard allowed else {
                DispatchQueue.main.async {
                    self?.cameraProblem = "RugbyCam needs the camera. Allow it in Settings > RugbyCam, then open the app again."
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async {
                    self?.configureCamera()
                }
            }
        }
        if MountController.rememberedName != nil {
            mount.connect()
        }
    }

    private func configureCamera() {
        cameraProblem = nil
        let wanted = settings.quality
        let backup = settings.backupRecording
        cameraBackupWanted = backup
        camera.configure(quality: wanted, stabilise: settings.stabilisation, backup: backup) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let info):
                    self.cameraInfo = info
                    self.zoom = info.wideZoom
                    if let note = info.backupNote {
                        self.backupText = note
                        self.show(note)
                    } else if info.backupActive {
                        self.backupText = "Ready: \(info.backupWidth)x\(info.backupHeight) at \(info.backupFPS) fps with the 0.5x lens."
                    } else {
                        self.backupText = nil
                    }
                    if info.width != wanted.width || info.fps != wanted.fps {
                        let why = info.backupActive ? " With the backup on, the phone allows less." : ""
                        self.show("This camera does not offer \(wanted.label) here, so it is using \(info.width)x\(info.height) at \(info.fps) fps.\(why)")
                    }
                    self.pushTrackingConfig()
                    self.resumeCamera()
                case .failure(let error):
                    self.cameraProblem = error.localizedDescription
                }
            }
        }
    }

    func reloadModels() {
        ballModelStatus = "Loading"
        PictureFramer.reloadModel()
        importFramingFromPC()
        tracking.loadModels { [weak self] report in
            DispatchQueue.main.async {
                self?.ballModelStatus = report.ball
                self?.playerModelStatus = report.players
                self?.hasBallModel = report.hasBallModel
            }
        }
    }

    /// FramingLearned.json (from label_players.py on the PC), copied into Files > RugbyCam.
    private func importFramingFromPC() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let file = documents.appendingPathComponent("FramingLearned.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        objectWillChange.send()
        if let note = framing.importLearned(from: file) {
            let done = documents.appendingPathComponent("FramingLearned-imported.json")
            try? FileManager.default.removeItem(at: done)
            try? FileManager.default.moveItem(at: file, to: done)
            pushTrackingConfig()
            show(note)
        } else {
            show("FramingLearned.json could not be read.")
        }
    }

    // MARK: - Settings

    private func settingsChanged(from old: AppSettings) {
        if old.quality != settings.quality || old.stabilisation != settings.stabilisation
            || old.backupRecording != settings.backupRecording {
            if isRecording {
                show("The new video setting applies when this recording ends.")
            } else {
                configureCamera()
            }
        }
        if old.remoteEnabled != settings.remoteEnabled {
            if settings.remoteEnabled {
                remote.start()
            } else {
                remote.stop()
                remoteConnected = false
            }
        }
        pushTrackingConfig()
    }

    /// Hands the tracking its instructions. Call after anything it depends on changed.
    private func pushTrackingConfig() {
        let info = cameraInfo
        var config = TrackingConfig()
        config.follow = followEnabled
        config.mountReady = mountState.canMove
        config.autoZoom = autoZoomEnabled
        config.enabled = info.width > 0 && (followEnabled || autoZoomEnabled || settings.showOverlay)
        config.lensStepsOnly = settings.lensStepsOnly

        let multiplier = max(info.displayMultiplier, 0.01)
        let low = min(max(settings.autoZoomMinDisplay / multiplier, info.minZoom), info.maxZoom)
        let high = min(max(settings.autoZoomMaxDisplay / multiplier, low), info.maxZoom)
        config.zoomMin = low
        config.zoomMax = max(high, low)
        config.wideZoom = info.wideZoom
        config.lensStops = info.lensStops
            .map { $0.factor }
            .filter { $0 >= low - 0.001 && $0 <= high + 0.001 }

        config.minInterval = 1.0 / max(settings.detectionRate, 1.0)
        config.ballConfidence = settings.ballConfidence
        config.searchZoom = settings.searchZoom
        config.followSpeed = settings.followSpeed
        config.zoomTightness = settings.zoomTightness
        config.tiltEnabled = settings.tiltEnabled
        config.invertPan = settings.invertPan
        config.invertTilt = settings.invertTilt
        config.collectTraining = settings.saveHardFrames && isRecording
        config.situationsEnabled = settings.situationFraming
        config.learnedFraming = framing.learned
        config.displayMultiplier = info.displayMultiplier
        tracking.config = config
        if !config.enabled {
            snapshot = TrackingSnapshot()
        }
    }

    // MARK: - Tracking switches

    func setFollow(_ on: Bool) {
        followEnabled = on
        if on && !mountState.canMove {
            if mountState.isLinked {
                show("The mount is linked, but its move commands are not known yet, so it will not turn. Auto zoom still works.")
            } else {
                show("No mount is linked, so the camera will not turn. Auto zoom still works.")
            }
        }
        if !on {
            mount.stopMotion()
        }
        if !followEnabled && !autoZoomEnabled {
            tracking.reset()
        }
        pushTrackingConfig()
    }

    func setAutoZoom(_ on: Bool) {
        autoZoomResume?.cancel()
        autoZoomResume = nil
        autoZoomEnabled = on
        if !followEnabled && !autoZoomEnabled {
            tracking.reset()
        }
        pushTrackingConfig()
    }

    // MARK: - Zoom by hand

    /// Zoom chosen by the user. Touching the zoom switches auto zoom off.
    func userZoom(to factor: Double, glide: Bool) {
        autoZoomResume?.cancel()
        autoZoomResume = nil
        if autoZoomEnabled {
            autoZoomEnabled = false
            pushTrackingConfig()
        }
        let clamped = min(max(factor, cameraInfo.minZoom), cameraInfo.maxZoom)
        zoom = clamped
        camera.setZoom(clamped, duration: glide ? 0.3 : 0.0)
    }

    /// The zoom as a slider position 0...1 (each step of the slider is the same zoom ratio).
    var zoomSliderPosition: Double {
        let low = cameraInfo.minZoom
        let high = cameraInfo.maxZoom
        guard high > low, zoom > 0.0 else { return 0.0 }
        return min(max(log(zoom / low) / log(high / low), 0.0), 1.0)
    }

    func setZoomSliderPosition(_ position: Double) {
        let low = cameraInfo.minZoom
        let high = cameraInfo.maxZoom
        guard high > low else { return }
        userZoom(to: low * pow(high / low, min(max(position, 0.0), 1.0)), glide: false)
    }

    var zoomText: String {
        return String(format: "%.1fx", zoom * cameraInfo.displayMultiplier)
    }

    // MARK: - Framing shown by hand

    /// The person drew the frame they want on the live picture (0...1, any shape).
    /// The camera zooms to it, and the zoom learns from it. With auto zoom on,
    /// auto zoom pauses for a few seconds and then carries on, now framing more like this.
    func userFrame(_ drawn: NBox) {
        let size = Geo.clamp(max(drawn.w, drawn.h), 0.05, 1.0)
        let centre = drawn.center
        let chosen = NBox(x: Geo.clamp(centre.x - size / 2.0, 0.0, 1.0 - size),
                          y: Geo.clamp(centre.y - size / 2.0, 0.0, 1.0 - size), w: size, h: size)
        let snap = snapshot
        let situation = snap.situation == .lost ? PlaySituation.open : snap.situation
        let example = FramingExample(created: Date(), source: "match", pictureID: nil,
                                     situation: situation, detectedSituation: snap.situation,
                                     players: snap.players, ball: snap.ball, action: snap.actionBox,
                                     appFrame: snap.frame, chosenFrame: chosen, features: snap.features)
        let note = learnFraming(example)

        let wasAuto = autoZoomEnabled
        let target = min(max(zoom / size, cameraInfo.minZoom), cameraInfo.maxZoom)
        if wasAuto {
            autoZoomEnabled = false
            pushTrackingConfig()
        }
        zoom = target
        camera.setZoom(target, duration: 0.5)
        if wasAuto {
            autoZoomResume?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, !self.autoZoomEnabled else { return }
                self.autoZoomResume = nil
                self.autoZoomEnabled = true
                self.pushTrackingConfig()
            }
            autoZoomResume = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0, execute: work)
        }
        show("Zoomed to your frame (\(situation.label.lowercased())). \(note)")
    }

    /// Saves a framing example and hands what was learned to the tracking.
    @discardableResult
    func learnFraming(_ example: FramingExample) -> String {
        objectWillChange.send()
        let note = framing.add(example)
        pushTrackingConfig()
        return note
    }

    func resetLearnedFraming() {
        objectWillChange.send()
        framing.resetLearned()
        pushTrackingConfig()
    }

    // MARK: - Recording

    func toggleRecording() {
        resumeWanted = false
        resumeAfterForeground = false
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard cameraInfo.width > 0 else { return }
        if let free = RecordingStore.freeGigabytes() {
            let minutes = Int(max(free - AppModel.storageStopGigabytes, 0) / recordingGigabytesPerMinute)
            if minutes < 90 {
                show(String(format: "Storage for only about %ld minutes of video (%.0f GB free). A whole match needs about 90 minutes.", minutes, free))
            }
        }
        let url = RecordingStore.newFileURL()
        let queue = camera.captureQueue
        camera.recordingSettings(codec: settings.codec) { [weak self] video, audio in
            guard let self = self else { return }
            guard let video = video else {
                DispatchQueue.main.async {
                    self.show("The camera did not offer recording settings.")
                }
                return
            }
            queue.async {
                do {
                    try self.recorder.start(url: url, videoSettings: video, audioSettings: audio)
                    let backupStarted = self.startBackup(mainURL: url, audio: audio)
                    DispatchQueue.main.async {
                        self.backupURL = backupStarted
                        if self.cameraInfo.backupActive {
                            self.backupText = backupStarted != nil ? "Recording the wide backup" : "The backup could not start."
                        }
                        self.isRecording = true
                        self.stallHandled = false
                        self.lowSpaceWarned = false
                        self.recordingSeconds = 0
                        self.startClock()
                        self.pushTrackingConfig()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.show("Recording could not start: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    /// Starts the wide backup file next to the main one. Capture queue.
    private func startBackup(mainURL: URL, audio: [String: Any]?) -> URL? {
        let info = camera.info
        guard info.backupActive, info.backupWidth > 0 else { return nil }
        let name = mainURL.deletingPathExtension().lastPathComponent + "_wide.mov"
        let url = mainURL.deletingLastPathComponent().appendingPathComponent(name)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: info.backupWidth,
            AVVideoHeightKey: info.backupHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 10_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30
            ] as [String: Any]
        ]
        camera.setBackupEnabled(true)
        do {
            try backupRecorder.start(url: url, videoSettings: settings, audioSettings: audio)
            return url
        } catch {
            return nil
        }
    }

    /// Stops only the backup (for example because the phone is hot). Main thread.
    private func stopBackup(reason: String) {
        camera.setBackupEnabled(false)
        camera.captureQueue.async {
            guard self.backupRecorder.isActive else { return }
            self.backupRecorder.stop { result in
                DispatchQueue.main.async {
                    self.backupText = reason
                    if case .success(let url) = result {
                        self.keep(url, quiet: true)
                    }
                }
            }
        }
    }

    private func stopRecording() {
        camera.captureQueue.async {
            if self.backupRecorder.isActive {
                self.backupRecorder.stop { result in
                    DispatchQueue.main.async {
                        if case .success(let url) = result {
                            self.keep(url, quiet: true)
                        }
                        if self.cameraInfo.backupActive {
                            self.backupText = "Backup saved too (its name ends in _wide)."
                        }
                    }
                }
            }
            self.recorder.stop { result in
                DispatchQueue.main.async {
                    self.recordingEnded()
                    switch result {
                    case .success(let url):
                        self.keep(url)
                    case .failure(let error):
                        self.show("The recording was not saved: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func recordingBroke(_ error: Error) {
        camera.captureQueue.async {
            if self.backupRecorder.isActive {
                self.backupRecorder.stop { _ in }
            }
        }
        recordingEnded()
        show("Recording stopped: \(error.localizedDescription). The part recorded so far is in the Files app under RugbyCam > Recordings.")
    }

    private func recordingEnded() {
        isRecording = false
        backupURL = nil
        pauseCameraIfIdle()
        pushTrackingConfig()
        clock?.invalidate()
        clock = nil
        // A video setting changed during the recording: apply it now.
        if cameraInfo.width != settings.quality.width || cameraInfo.fps != settings.quality.fps
            || cameraBackupWanted != settings.backupRecording {
            configureCamera()
        }
    }

    private func keep(_ url: URL, quiet: Bool = false) {
        guard settings.saveToPhotos else {
            if !quiet {
                show("Saved in the Files app under RugbyCam > Recordings.")
            }
            return
        }
        RecordingStore.moveToPhotos(url) { [weak self] success, problem in
            DispatchQueue.main.async {
                if success {
                    if !quiet {
                        self?.show("Saved to Photos.")
                    }
                } else {
                    self?.show(problem ?? "Could not save to Photos. The video is in the Files app under RugbyCam > Recordings.")
                }
            }
        }
    }

    private func startClock() {
        clock?.invalidate()
        clock = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.clockTick()
        }
    }

    private func clockTick() {
        recordingSeconds += 1
        if recordingSeconds % 2 == 0 {
            checkFramesArrive()
        }
        if recordingSeconds % 30 == 0 {
            checkStorage()
        }
    }

    // MARK: - Carrying on after an interruption

    /// While recording, pictures must keep coming. If they stop for a few seconds
    /// (the camera was taken away or crashed), close the file and restart the camera.
    private func checkFramesArrive() {
        camera.captureQueue.async {
            let gap = ProcessInfo.processInfo.systemUptime - self.lastFrameUptime
            guard gap > 4.0 else { return }
            DispatchQueue.main.async {
                self.cameraStalled()
            }
        }
    }

    private func cameraStalled() {
        guard isRecording, !stallHandled else { return }
        stallHandled = true
        if settings.autoResume {
            show("The camera stopped sending pictures. The recording so far is saved. Restarting the camera; recording carries on in a new file.")
            armResume()
        } else {
            show("The camera stopped sending pictures. The recording so far is saved. Restarting the camera.")
        }
        stopRecording()
        camera.restart()
    }

    /// Starts a new recording with the next picture the camera sends.
    private func armResume() {
        guard settings.autoResume else { return }
        resumeWanted = true
        resumeDeadline = Date().addingTimeInterval(120)
        camera.captureQueue.async {
            self.resumeWhenFramesReturn = true
        }
    }

    private func resumeRecordingIfWanted() {
        guard resumeWanted, settings.autoResume else { return }
        guard Date() < resumeDeadline else {
            resumeWanted = false
            show("Recording could not carry on by itself. Tap the record button to start again.")
            return
        }
        if isRecording {
            // The old file is still being closed: try again with a later picture.
            camera.captureQueue.asyncAfter(deadline: .now() + 0.5) {
                self.resumeWhenFramesReturn = true
            }
            return
        }
        resumeWanted = false
        startRecording()
        show("Recording again (in a new file).")
    }

    // MARK: - Storage

    /// Below this much free storage a recording is closed, so the file is never cut off.
    static let storageStopGigabytes = 1.5

    /// Roughly how much storage one minute of recording takes.
    private var recordingGigabytesPerMinute: Double {
        let pixels = Double(max(cameraInfo.width, 1920) * max(cameraInfo.height, 1080))
        let rate = Double(max(cameraInfo.fps, 30))
        var perMinute = 0.4 * pixels * rate / (3840.0 * 2160.0 * 60.0)
        if settings.codec == .h264 {
            perMinute *= 1.5
        }
        if cameraInfo.backupActive && settings.backupRecording {
            perMinute += 0.075
        }
        return max(perMinute, 0.05)
    }

    private func checkStorage() {
        guard isRecording, let free = RecordingStore.freeGigabytes() else { return }
        if free < AppModel.storageStopGigabytes {
            resumeWanted = false
            show("The phone's storage is almost full, so the recording was stopped and saved.")
            stopRecording()
        } else if free < 4.0 && backupURL != nil {
            backupURL = nil
            stopBackup(reason: "Backup stopped because the storage is almost full. The part so far is saved.")
            show("Storage is running low, so the wide backup was stopped. The main recording continues.")
        } else if !lowSpaceWarned {
            let minutes = Int((free - AppModel.storageStopGigabytes) / recordingGigabytesPerMinute)
            if minutes < 15 {
                lowSpaceWarned = true
                show("Storage left for about \(minutes) more minutes of video.")
            }
        }
    }

    var recordingTimeText: String {
        let hours = recordingSeconds / 3600
        let minutes = (recordingSeconds % 3600) / 60
        let seconds = recordingSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    // MARK: - Streaming

    var streamingAvailable: Bool {
        return streamer.isAvailable
    }

    func toggleStream() {
        if streamState != .off {
            streamer.stop()
            return
        }
        guard streamer.isAvailable else {
            show("This build has no streaming library. Build the RugbyCam project instead of RugbyCam-Lite.")
            return
        }
        let address = settings.streamURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = address.lowercased()
        guard lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://") else {
            show("The stream address must start with rtmp:// or rtmps://. Set it in Settings.")
            return
        }
        let key = streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            show("Enter the stream key in Settings first.")
            return
        }
        guard cameraInfo.width > 0 else { return }

        // Never stream bigger or faster than the camera delivers.
        var width = settings.streamResolution.width
        var height = settings.streamResolution.height
        if width > cameraInfo.width {
            width = cameraInfo.width
            height = cameraInfo.height
        }
        let cameraRate = Double(max(cameraInfo.fps, 1))
        let streamRate = Double(max(settings.streamFPS, 1))
        let keepEvery = max(1, Int((cameraRate / streamRate).rounded()))
        let config = StreamConfig(url: address,
                                  key: key,
                                  width: width,
                                  height: height,
                                  keepEveryNthFrame: keepEvery,
                                  frameRate: cameraRate / Double(keepEvery),
                                  videoBitrate: Int(settings.streamBitrateMbps * 1_000_000.0),
                                  audioBitrate: settings.streamAudioKbps * 1000)
        streamer.start(config)
    }

    private func streamChanged(_ state: StreamState) {
        streamState = state
        let wantsFrames = state.wantsFrames
        camera.captureQueue.async {
            self.streamWantsFrames = wantsFrames
        }
        if case .failed(let reason) = state {
            show("Stream failed: \(reason)")
        }
        if !state.wantsFrames {
            pauseCameraIfIdle()
        }
    }

    // MARK: - Camera while the settings are open

    /// The settings cover the camera picture, so the camera is switched off to
    /// save the battery, unless it is recording or streaming.
    func settingsOpened() {
        settingsOpen = true
        pauseCameraIfIdle()
    }

    func settingsClosed() {
        settingsOpen = false
        resumeCamera()
    }

    private var cameraIdle: Bool {
        return !isRecording && !streamState.wantsFrames
    }

    private func pauseCameraIfIdle() {
        guard settingsOpen, cameraIdle else { return }
        camera.stop()
        mount.stopMotion()
    }

    private func resumeCamera() {
        guard cameraInfo.width > 0 else { return }
        if settingsOpen && cameraIdle {
            return
        }
        camera.start()
    }

    // MARK: - Scoreboard

    private func refreshScoreOverlay() {
        scoreOverlay.update(score: score, clock: recordingTimeText,
                            width: cameraInfo.width, height: cameraInfo.height)
    }

    private func refreshWatermark() {
        watermarkOverlay.update(text: settings.watermarkText, enabled: settings.watermarkEnabled,
                                width: cameraInfo.width, height: cameraInfo.height)
    }

    func addPoints(home: Bool, _ points: Int) {
        if home {
            score.homeScore = max(0, score.homeScore + points)
        } else {
            score.awayScore = max(0, score.awayScore + points)
        }
    }

    func resetScore() {
        score.homeScore = 0
        score.awayScore = 0
        score.period = 1
    }

    // MARK: - Arrows (manual mount control)

    /// Turns the mount while called repeatedly (every 0.1-0.15 s). Wins over the tracking.
    /// pan: -1 left, +1 right. tilt: -1 up, +1 down.
    func manualMove(pan: Double, tilt: Double) {
        let speed = min(max(settings.manualSpeed, 0.05), 1.0)
        let panRate = (settings.invertPan ? -pan : pan) * speed
        let tiltRate = (settings.invertTilt ? -tilt : tilt) * speed
        mount.setManual(pan: panRate, tilt: tiltRate, hold: 0.35)
    }

    func manualStop() {
        mount.setManual(pan: 0, tilt: 0, hold: 0)
    }

    // MARK: - iPad remote

    var remoteAddresses: [String] {
        return RemoteServer.addresses()
    }

    func newRemotePin() {
        remote.newPin()
        remotePin = remote.pin
    }

    private func remoteSeen() {
        if !remoteConnected {
            remoteConnected = true
        }
        remoteSeenWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.remoteConnected = false
        }
        remoteSeenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func remoteCommand(_ command: String, _ value: Double?) {
        switch command {
        case "record":
            toggleRecording()
        case "follow":
            setFollow((value ?? 1.0) > 0.5)
        case "autozoom":
            setAutoZoom((value ?? 1.0) > 0.5)
        case "stream":
            toggleStream()
        case "zoom":
            if let position = value {
                setZoomSliderPosition(position)
            }
        case "zoomstep":
            if let factor = value, factor > 0.1, factor < 10.0 {
                userZoom(to: zoom * factor, glide: true)
            }
        case "mountConnect":
            connectMount()
        case "mountDisconnect":
            disconnectMount()
        case "reloadModels":
            reloadModels()
        case "pan":
            manualMove(pan: (value ?? 0) > 0 ? 1 : -1, tilt: 0)
        case "tilt":
            manualMove(pan: 0, tilt: (value ?? 0) > 0 ? 1 : -1)
        case "moveStop":
            manualStop()
        case "scoreHome":
            addPoints(home: true, Int((value ?? 0).rounded()))
        case "scoreAway":
            addPoints(home: false, Int((value ?? 0).rounded()))
        case "scoreReset":
            resetScore()
        case "scoreShow":
            score.showInVideo = (value ?? 0) > 0.5
        case "period":
            score.period = (value ?? 1) > 1.5 ? 2 : 1
        default:
            break
        }
    }

    // Settings the iPad may change, with the same limits as the sliders on the iPhone.
    private static let remoteBools: Set<String> = [
        "saveToPhotos", "stabilisation", "showOverlay", "lensStepsOnly", "tiltEnabled",
        "invertPan", "invertTilt", "saveHardFrames", "askFraming", "situationFraming", "backupRecording"
    ]
    private static let remoteNumbers: [String: ClosedRange<Double>] = [
        "autoZoomMinDisplay": 0.5...4.0, "autoZoomMaxDisplay": 1.0...15.0,
        "zoomTightness": 0.35...0.80, "followSpeed": 0.3...3.0, "detectionRate": 4.0...30.0,
        "ballConfidence": 0.05...0.60, "searchZoom": 1.0...4.0, "importEvery": 0.5...5.0,
        "streamBitrateMbps": 2.0...40.0, "manualSpeed": 0.1...1.0
    ]
    private static let remoteInts: [String: ClosedRange<Int>] = [
        "importKeep": 20...200, "streamFPS": 30...60
    ]
    private static let remoteTexts: Set<String> = ["quality", "codec", "streamResolution", "streamURL"]

    private func remoteSettingsJSON() -> Data {
        guard let data = try? JSONEncoder().encode(settings),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return Data("{}".utf8)
        }
        dict["_recording"] = isRecording
        dict["_mount"] = mountState.label
        dict["_mountIdle"] = mountState == .idle
        dict["_ballModel"] = ballModelStatus
        dict["_device"] = cameraInfo.deviceName
        dict["_backup"] = backupText ?? (settings.backupRecording ? "Starting" : "Off")
        dict["_learned"] = framing.summary.joined(separator: "\n")
        return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
    }

    /// Changes one setting from the iPad. Returns a problem, or nil when it worked.
    private func remoteSet(_ key: String, _ raw: String) -> String? {
        if key == "homeName" {
            score.home = ScoreState.cleanName(raw, fallback: "Home")
            return nil
        }
        if key == "awayName" {
            score.away = ScoreState.cleanName(raw, fallback: "Away")
            return nil
        }
        if isRecording && (key == "quality" || key == "stabilisation" || key == "backupRecording") {
            return "Stop the recording first to change this."
        }
        guard let data = try? JSONEncoder().encode(settings),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "The settings could not be read."
        }
        if AppModel.remoteBools.contains(key) {
            dict[key] = raw == "1" || raw == "true"
        } else if let range = AppModel.remoteNumbers[key] {
            guard let number = Double(raw), number.isFinite else { return "Not a number." }
            dict[key] = min(max(number, range.lowerBound), range.upperBound)
        } else if let range = AppModel.remoteInts[key] {
            guard let number = Double(raw), number.isFinite else { return "Not a number." }
            dict[key] = min(max(Int(number.rounded()), range.lowerBound), range.upperBound)
        } else if AppModel.remoteTexts.contains(key) {
            dict[key] = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return "This setting can only be changed on the iPhone."
        }
        guard let newData = try? JSONSerialization.data(withJSONObject: dict),
              let changed = try? JSONDecoder().decode(AppSettings.self, from: newData) else {
            return "That value is not allowed."
        }
        if changed != settings {
            settings = changed
        }
        return nil
    }

    private func remoteStatus() -> RemoteStatus {
        var status = RemoteStatus()
        status.recording = isRecording
        status.recordingTime = recordingTimeText
        status.follow = followEnabled
        status.autoZoom = autoZoomEnabled
        status.zoomText = zoomText
        status.zoomPosition = zoomSliderPosition
        status.streamAvailable = streamer.isAvailable
        status.streamOn = streamState.wantsFrames
        status.streamText = streamState.label
        let device = UIDevice.current
        if device.batteryLevel >= 0 {
            status.battery = Int((device.batteryLevel * 100.0).rounded())
        }
        status.charging = device.batteryState == .charging || device.batteryState == .full
        status.hot = isHot
        status.freeSpace = freeSpaceText
        if cameraInfo.width > 0 {
            status.camera = "\(cameraInfo.width)x\(cameraInfo.height) · \(captureFPS) fps"
            if droppedFrames > 0 {
                status.camera += " · \(droppedFrames) dropped"
            }
        }
        status.cameraPaused = settingsOpen && !isRecording && !streamState.wantsFrames
        status.tracking = trackingText
        status.mount = mountState.label
        status.notice = notice
        if let ball = snapshot.ball {
            status.ball = [ball.x, ball.y, ball.w, ball.h]
        }
        status.ballConfirmed = snapshot.ballConfirmed
        status.players = snapshot.players.map { [$0.x, $0.y, $0.w, $0.h] }
        status.mountReady = mountState.canMove
        status.home = score.home
        status.away = score.away
        status.homeScore = score.homeScore
        status.awayScore = score.awayScore
        status.period = score.period
        status.scoreInVideo = score.showInVideo
        status.situation = snapshot.situation.label
        status.situationKey = snapshot.situation.rawValue
        if let frame = snapshot.frame {
            status.appFrame = [frame.x, frame.y, frame.w, frame.h]
        }
        status.backup = backupText ?? ""
        status.trainingPending = training.pendingCount
        return status
    }

    // MARK: - iPad: framing and training pictures

    /// Requests the plain status routes do not cover. Main thread.
    /// Returns false for unknown paths.
    private func remoteRoute(_ path: String, _ query: [String: String],
                             _ reply: @escaping (String, String, Data) -> Void) -> Bool {
        func json(_ object: [String: Any]) {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
            reply("200 OK", "application/json", data)
        }
        func box(_ prefix: String) -> NBox? {
            guard let x = query[prefix + "x"].flatMap(Double.init), let y = query[prefix + "y"].flatMap(Double.init),
                  let w = query[prefix + "w"].flatMap(Double.init), let h = query[prefix + "h"].flatMap(Double.init),
                  x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0.0, h > 0.0 else {
                return nil
            }
            return NBox(x: Geo.clamp(x, 0, 1), y: Geo.clamp(y, 0, 1), w: Geo.clamp(w, 0.001, 1), h: Geo.clamp(h, 0.001, 1))
        }
        func knownPicture() -> String? {
            guard let id = query["id"], training.items.contains(where: { $0.id == id }) else { return nil }
            return id
        }

        switch path {
        case "/frame":
            guard let drawn = box("") else {
                json(["error": "No frame was sent."])
                return true
            }
            userFrame(drawn)
            json(["ok": true, "note": notice ?? ""])
        case "/train/next":
            json(remoteTrainingNext(after: query["after"]))
        case "/train/image":
            guard let id = knownPicture() else {
                reply("404 Not Found", "text/plain", Data("This picture is gone.".utf8))
                return true
            }
            let url = training.imageURL(for: id)
            DispatchQueue.global(qos: .userInitiated).async {
                if let image = TrainingStore.loadImage(at: url, maxPixels: 2400),
                   let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.85) {
                    reply("200 OK", "image/jpeg", data)
                } else {
                    reply("404 Not Found", "text/plain", Data("This picture could not be read.".utf8))
                }
            }
        case "/train/answer":
            guard let id = knownPicture() else {
                var next = remoteTrainingNext(after: nil)
                next["error"] = "This picture was already answered or deleted."
                json(next)
                return true
            }
            switch query["a"] ?? "" {
            case "ball":
                guard let ball = box("") else {
                    json(["error": "No ball box was sent."])
                    return true
                }
                training.setLabel(.ball(ball), for: id)
            case "noball":
                training.setLabel(.noBall, for: id)
            case "discard":
                training.discard(id)
            default:
                json(["error": "Unknown answer."])
                return true
            }
            json(remoteTrainingNext(after: id))
        case "/train/framing":
            guard let id = knownPicture() else {
                json(["error": "This picture is gone."])
                return true
            }
            let ball = box("b")
            PictureFramer.analyze(imageURL: training.imageURL(for: id), ball: ball,
                                  tightness: settings.zoomTightness, learned: framing.learned) { [weak self] result in
                guard let self = self else { return }
                self.remoteFramingCache = (id, ball, result)
                json(AppModel.framingJSON(result))
            }
        case "/train/situation":
            guard let cache = remoteFramingCache, cache.id == query["id"],
                  let situation = PlaySituation(rawValue: query["sit"] ?? "") else {
                json(["error": "Ask for the framing first."])
                return true
            }
            let result = PictureFramer.frame(players: cache.result.players, ball: cache.ball, situation: situation,
                                             tightness: settings.zoomTightness, learned: framing.learned)
            remoteFramingCache = (cache.id, cache.ball, result)
            json(AppModel.framingJSON(result))
        case "/train/saveframe":
            guard let chosen = box("") else {
                json(["error": "No frame was sent."])
                return true
            }
            let situation = PlaySituation(rawValue: query["sit"] ?? "") ?? .open
            var result = PictureFraming()
            var ball: NBox?
            if let cache = remoteFramingCache, cache.id == query["id"] {
                ball = cache.ball
                result = PictureFramer.frame(players: cache.result.players, ball: cache.ball, situation: situation,
                                             tightness: settings.zoomTightness, learned: framing.learned)
            }
            let example = FramingExample(created: Date(), source: "picture", pictureID: query["id"],
                                         situation: situation,
                                         detectedSituation: FramingMath.stillSituation(result.players),
                                         players: result.players, ball: ball, action: result.action,
                                         appFrame: result.appFrame, chosenFrame: chosen, features: result.features)
            json(["note": learnFraming(example)])
        default:
            return false
        }
        return true
    }

    private func remoteTrainingNext(after: String?) -> [String: Any] {
        let pending = training.pending
        var item = pending.first
        if let after = after, let index = pending.firstIndex(where: { $0.id == after }) {
            item = index + 1 < pending.count ? pending[index + 1] : pending.first(where: { $0.id != after })
        }
        var answer: [String: Any] = [
            "pending": pending.count,
            "checked": training.checked.count,
            "askFraming": settings.askFraming
        ]
        if let next = item {
            answer["id"] = next.id
            answer["confidence"] = next.guessConfidence
            if let guess = next.guess {
                answer["guess"] = [guess.x, guess.y, guess.w, guess.h]
            }
        }
        return answer
    }

    private static func framingJSON(_ result: PictureFraming) -> [String: Any] {
        var answer: [String: Any] = [
            "players": result.players.map { [$0.x, $0.y, $0.w, $0.h] },
            "situation": result.situation.rawValue
        ]
        if let frame = result.appFrame {
            answer["appFrame"] = [frame.x, frame.y, frame.w, frame.h]
        }
        return answer
    }

    // MARK: - Mount

    func connectMount() {
        mount.connect()
    }

    func disconnectMount() {
        mount.disconnect()
    }

    func forgetMount() {
        mount.forget()
        show("The mount was forgotten. The next search links to the nearest XbotGo mount.")
    }

    private func addMountLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        mountLog.append("\(formatter.string(from: Date()))  \(line)")
        if mountLog.count > 200 {
            mountLog.removeFirst(mountLog.count - 200)
        }
    }

    // MARK: - Frames (capture queue)

    func cameraEngine(_ engine: CameraEngine, didOutputVideo sampleBuffer: CMSampleBuffer) {
        lastFrameUptime = ProcessInfo.processInfo.systemUptime
        if resumeWhenFramesReturn {
            resumeWhenFramesReturn = false
            DispatchQueue.main.async {
                self.resumeRecordingIfWanted()
            }
        }
        // The scoreboard and the watermark go into the frame first, so the recording and the stream both show them.
        if let frame = CMSampleBufferGetImageBuffer(sampleBuffer) {
            scoreOverlay.draw(on: frame)
            watermarkOverlay.draw(on: frame)
        }
        recorder.appendVideo(sampleBuffer)
        if streamWantsFrames {
            streamer.appendVideo(sampleBuffer)
        }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let zoomNow = engine.currentZoom
        if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            tracking.offer(pixelBuffer, time: time, zoom: zoomNow, captureQueue: engine.captureQueue)
            remote.offerFrame(pixelBuffer)
        }

        frameCount += 1
        framesSinceRate += 1
        if frameCount % 6 == 0 && abs(zoomNow - lastPublishedZoom) > 0.004 * zoomNow {
            lastPublishedZoom = zoomNow
            DispatchQueue.main.async {
                self.zoom = zoomNow
            }
        }
        if lastRateTime <= 0.0 {
            lastRateTime = time
            framesSinceRate = 0
        } else if time - lastRateTime >= 1.0 {
            let rate = Int((Double(framesSinceRate) / (time - lastRateTime)).rounded())
            let dropped = cameraDrops + recorder.droppedFrames
            lastRateTime = time
            framesSinceRate = 0
            DispatchQueue.main.async {
                self.captureFPS = rate
                self.droppedFrames = dropped
            }
        }
    }

    func cameraEngine(_ engine: CameraEngine, didOutputBackupVideo sampleBuffer: CMSampleBuffer) {
        backupRecorder.appendVideo(sampleBuffer)
    }

    func cameraEngine(_ engine: CameraEngine, didOutputAudio sampleBuffer: CMSampleBuffer) {
        recorder.appendAudio(sampleBuffer)
        backupRecorder.appendAudio(sampleBuffer)
        if streamWantsFrames {
            streamer.appendAudio(sampleBuffer)
        }
    }

    func cameraEngineDidDropVideoFrame(_ engine: CameraEngine) {
        cameraDrops += 1
    }

    // MARK: - Tracking results (tracking queue)

    private func apply(_ snapshot: TrackingSnapshot, _ command: TrackingCommand) {
        if let target = command.zoomTarget {
            camera.setZoom(target, duration: command.zoomDuration)
        }
        mount.setVelocity(pan: command.panRate, tilt: command.tiltRate)
        DispatchQueue.main.async {
            self.snapshot = snapshot
        }
    }

    // MARK: - Odds and ends

    private func enteredBackground() {
        // iOS stops the camera when the app is not on screen, so close the file properly.
        if isRecording {
            resumeAfterForeground = settings.autoResume
            stopRecording()
        }
        mount.stopMotion()
    }

    private func cameToForeground() {
        resumeCamera()
        if resumeAfterForeground {
            resumeAfterForeground = false
            armResume()
            show("Welcome back. Recording carries on in a new file as soon as the camera is running.")
        }
    }

    private func updateHeat() {
        let state = ProcessInfo.processInfo.thermalState
        isHot = state == .serious || state == .critical
        // The backup is the first thing to go, so the main recording keeps running.
        if isHot && isRecording && backupURL != nil {
            backupURL = nil
            stopBackup(reason: "Backup stopped because the phone got hot. The part so far is saved.")
            show("The phone is hot, so the wide backup was stopped. The main recording continues.")
        }
    }

    /// Shows a short message at the bottom of the screen for a few seconds.
    func show(_ text: String) {
        notice = text
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.notice = nil
        }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0, execute: work)
    }

    var freeSpaceText: String {
        guard let free = RecordingStore.freeGigabytes() else { return "" }
        return String(format: "%.0f GB free", free)
    }

    /// One line that says what the tracking is doing.
    var trackingText: String {
        if !(followEnabled || autoZoomEnabled || settings.showOverlay) {
            return "Tracking off"
        }
        if let problem = snapshot.problem {
            return problem
        }
        var parts: [String] = []
        switch snapshot.state {
        case .ball: parts.append("Following the ball")
        case .ballHeld: parts.append("Ball hidden, holding")
        case .players: parts.append(hasBallModel ? "Following the players" : "Following the players (no ball model)")
        case .searching: parts.append("Nothing in view")
        }
        if settings.situationFraming && snapshot.situation != .lost && snapshot.situation != .open {
            parts.append(snapshot.situation.label)
        }
        if snapshot.looksPerSecond > 0.0 {
            parts.append(String(format: "%.0f ms, %.0f looks/s", snapshot.lookMilliseconds, snapshot.looksPerSecond))
        }
        return parts.joined(separator: " · ")
    }
}
