import AVFoundation
import AppKit
import Foundation

/// Records audio/video during a lock overlay session.
/// On success the temporary file is deleted; on failure it is moved to the storage directory.
/// At most `FGConstants.unlockAttemptMaxRetainedCount` files are kept (oldest pruned first).
final class AttemptRecorder: NSObject, ObservableObject {
    static let shared = AttemptRecorder()

    // MARK: - Published state (for Settings UI)

    @Published private(set) var microphoneAuthorizationStatus: AVAuthorizationStatus =
        AVCaptureDevice.authorizationStatus(for: .audio)

    // MARK: - Private state

    private var captureSession: AVCaptureSession?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var videoDataOutput: AVCaptureVideoDataOutput?
    private var audioDataOutput: AVCaptureAudioDataOutput?
    private var tempURL: URL?
    private var isRecording = false
    private var sessionStarted = false
    private var pendingAppName: String = ""
    private var pendingVideoSampleBuffer: CMSampleBuffer?

    private let recordingQueue = DispatchQueue(label: "com.facegate.attemptrecorder", qos: .userInitiated)

    private override init() {
        super.init()
    }

    // MARK: - Public API

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: FGConstants.recordUnlockAttemptsEnabledKey)
    }

    /// Start recording for a new attempt session.
    func startAttempt(appName: String, bundleIdentifier: String) {
        guard isEnabled else { return }
        pendingAppName = appName
        recordingQueue.async { [weak self] in
            self?.beginRecording(appName: appName)
        }
    }

    /// Finish the current attempt session.
    /// - Parameter result: `.success` deletes the temp file; `.failed` persists it.
    func finishAttempt(result: AttemptResult) {
        recordingQueue.async { [weak self] in
            self?.stopRecording(result: result)
        }
    }

    /// Delete all saved attempt files in the resolved storage directory.
    func clearSavedAttempts() {
        let dir = resolveOutputDirectory()
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in contents where url.pathExtension.lowercased() == "mov" {
            try? fm.removeItem(at: url)
        }
    }

    /// Resolve the directory where failed recordings are saved.
    /// Falls back to the default directory if the custom one is missing or unwritable.
    func resolveOutputDirectory() -> URL {
        let fm = FileManager.default
        var stale = false
        if let bookmark = UserDefaults.standard.data(forKey: FGConstants.unlockAttemptStorageDirectoryKey),
           let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
           !stale,
           fm.isWritableFile(atPath: url.path) {
            return url
        }
        let defaultDir = FGConstants.defaultAttemptStorageDirectory
        try? fm.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        return defaultDir
    }

    /// Request microphone permission. Should be called when the feature is first enabled.
    func requestMicrophonePermission(completion: ((Bool) -> Void)? = nil) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            DispatchQueue.main.async { [weak self] in
                self?.microphoneAuthorizationStatus = .authorized
                completion?(true)
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.microphoneAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                    completion?(granted)
                }
            }
        default:
            DispatchQueue.main.async { [weak self] in
                self?.microphoneAuthorizationStatus = status
                completion?(false)
            }
        }
    }

    /// Open System Settings → Privacy & Security → Microphone.
    static func openMicrophoneSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - AttemptResult

    enum AttemptResult {
        case success
        case failed(reason: String)
    }

    // MARK: - Private recording logic

    private func beginRecording(appName: String) {
        guard !isRecording else { return }

        let outputURL = makeTempURL()
        tempURL = outputURL

        guard let writer = try? AVAssetWriter(url: outputURL, fileType: .mov) else { return }
        writer.shouldOptimizeForNetworkUse = true

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 1280,
            AVVideoHeightKey: 720,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        if writer.canAdd(vInput) { writer.add(vInput) }
        videoInput = vInput

        let hasMic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if hasMic {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64000
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if writer.canAdd(aInput) { writer.add(aInput) }
            audioInput = aInput
        }

        assetWriter = writer

        guard setupCaptureSession(withAudio: hasMic) else {
            reset()
            return
        }

        writer.startWriting()
        captureSession?.startRunning()
        isRecording = true
        sessionStarted = false
    }

    private func stopRecording(result: AttemptResult) {
        guard isRecording, let writer = assetWriter else { return }
        isRecording = false

        captureSession?.stopRunning()
        teardownCaptureSession()

        videoInput?.markAsFinished()
        audioInput?.markAsFinished()

        let appName = pendingAppName
        writer.finishWriting { [weak self] in
            guard let self = self else { return }
            switch result {
            case .success:
                if let url = self.tempURL { try? FileManager.default.removeItem(at: url) }
            case .failed:
                self.persistRecording(appName: appName)
            }
            self.reset()
        }
    }

    private func persistRecording(appName: String) {
        guard let tempURL = tempURL else { return }
        let dir = resolveOutputDirectory()
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let destURL = dir.appendingPathComponent(makeFileName(appName: appName))
        try? fm.moveItem(at: tempURL, to: destURL)

        pruneOldRecordings(in: dir)
    }

    private func pruneOldRecordings(in directory: URL) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey],
            options: .skipsHiddenFiles
        ) else { return }

        let movFiles = contents
            .filter { $0.pathExtension.lowercased() == "mov" }
            .sorted {
                let d0 = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let d1 = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return d0 < d1
            }

        let excess = movFiles.count - FGConstants.unlockAttemptMaxRetainedCount
        guard excess > 0 else { return }
        for url in movFiles.prefix(excess) {
            try? fm.removeItem(at: url)
        }
    }

    private func reset() {
        captureSession = nil
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        videoDataOutput = nil
        audioDataOutput = nil
        tempURL = nil
        sessionStarted = false
        pendingVideoSampleBuffer = nil
    }

    // MARK: - Capture session setup

    private func setupCaptureSession(withAudio: Bool) -> Bool {
        let session = AVCaptureSession()
        session.beginConfiguration()

        if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        }

        let videoDeviceTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        let videoDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: videoDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )

        let selectedCameraID = UserDefaults.standard.string(forKey: "selectedCameraID")
        let camera = videoDiscovery.devices.first(where: { $0.uniqueID == selectedCameraID })
            ?? videoDiscovery.devices.first(where: { $0.deviceType == .external })
            ?? videoDiscovery.devices.first

        guard let camera = camera,
              let cameraInput = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(cameraInput) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(cameraInput)

        let vOut = AVCaptureVideoDataOutput()
        vOut.setSampleBufferDelegate(self, queue: recordingQueue)
        vOut.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(vOut) { session.addOutput(vOut) }
        videoDataOutput = vOut

        if withAudio,
           let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
            let aOut = AVCaptureAudioDataOutput()
            aOut.setSampleBufferDelegate(self, queue: recordingQueue)
            if session.canAddOutput(aOut) { session.addOutput(aOut) }
            audioDataOutput = aOut
        }

        session.commitConfiguration()
        captureSession = session
        return true
    }

    private func teardownCaptureSession() {
        captureSession = nil
        videoDataOutput = nil
        audioDataOutput = nil
    }

    // MARK: - Helpers

    private func makeTempURL() -> URL {
        let tmp = FileManager.default.temporaryDirectory
        return tmp.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
    }

    private func makeFileName(appName: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let dateStr = formatter.string(from: Date())
        let safeName = appName.replacingOccurrences(of: "/", with: "-")
        return "\(dateStr) - \(safeName).mov"
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate

extension AttemptRecorder: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard isRecording, let writer = assetWriter else { return }

        if output is AVCaptureVideoDataOutput {
            handleVideoSample(sampleBuffer, writer: writer)
        } else if output is AVCaptureAudioDataOutput {
            guard sessionStarted, let aInput = audioInput, aInput.isReadyForMoreMediaData else { return }
            _ = aInput.append(sampleBuffer)
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer, writer: AVAssetWriter) {
        guard let vInput = videoInput else { return }

        if !sessionStarted {
            if let firstSample = pendingVideoSampleBuffer {
                let firstPTS = CMSampleBufferGetPresentationTimeStamp(firstSample)
                let currentPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let invalidFirstSample =
                    !firstPTS.isValid ||
                    firstPTS <= .zero ||
                    !currentPTS.isValid ||
                    currentPTS <= firstPTS ||
                    abs(CMTimeGetSeconds(currentPTS - firstPTS)) > 1.0

                writer.startSession(atSourceTime: invalidFirstSample ? currentPTS : firstPTS)
                sessionStarted = true

                if !invalidFirstSample, vInput.isReadyForMoreMediaData {
                    _ = vInput.append(firstSample)
                }
                pendingVideoSampleBuffer = nil
            } else {
                pendingVideoSampleBuffer = sampleBuffer
                return
            }
        }

        guard vInput.isReadyForMoreMediaData else { return }
        _ = vInput.append(sampleBuffer)
    }
}
