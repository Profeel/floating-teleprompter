import Cocoa
import WebKit
import Speech
import AVFoundation
import CoreAudio
import AudioToolbox
import CoreMedia
import UniformTypeIdentifiers

struct VideoResolutionOption {
    let key: String
    let width: Int
    let height: Int
    let label: String
    let shortLabel: String
    let tag: String
    let fpsOptions: [Int]
    let supportsSystemEffects: Bool
}

class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

class CameraPreviewView: NSView {
    let previewLayer = AVCaptureVideoPreviewLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1.5
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.28).cgColor
        layer?.backgroundColor = NSColor.black.cgColor

        previewLayer.videoGravity = .resizeAspectFill
        previewLayer.frame = bounds
        previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, AVCaptureFileOutputRecordingDelegate {
    var window: FloatingPanel!
    var webView: WKWebView!
    let baseDir: URL

    // Real-time Speech Tracking
    private let audioEngine = AVAudioEngine()
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var isListening = false
    private var restartTimer: Timer?
    private var watchdogTimer: Timer?
    private var lastTranscriptAt: TimeInterval = 0
    private var lastVoiceDetectedAt: TimeInterval = 0
    private var contextualHints: [String] = []
    private var lastLevelSent: TimeInterval = 0

    // SRT Timeline Audio & Camera Video Recording
    private let videoDeviceDefaultsKey = "selectedVideoDeviceID"
    private let audioDeviceDefaultsKey = "selectedAudioDeviceID"
    private let cameraResolutionByDeviceKey = "cameraResolutionByDevice"
    private let cameraFpsByDeviceKey = "cameraFpsByDevice"
    private let cameraMirrorKey = "cameraPreviewMirrored"
    private var selectedVideoDeviceID: String?
    private var selectedAudioDeviceID: String?
    private var activeCameraName: String = ""
    private var activeAudioName: String = ""
    private var activeVideoWidth: Int = 1920
    private var activeVideoHeight: Int = 1080
    private var activeVideoFps: Int = 30
    private var cameraPreviewMirrored: Bool = true

    private var recordMeterTimer: Timer?
    private var currentRecordingURL: URL?
    private var lastSrtDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")

    private var audioCaptureSession: AVCaptureSession?
    private var audioFileOutput: AVCaptureAudioFileOutput?
    private var isAudioRecording = false
    private var audioRecordStartTime: TimeInterval = 0

    private var captureSession: AVCaptureSession?
    private var movieOutput: AVCaptureMovieFileOutput?
    private var cameraPreviewView: CameraPreviewView?
    private let captureQueue = DispatchQueue(label: "com.local.floating-teleprompter.capture")
    private var isVideoRecording = false
    private var videoRecordStartTime: TimeInterval = 0
    private var cameraPreviewVisible = true
    private var isTerminating = false

    override init() {
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        if exeURL.lastPathComponent == "MacOS" {
            self.baseDir = exeURL.deletingLastPathComponent().appendingPathComponent("Resources")
        } else {
            self.baseDir = exeURL
        }
        self.selectedVideoDeviceID = UserDefaults.standard.string(forKey: videoDeviceDefaultsKey)
        self.selectedAudioDeviceID = UserDefaults.standard.string(forKey: audioDeviceDefaultsKey)
        if UserDefaults.standard.object(forKey: cameraMirrorKey) != nil {
            self.cameraPreviewMirrored = UserDefaults.standard.bool(forKey: cameraMirrorKey)
        } else {
            self.cameraPreviewMirrored = true
        }
        super.init()
    }

    /// Portable per-user script storage: ~/Library/Application Support/FloatingTeleprompter/script.txt
    var scriptFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("FloatingTeleprompter", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("script.txt")
        if !FileManager.default.fileExists(atPath: target.path) {
            let bundled = baseDir.appendingPathComponent("sample_script.txt")
            if let sample = try? String(contentsOf: bundled, encoding: .utf8) {
                try? sample.write(to: target, atomically: true, encoding: .utf8)
            }
        }
        return target
    }

    func setupEditMenu() {
        let mainMenu = NSMenu()
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupEditMenu()
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w: CGFloat = 860
        let h: CGFloat = 390
        let x = screenFrame.midX - w / 2
        let y = screenFrame.maxY - h - 8

        window = FloatingPanel(
            contentRect: NSRect(x: x, y: y, width: w, height: h),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.alphaValue = 0.92
        window.minSize = NSSize(width: 500, height: 190)
        window.isMovableByWindowBackground = false

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "bridge")

        webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")

        window.contentView?.addSubview(webView)

        let previewW: CGFloat = 176
        let previewH: CGFloat = 104
        let bounds = window.contentView!.bounds
        let camView = CameraPreviewView(frame: NSRect(
            x: bounds.width - previewW - 14,
            y: 34,
            width: previewW,
            height: previewH
        ))
        camView.autoresizingMask = [.minXMargin, .maxYMargin]
        camView.isHidden = true
        window.contentView?.addSubview(camView)
        self.cameraPreviewView = camView

        let htmlURL = baseDir.appendingPathComponent("ui.html")
        webView.loadFileURL(htmlURL, allowingReadAccessTo: baseDir)

        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.sendDeviceListToUI()
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.sendDeviceListToUI()
        }

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let text = (try? String(contentsOf: scriptFileURL, encoding: .utf8)) ?? "点击「改词」粘贴你的口播脚本..."
        extractHints(from: text)
        sendJS(funcName: "window.loadScriptText", payload: text)
        sendDeviceListToUI()
    }

    private func extractHints(from text: String) {
        var hints: Set<String> = ["AI", "Agent", "Obsidian", "Markdown", "GitHub", "MCP", "Skill"]
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 && $0.count <= 24 }
        for w in words.prefix(40) { hints.insert(w) }
        contextualHints = Array(hints)
    }

    private func sendJS(funcName: String, payload: Any) {
        DispatchQueue.main.async {
            if let data = try? JSONSerialization.data(withJSONObject: [payload], options: []),
               let json = String(data: data, encoding: .utf8) {
                self.webView.evaluateJavaScript("\(funcName)((\(json))[0]);", completionHandler: nil)
            }
        }
    }

    // MARK: - Device Discovery & Selection
    private func availableVideoDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        ).devices
    }

    private func availableAudioDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    private func resolvedVideoDevice() -> AVCaptureDevice? {
        let devices = availableVideoDevices()
        if let savedID = selectedVideoDeviceID,
           let matched = devices.first(where: { $0.uniqueID == savedID }) {
            return matched
        }
        return findBuiltInFrontCamera() ?? devices.first
    }

    private func resolvedAudioDevice() -> AVCaptureDevice? {
        let devices = availableAudioDevices()
        if let savedID = selectedAudioDeviceID,
           let matched = devices.first(where: { $0.uniqueID == savedID }) {
            return matched
        }
        return AVCaptureDevice.default(for: .audio) ?? devices.first
    }

    private func tagForVideo(_ dev: AVCaptureDevice) -> String {
        switch dev.deviceType {
        case .builtInWideAngleCamera:
            return "内置"
        case .external:
            return "外接"
        case .continuityCamera:
            return "连续互通"
        default:
            return ""
        }
    }

    private func tagForAudio(_ dev: AVCaptureDevice, defaultID: String?) -> String {
        if let defaultID = defaultID, dev.uniqueID == defaultID {
            return "系统默认"
        }
        if dev.uniqueID == "BuiltInMicrophoneDevice" {
            return "内置"
        }
        return ""
    }

    // MARK: - Camera Resolution, FPS & Mirror Configuration
    private func savedResolutionKey(for deviceID: String) -> String? {
        let map = UserDefaults.standard.dictionary(forKey: cameraResolutionByDeviceKey) as? [String: String]
        return map?[deviceID]
    }

    private func saveResolutionKey(_ key: String, for deviceID: String) {
        var map = (UserDefaults.standard.dictionary(forKey: cameraResolutionByDeviceKey) as? [String: String]) ?? [:]
        map[deviceID] = key
        UserDefaults.standard.set(map, forKey: cameraResolutionByDeviceKey)
    }

    private func savedFps(for deviceID: String) -> Int? {
        guard let map = UserDefaults.standard.dictionary(forKey: cameraFpsByDeviceKey) else { return nil }
        if let val = map[deviceID] as? Int { return val }
        if let num = map[deviceID] as? NSNumber { return num.intValue }
        return nil
    }

    private func saveFps(_ fps: Int, for deviceID: String) {
        var map = (UserDefaults.standard.dictionary(forKey: cameraFpsByDeviceKey) as? [String: Int]) ?? [:]
        map[deviceID] = fps
        UserDefaults.standard.set(map, forKey: cameraFpsByDeviceKey)
    }

    private func resolutionLabels(width w: Int, height h: Int) -> (label: String, shortLabel: String, tag: String) {
        switch (w, h) {
        case (3840, 2160):
            return ("4K (3840×2160)", "4K", "4K")
        case (2160, 3840):
            return ("4K 竖屏 (2160×3840)", "4K竖", "4K竖屏")
        case (1920, 1080):
            return ("1080p (1920×1080)", "1080p", "横屏")
        case (1080, 1920):
            return ("1080p 竖屏 (1080×1920)", "1080p竖", "竖屏")
        case (1280, 720):
            return ("720p (1280×720)", "720p", "横屏")
        case (720, 1280):
            return ("720p 竖屏 (720×1280)", "720p竖", "竖屏")
        default:
            if h > w && h >= 2700 {
                return ("3K 竖屏 (\(w)×\(h))", "3K竖", "3K竖屏")
            }
            let tag = h > w ? "竖屏" : (w == h ? "方形" : "")
            return ("\(w)×\(h)", "\(w)×\(h)", tag)
        }
    }

    private func supportedVideoResolutions(for camera: AVCaptureDevice) -> [VideoResolutionOption] {
        let standardRates = [24, 25, 30, 50, 60]
        var fpsByKey: [String: (width: Int, height: Int, rates: Set<Int>, supportsEffects: Bool)] = [:]

        for format in camera.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let w = Int(dims.width)
            let h = Int(dims.height)
            if w < 640 && h < 640 { continue }

            let key = "\(w)x\(h)"
            var entry = fpsByKey[key] ?? (width: w, height: h, rates: Set<Int>(), supportsEffects: false)
            if format.isBackgroundReplacementSupported || format.isPortraitEffectSupported {
                entry.supportsEffects = true
            }

            for range in format.videoSupportedFrameRateRanges {
                var matchedAny = false
                for r in standardRates {
                    if range.minFrameRate <= Double(r) + 0.1 && Double(r) <= range.maxFrameRate + 0.1 {
                        entry.rates.insert(r)
                        matchedAny = true
                    }
                }
                if !matchedAny {
                    let fallback = Int(round(range.maxFrameRate))
                    if fallback > 0 {
                        entry.rates.insert(fallback)
                    }
                }
            }
            fpsByKey[key] = entry
        }

        let options: [VideoResolutionOption] = fpsByKey.map { key, entry in
            let labels = resolutionLabels(width: entry.width, height: entry.height)
            let sortedRates = entry.rates.isEmpty ? [30] : entry.rates.sorted()
            return VideoResolutionOption(
                key: key,
                width: entry.width,
                height: entry.height,
                label: labels.label,
                shortLabel: labels.shortLabel,
                tag: labels.tag,
                fpsOptions: sortedRates,
                supportsSystemEffects: entry.supportsEffects
            )
        }

        return options.sorted { lhs, rhs in
            let areaL = lhs.width * lhs.height
            let areaR = rhs.width * rhs.height
            if areaL != areaR { return areaL > areaR }
            let landL = lhs.width >= lhs.height
            let landR = rhs.width >= rhs.height
            if landL != landR { return landL && !landR }
            return lhs.width > rhs.width
        }
    }

    private func resolvedVideoConfig(for camera: AVCaptureDevice) -> (option: VideoResolutionOption, fps: Int)? {
        let options = supportedVideoResolutions(for: camera)
        guard !options.isEmpty else { return nil }

        let chosenOption: VideoResolutionOption
        if let savedKey = savedResolutionKey(for: camera.uniqueID),
           let matched = options.first(where: { $0.key == savedKey }) {
            chosenOption = matched
        } else if let hd = options.first(where: { $0.key == "1920x1080" }) {
            chosenOption = hd
        } else {
            chosenOption = options[0]
        }

        let chosenFps: Int
        if let savedRate = savedFps(for: camera.uniqueID),
           chosenOption.fpsOptions.contains(savedRate) {
            chosenFps = savedRate
        } else if chosenOption.fpsOptions.contains(30) {
            chosenFps = 30
        } else {
            chosenFps = chosenOption.fpsOptions.last ?? 30
        }

        return (chosenOption, chosenFps)
    }

    private func matchingFormat(for camera: AVCaptureDevice, width: Int, height: Int, fps: Int) -> AVCaptureDevice.Format? {
        let sameDims = camera.formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(dims.width) == width && Int(dims.height) == height
        }
        guard !sameDims.isEmpty else { return nil }

        let withFps = sameDims.filter { format in
            format.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= Double(fps) + 0.1 && Double(fps) <= range.maxFrameRate + 0.1
            }
        }
        let candidates = withFps.isEmpty ? sameDims : withFps

        if let preferred = candidates.first(where: {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }) {
            return preferred
        }
        return candidates.first
    }

    private func presetForResolution(session: AVCaptureSession, width: Int, height: Int) -> AVCaptureSession.Preset? {
        switch (width, height) {
        case (3840, 2160):
            if session.canSetSessionPreset(.hd4K3840x2160) { return .hd4K3840x2160 }
        case (1920, 1080):
            if session.canSetSessionPreset(.hd1920x1080) { return .hd1920x1080 }
        case (1280, 720):
            if session.canSetSessionPreset(.hd1280x720) { return .hd1280x720 }
        default:
            break
        }
        if session.canSetSessionPreset(.high) { return .high }
        return nil
    }

    private func applyPreviewLayoutAndMirror(width: Int, height: Int) {
        DispatchQueue.main.async {
            guard let preview = self.cameraPreviewView,
                  let contentView = self.window?.contentView else { return }
            let bounds = contentView.bounds
            let previewW: CGFloat = (height > width) ? 104 : 176
            let previewH: CGFloat = (height > width) ? 176 : 104
            preview.frame = NSRect(
                x: bounds.width - previewW - 14,
                y: 34,
                width: previewW,
                height: previewH
            )
            if let conn = preview.previewLayer.connection, conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = self.cameraPreviewMirrored
            }
        }
    }

    private func applyFormatAndFps(camera: AVCaptureDevice, width: Int, height: Int, fps: Int) {
        guard let format = matchingFormat(for: camera, width: width, height: height, fps: fps) else { return }
        do {
            try camera.lockForConfiguration()
            camera.activeFormat = format
            if let matchedRange = format.videoSupportedFrameRateRanges.first(where: {
                $0.minFrameRate <= Double(fps) + 0.1 && Double(fps) <= $0.maxFrameRate + 0.1
            }) {
                let targetDuration: CMTime
                if CMTimeCompare(matchedRange.minFrameDuration, matchedRange.maxFrameDuration) == 0 {
                    targetDuration = matchedRange.minFrameDuration
                } else {
                    var dur = CMTime(value: 1, timescale: CMTimeScale(fps))
                    if CMTimeCompare(dur, matchedRange.minFrameDuration) < 0 {
                        dur = matchedRange.minFrameDuration
                    } else if CMTimeCompare(dur, matchedRange.maxFrameDuration) > 0 {
                        dur = matchedRange.maxFrameDuration
                    }
                    targetDuration = dur
                }
                camera.activeVideoMinFrameDuration = targetDuration
                camera.activeVideoMaxFrameDuration = targetDuration
            }
            camera.unlockForConfiguration()
        } catch {
            // Keep session preset fallback if device lock fails
        }
    }

    private func applyVideoConfig(
        session: AVCaptureSession,
        camera: AVCaptureDevice,
        width: Int,
        height: Int,
        fps: Int,
        sessionAlreadyRunning: Bool
    ) {
        // Stop running before reconfiguring so external USB UVC cameras (e.g. OsmoPocket3) renegotiate a fresh stream.
        if sessionAlreadyRunning && session.isRunning {
            session.stopRunning()
        }

        if let targetPreset = presetForResolution(session: session, width: width, height: height),
           session.sessionPreset != targetPreset {
            session.beginConfiguration()
            if session.canSetSessionPreset(targetPreset) {
                session.sessionPreset = targetPreset
            }
            session.commitConfiguration()
        }

        applyFormatAndFps(camera: camera, width: width, height: height, fps: fps)

        if !session.isRunning {
            session.startRunning()
        }

        // Re-apply after startRunning in case macOS .high preset reset custom formats (e.g. 1080x1920 portrait or 4K 60fps).
        let afterDims = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription)
        let afterDur = camera.activeVideoMinFrameDuration.seconds
        let afterFps = afterDur > 0 ? Int(round(1.0 / afterDur)) : fps
        if Int(afterDims.width) != width || Int(afterDims.height) != height || abs(afterFps - fps) > 1 {
            applyFormatAndFps(camera: camera, width: width, height: height, fps: fps)
        }

        let finalDims = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription)
        let finalDur = camera.activeVideoMinFrameDuration.seconds
        let finalFps = finalDur > 0 ? Int(round(1.0 / finalDur)) : fps

        activeVideoWidth = Int(finalDims.width) > 0 ? Int(finalDims.width) : width
        activeVideoHeight = Int(finalDims.height) > 0 ? Int(finalDims.height) : height
        activeVideoFps = finalFps > 0 ? finalFps : fps
        applyPreviewLayoutAndMirror(width: activeVideoWidth, height: activeVideoHeight)
    }

    private func sendDeviceListToUI() {
        let videoDevs = availableVideoDevices()
        let audioDevs = availableAudioDevices()
        let defaultAudioID = AVCaptureDevice.default(for: .audio)?.uniqueID
        let resolvedVideo = resolvedVideoDevice()
        let resolvedAudio = resolvedAudioDevice()

        activeCameraName = resolvedVideo?.localizedName ?? ""
        activeAudioName = resolvedAudio?.localizedName ?? ""

        let videoList: [[String: String]] = videoDevs.map { dev in
            [
                "id": dev.uniqueID,
                "name": dev.localizedName,
                "tag": tagForVideo(dev)
            ]
        }
        let audioList: [[String: String]] = audioDevs.map { dev in
            [
                "id": dev.uniqueID,
                "name": dev.localizedName,
                "tag": tagForAudio(dev, defaultID: defaultAudioID)
            ]
        }

        let resOptions: [VideoResolutionOption] = resolvedVideo.map { supportedVideoResolutions(for: $0) } ?? []
        let resolvedCfg = resolvedVideo.flatMap { resolvedVideoConfig(for: $0) }
        if let cfg = resolvedCfg, captureSession == nil {
            activeVideoWidth = cfg.option.width
            activeVideoHeight = cfg.option.height
            activeVideoFps = cfg.fps
        }
        let resPayload: [[String: Any]] = resOptions.map { opt in
            [
                "key": opt.key,
                "label": opt.label,
                "shortLabel": opt.shortLabel,
                "tag": opt.tag,
                "width": opt.width,
                "height": opt.height,
                "fpsOptions": opt.fpsOptions,
                "supportsSystemEffects": opt.supportsSystemEffects
            ]
        }

        let actualActiveLabel: String
        if let session = captureSession, session.isRunning, let cam = resolvedVideo {
            let d = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
            let dur = cam.activeVideoMinFrameDuration.seconds
            let realFps = dur > 0 ? Int(round(1.0 / dur)) : activeVideoFps
            actualActiveLabel = "\(d.width)×\(d.height) · \(realFps)fps"
        } else {
            actualActiveLabel = ""
        }

        sendJS(funcName: "window.onDevicesUpdated", payload: [
            "videoDevices": videoList,
            "audioDevices": audioList,
            "selectedVideoId": resolvedVideo?.uniqueID ?? "",
            "selectedAudioId": resolvedAudio?.uniqueID ?? "",
            "activeCameraName": activeCameraName,
            "activeAudioName": activeAudioName,
            "videoResolutions": resPayload,
            "selectedResolutionKey": resolvedCfg?.option.key ?? "",
            "selectedResolutionShort": resolvedCfg?.option.shortLabel ?? "",
            "selectedFps": resolvedCfg?.fps ?? 30,
            "fpsOptions": resolvedCfg?.option.fpsOptions ?? [],
            "previewMirrored": cameraPreviewMirrored,
            "actualActiveLabel": actualActiveLabel,
            "appleBackgroundEnabled": AVCaptureDevice.isBackgroundReplacementEnabled,
            "applePortraitEnabled": AVCaptureDevice.isPortraitEffectEnabled,
            "appleStudioLightEnabled": AVCaptureDevice.isStudioLightEnabled
        ])
    }

    private func selectVideoDevice(id: String) {
        guard !isVideoRecording && !isAudioRecording else { return }
        selectedVideoDeviceID = id
        UserDefaults.standard.set(id, forKey: videoDeviceDefaultsKey)

        captureQueue.async {
            if let session = self.captureSession, session.isRunning,
               let camera = self.resolvedVideoDevice() {
                session.beginConfiguration()
                for input in session.inputs {
                    if let devInput = input as? AVCaptureDeviceInput,
                       devInput.device.hasMediaType(.video) {
                        session.removeInput(devInput)
                    }
                }
                if let newInput = try? AVCaptureDeviceInput(device: camera) {
                    if !session.canAddInput(newInput) && session.canSetSessionPreset(.high) {
                        session.sessionPreset = .high
                    }
                    if session.canAddInput(newInput) {
                        session.addInput(newInput)
                    }
                }
                session.commitConfiguration()

                if let cfg = self.resolvedVideoConfig(for: camera) {
                    self.applyVideoConfig(
                        session: session,
                        camera: camera,
                        width: cfg.option.width,
                        height: cfg.option.height,
                        fps: cfg.fps,
                        sessionAlreadyRunning: true
                    )
                }

                let camName = camera.localizedName
                self.activeCameraName = camName
                DispatchQueue.main.async {
                    if let preview = self.cameraPreviewView,
                       let conn = preview.previewLayer.connection,
                       conn.isVideoMirroringSupported {
                        conn.automaticallyAdjustsVideoMirroring = false
                        conn.isVideoMirrored = self.cameraPreviewMirrored
                    }
                    self.sendJS(funcName: "window.onCameraState", payload: [
                        "ready": true,
                        "cameraName": camName,
                        "previewVisible": self.cameraPreviewVisible
                    ])
                }
            }
            DispatchQueue.main.async {
                self.sendDeviceListToUI()
            }
        }
    }

    private func selectVideoResolution(key: String?, fps: Int?) {
        guard !isVideoRecording && !isAudioRecording else { return }
        guard let camera = resolvedVideoDevice() else { return }
        let options = supportedVideoResolutions(for: camera)
        guard !options.isEmpty else { return }

        let targetOption: VideoResolutionOption
        if let key = key, let matched = options.first(where: { $0.key == key }) {
            targetOption = matched
        } else if let current = resolvedVideoConfig(for: camera)?.option {
            targetOption = current
        } else {
            targetOption = options[0]
        }

        let targetFps: Int
        if let requested = fps, targetOption.fpsOptions.contains(requested) {
            targetFps = requested
        } else if let saved = savedFps(for: camera.uniqueID), targetOption.fpsOptions.contains(saved) {
            targetFps = saved
        } else if targetOption.fpsOptions.contains(30) {
            targetFps = 30
        } else {
            targetFps = targetOption.fpsOptions.last ?? 30
        }

        saveResolutionKey(targetOption.key, for: camera.uniqueID)
        saveFps(targetFps, for: camera.uniqueID)

        captureQueue.async {
            if let session = self.captureSession, session.isRunning {
                self.applyVideoConfig(
                    session: session,
                    camera: camera,
                    width: targetOption.width,
                    height: targetOption.height,
                    fps: targetFps,
                    sessionAlreadyRunning: true
                )
            } else {
                self.activeVideoWidth = targetOption.width
                self.activeVideoHeight = targetOption.height
                self.activeVideoFps = targetFps
                self.applyPreviewLayoutAndMirror(width: targetOption.width, height: targetOption.height)
            }
            DispatchQueue.main.async {
                self.sendDeviceListToUI()
            }
        }
    }

    private func openAppleVideoEffects() {
        guard !isVideoRecording && !isAudioRecording else { return }
        guard let camera = resolvedVideoDevice() else { return }

        let options = supportedVideoResolutions(for: camera)
        let currentCfg = resolvedVideoConfig(for: camera)
        var needSwitchKey: String? = nil
        var needSwitchFps: Int? = nil

        if let cur = currentCfg, !cur.option.supportsSystemEffects {
            let isPortrait = cur.option.height > cur.option.width
            let sameOrient = options.filter { $0.supportsSystemEffects && (($0.height > $0.width) == isPortrait) }
            if let fallback = sameOrient.first ?? options.first(where: { $0.supportsSystemEffects }) {
                let fps = fallback.fpsOptions.contains(30) ? 30 : (fallback.fpsOptions.last ?? 30)
                saveResolutionKey(fallback.key, for: camera.uniqueID)
                saveFps(fps, for: camera.uniqueID)
                needSwitchKey = fallback.key
                needSwitchFps = fps
            }
        }

        prepareCameraPreview { ok, _ in
            guard ok else { return }
            if let key = needSwitchKey {
                self.selectVideoResolution(key: key, fps: needSwitchFps)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                AVCaptureDevice.showSystemUserInterface(.videoEffects)
                self.sendDeviceListToUI()
            }
        }
    }

    private func selectAudioDevice(id: String) {
        guard !isVideoRecording && !isAudioRecording else { return }
        selectedAudioDeviceID = id
        UserDefaults.standard.set(id, forKey: audioDeviceDefaultsKey)

        captureQueue.async {
            if let session = self.captureSession, session.isRunning,
               let mic = self.resolvedAudioDevice() {
                session.beginConfiguration()
                for input in session.inputs {
                    if let devInput = input as? AVCaptureDeviceInput,
                       devInput.device.hasMediaType(.audio) {
                        session.removeInput(devInput)
                    }
                }
                if let newInput = try? AVCaptureDeviceInput(device: mic),
                   session.canAddInput(newInput) {
                    session.addInput(newInput)
                }
                session.commitConfiguration()
                self.activeAudioName = mic.localizedName
            }
            DispatchQueue.main.async {
                if self.isListening {
                    self.startListeningSession()
                }
                self.sendDeviceListToUI()
            }
        }
    }

    private func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return nil }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return nil
        }

        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for devID in deviceIDs {
            var cfUID: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let status = withUnsafeMutablePointer(to: &cfUID) { ptr in
                AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uidSize, ptr)
            }
            if status == noErr, let cfStr = cfUID?.takeRetainedValue(), (cfStr as String) == uid {
                return devID
            }
        }
        return nil
    }

    // MARK: - Voice-Follow Speech Recognition
    private func requestAndStartVoice() {
        if isAudioRecording || isVideoRecording {
            stopRecordingSession(notifyUI: true)
        }
        teardownCameraSession()
        SFSpeechRecognizer.requestAuthorization { authStatus in
            DispatchQueue.main.async {
                guard authStatus == .authorized else {
                    self.sendJS(funcName: "window.onVoiceState", payload: [
                        "active": false,
                        "status": "请在「系统设置 → 隐私与安全性 → 语音识别」授权悬浮提词器"
                    ])
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { micGranted in
                    DispatchQueue.main.async {
                        guard micGranted else {
                            self.sendJS(funcName: "window.onVoiceState", payload: [
                                "active": false,
                                "status": "请在「系统设置 → 隐私与安全性 → 麦克风」授权悬浮提词器"
                            ])
                            return
                        }
                        self.startListeningSession()
                    }
                }
            }
        }
    }

    private func startListeningSession() {
        stopAudioAndTask(notifyUI: false)
        audioEngine.reset()

        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            sendJS(funcName: "window.onVoiceState", payload: [
                "active": false,
                "status": "系统语音识别暂不可用，请检查网络或系统听写设置"
            ])
            return
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.contextualStrings = contextualHints
        if #available(macOS 13.0, *) {
            req.addsPunctuation = false
        }
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = req

        let inputNode = audioEngine.inputNode
        if let mic = resolvedAudioDevice(),
           var devID = audioDeviceID(forUID: mic.uniqueID),
           let au = inputNode.audioUnit {
            _ = AudioUnitSetProperty(
                au,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            activeAudioName = mic.localizedName
        }
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
            // Compute lightweight RMS mic level (~12Hz) for visual pulse
            let now = Date().timeIntervalSinceReferenceDate
            guard let self = self, now - self.lastLevelSent > 0.08 else { return }
            self.lastLevelSent = now
            if let ch = buffer.floatChannelData?[0] {
                let count = Int(buffer.frameLength)
                var sum: Float = 0
                for i in stride(from: 0, to: count, by: 4) { sum += ch[i] * ch[i] }
                let rms = sqrt(sum / max(1, Float(count / 4)))
                if rms > 0.012 {
                    self.lastVoiceDetectedAt = now
                }
                let level = min(1.0, Double(rms) * 14.0)
                self.sendJS(funcName: "window.onMicLevel", payload: level)
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            sendJS(funcName: "window.onVoiceState", payload: [
                "active": false,
                "status": "麦克风启动失败: \(error.localizedDescription)"
            ])
            return
        }

        isListening = true
        lastTranscriptAt = Date().timeIntervalSinceReferenceDate
        let modeTag = recognizer.supportsOnDeviceRecognition ? "本地实时语音跟随中" : "实时语音跟随中"
        sendJS(funcName: "window.onVoiceState", payload: ["active": true, "status": modeTag])

        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self, self.isListening else { return }
            if let result = result {
                self.lastTranscriptAt = Date().timeIntervalSinceReferenceDate
                let text = result.bestTranscription.formattedString
                self.sendJS(funcName: "window.onSpeechTranscript", payload: text)
            }
            if error != nil || (result?.isFinal ?? false) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    if self.isListening {
                        self.startListeningSession()
                    }
                }
            }
        }

        // Proactively rotate session every 42s so long recordings never hit Apple's 60s task limit
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 42.0, repeats: false) { [weak self] _ in
            guard let self = self, self.isListening else { return }
            self.startListeningSession()
        }

        // Watchdog: if user is actively speaking but Speech framework stops emitting for 3.5s, silently recycle!
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self = self, self.isListening else { return }
            let now = Date().timeIntervalSinceReferenceDate
            if now - self.lastVoiceDetectedAt < 1.8 && now - self.lastTranscriptAt > 3.5 {
                self.lastTranscriptAt = now
                self.startListeningSession()
            }
        }
    }

    private func stopAudioAndTask(notifyUI: Bool) {
        restartTimer?.invalidate()
        restartTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        if notifyUI {
            isListening = false
            sendJS(funcName: "window.onVoiceState", payload: ["active": false, "status": "已暂停语音跟随"])
        }
    }

    // MARK: - SRT File Picker & Audio Recording
    private func openSrtFilePicker() {
        DispatchQueue.main.async {
            let prevLevel = self.window.level
            self.window.level = .normal
            NSApp.activate(ignoringOtherApps: true)

            let panel = NSOpenPanel()
            panel.title = "选择 SRT 字幕文件"
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            if let srtType = UTType(filenameExtension: "srt") {
                panel.allowedContentTypes = [srtType]
            }
            if FileManager.default.fileExists(atPath: self.lastSrtDirectory.path) {
                panel.directoryURL = self.lastSrtDirectory
            }

            panel.begin { [weak self] response in
                guard let self = self else { return }
                self.window.level = prevLevel
                NSApp.activate(ignoringOtherApps: true)
                self.window.makeKeyAndOrderFront(nil)
                self.window.makeFirstResponder(self.webView)

                guard response == .OK, let url = panel.url else { return }
                self.lastSrtDirectory = url.deletingLastPathComponent()

                guard let content = self.readTextFileWithFallback(url: url) else {
                    self.sendJS(funcName: "window.onSrtError", payload: "无法读取文件：\(url.lastPathComponent)")
                    return
                }
                self.sendJS(funcName: "window.onSrtLoaded", payload: [
                    "name": url.lastPathComponent,
                    "path": url.path,
                    "content": content
                ])
            }
        }
    }

    private func readTextFileWithFallback(url: URL) -> String? {
        if let utf8 = try? String(contentsOf: url, encoding: .utf8) { return utf8 }
        if let utf16 = try? String(contentsOf: url, encoding: .utf16) { return utf16 }
        let gbkEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gbk = try? String(contentsOf: url, encoding: gbkEnc) { return gbk }
        return nil
    }

    private func buildRecordingURL(srtPath: String?, mediaType: String) -> URL {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let isVideo = (mediaType == "video")
        let tag = isVideo ? "录像" : "录音"
        let ext = isVideo ? "mov" : "wav"

        var targetDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        var stem = "提词器\(tag)"

        if let srtPath = srtPath, !srtPath.isEmpty {
            let srtURL = URL(fileURLWithPath: srtPath)
            let parent = srtURL.deletingLastPathComponent()
            if fm.isWritableFile(atPath: parent.path) {
                targetDir = parent
            }
            let base = srtURL.deletingPathExtension().lastPathComponent
            if !base.isEmpty {
                stem = "\(base)-\(tag)"
            }
        }
        return targetDir.appendingPathComponent("\(stem)-\(stamp).\(ext)")
    }

    // Strictly prefer MacBook's native built-in front camera (avoid iPhone Continuity / virtual cameras)
    private func findBuiltInFrontCamera() -> AVCaptureDevice? {
        let frontBuiltIn = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: .front
        )
        if let cam = frontBuiltIn.devices.first { return cam }

        let anyBuiltIn = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified
        )
        if let cam = anyBuiltIn.devices.first { return cam }

        return AVCaptureDevice.default(for: .video)
    }

    private func prepareCameraPreview(completion: ((Bool, String) -> Void)? = nil) {
        AVCaptureDevice.requestAccess(for: .video) { camGranted in
            guard camGranted else {
                DispatchQueue.main.async {
                    self.sendJS(funcName: "window.onCameraState", payload: [
                        "ready": false,
                        "status": "请在「系统设置 → 隐私与安全性 → 摄像头」授权悬浮提词器"
                    ])
                    completion?(false, "未获得摄像头权限")
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { micGranted in
                guard micGranted else {
                    DispatchQueue.main.async {
                        self.sendJS(funcName: "window.onCameraState", payload: [
                            "ready": false,
                            "status": "请在「系统设置 → 隐私与安全性 → 麦克风」授权悬浮提词器"
                        ])
                        completion?(false, "未获得麦克风权限")
                    }
                    return
                }
                self.captureQueue.async {
                    if let existing = self.captureSession, existing.isRunning {
                        DispatchQueue.main.async {
                            self.cameraPreviewView?.isHidden = !self.cameraPreviewVisible
                            self.sendJS(funcName: "window.onCameraState", payload: [
                                "ready": true,
                                "cameraName": self.activeCameraName,
                                "previewVisible": self.cameraPreviewVisible
                            ])
                            completion?(true, self.activeCameraName)
                        }
                        return
                    }

                    guard let camera = self.resolvedVideoDevice() else {
                        DispatchQueue.main.async {
                            self.sendJS(funcName: "window.onCameraState", payload: [
                                "ready": false,
                                "status": "未检测到可用摄像头设备"
                            ])
                            completion?(false, "未检测到摄像头")
                        }
                        return
                    }

                    let resolvedCfg = self.resolvedVideoConfig(for: camera)
                    let targetW = resolvedCfg?.option.width ?? 1920
                    let targetH = resolvedCfg?.option.height ?? 1080
                    let targetFps = resolvedCfg?.fps ?? 30

                    let session = AVCaptureSession()
                    session.beginConfiguration()
                    if let preset = self.presetForResolution(session: session, width: targetW, height: targetH) {
                        session.sessionPreset = preset
                    } else if session.canSetSessionPreset(.high) {
                        session.sessionPreset = .high
                    }

                    do {
                        let videoInput = try AVCaptureDeviceInput(device: camera)
                        if !session.canAddInput(videoInput) && session.canSetSessionPreset(.high) {
                            session.sessionPreset = .high
                        }
                        if session.canAddInput(videoInput) {
                            session.addInput(videoInput)
                        }
                        if let mic = self.resolvedAudioDevice() {
                            let audioInput = try AVCaptureDeviceInput(device: mic)
                            if session.canAddInput(audioInput) {
                                session.addInput(audioInput)
                                self.activeAudioName = mic.localizedName
                            }
                        }
                    } catch {
                        session.commitConfiguration()
                        DispatchQueue.main.async {
                            self.sendJS(funcName: "window.onCameraState", payload: [
                                "ready": false,
                                "status": "摄像头初始化失败：\(error.localizedDescription)"
                            ])
                            completion?(false, error.localizedDescription)
                        }
                        return
                    }

                    let output = AVCaptureMovieFileOutput()
                    if session.canAddOutput(output) {
                        session.addOutput(output)
                    }
                    session.commitConfiguration()

                    self.applyVideoConfig(
                        session: session,
                        camera: camera,
                        width: targetW,
                        height: targetH,
                        fps: targetFps,
                        sessionAlreadyRunning: false
                    )

                    self.captureSession = session
                    self.movieOutput = output
                    self.activeCameraName = camera.localizedName

                    DispatchQueue.main.async {
                        if let preview = self.cameraPreviewView {
                            preview.previewLayer.session = session
                            if let conn = preview.previewLayer.connection, conn.isVideoMirroringSupported {
                                conn.automaticallyAdjustsVideoMirroring = false
                                conn.isVideoMirrored = self.cameraPreviewMirrored
                            }
                            preview.isHidden = !self.cameraPreviewVisible
                        }
                        self.sendJS(funcName: "window.onCameraState", payload: [
                            "ready": true,
                            "cameraName": camera.localizedName,
                            "previewVisible": self.cameraPreviewVisible
                        ])
                        self.sendDeviceListToUI()
                        completion?(true, camera.localizedName)
                    }
                }
            }
        }
    }

    private func beginGracefulShutdown(fromTerminateDelegate: Bool) {
        if isTerminating { return }
        isTerminating = true

        window?.orderOut(nil)
        stopAudioAndTask(notifyUI: false)
        recordMeterTimer?.invalidate()
        recordMeterTimer = nil
        cameraPreviewView?.isHidden = true
        cameraPreviewView?.previewLayer.session = nil

        // Hard safety net: never hang unclosably if a USB UVC driver stalls stopRunning()
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 1.5) {
            _exit(0)
        }

        captureQueue.async {
            if let out = self.movieOutput, out.isRecording {
                out.stopRecording()
            }
            if let out = self.audioFileOutput, out.isRecording {
                out.stopRecording()
            }
            if let session = self.captureSession {
                if session.isRunning { session.stopRunning() }
            }
            if let session = self.audioCaptureSession {
                if session.isRunning { session.stopRunning() }
            }
            self.captureSession = nil
            self.movieOutput = nil
            self.audioCaptureSession = nil
            self.audioFileOutput = nil
            self.isVideoRecording = false
            self.isAudioRecording = false

            DispatchQueue.main.async {
                if fromTerminateDelegate {
                    NSApp.reply(toApplicationShouldTerminate: true)
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating {
            return (captureSession == nil && audioCaptureSession == nil) ? .terminateNow : .terminateLater
        }
        if captureSession == nil && audioCaptureSession == nil && !isVideoRecording && !isAudioRecording {
            stopAudioAndTask(notifyUI: false)
            return .terminateNow
        }
        beginGracefulShutdown(fromTerminateDelegate: true)
        return .terminateLater
    }

    private func teardownCameraSession() {
        DispatchQueue.main.async {
            self.cameraPreviewView?.isHidden = true
            self.cameraPreviewView?.previewLayer.session = nil
        }
        captureQueue.async {
            if let out = self.movieOutput, out.isRecording {
                out.stopRecording()
            }
            if let session = self.captureSession, session.isRunning {
                session.stopRunning()
            }
            self.captureSession = nil
            self.movieOutput = nil
            self.isVideoRecording = false
        }
    }

    private func requestAndStartRecording(srtPath: String?, mediaType: String) {
        if isListening {
            stopAudioAndTask(notifyUI: true)
        }
        if mediaType == "video" {
            prepareCameraPreview { ok, msg in
                guard ok else {
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": false,
                        "mediaType": "video",
                        "error": true,
                        "status": msg
                    ])
                    return
                }
                self.startVideoRecordingSession(srtPath: srtPath)
            }
            return
        }

        // Audio-only recording: turn off camera LED cleanly
        teardownCameraSession()
        AVCaptureDevice.requestAccess(for: .audio) { micGranted in
            DispatchQueue.main.async {
                guard micGranted else {
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": false,
                        "mediaType": "audio",
                        "error": true,
                        "status": "请在「系统设置 → 隐私与安全性 → 麦克风」授权悬浮提词器"
                    ])
                    return
                }
                self.startAudioRecordingSession(srtPath: srtPath)
            }
        }
    }

    private func teardownAudioCaptureSession() {
        captureQueue.async {
            if let out = self.audioFileOutput, out.isRecording {
                out.stopRecording()
            }
            if let session = self.audioCaptureSession, session.isRunning {
                session.stopRunning()
            }
            self.audioCaptureSession = nil
            self.audioFileOutput = nil
            self.isAudioRecording = false
        }
    }

    private func startAudioRecordingSession(srtPath: String?) {
        if isAudioRecording {
            stopRecordingSession(notifyUI: false)
        }
        let outputURL = buildRecordingURL(srtPath: srtPath, mediaType: "audio")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 48000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false
        ]

        captureQueue.async {
            guard let mic = self.resolvedAudioDevice() else {
                DispatchQueue.main.async {
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": false,
                        "mediaType": "audio",
                        "error": true,
                        "status": "未检测到可用麦克风设备"
                    ])
                }
                return
            }

            if let existing = self.audioCaptureSession, existing.isRunning {
                existing.stopRunning()
            }
            self.audioCaptureSession = nil
            self.audioFileOutput = nil

            let session = AVCaptureSession()
            session.beginConfiguration()
            do {
                let audioInput = try AVCaptureDeviceInput(device: mic)
                guard session.canAddInput(audioInput) else {
                    session.commitConfiguration()
                    DispatchQueue.main.async {
                        self.sendJS(funcName: "window.onRecordState", payload: [
                            "recording": false,
                            "saved": false,
                            "mediaType": "audio",
                            "error": true,
                            "status": "无法连接音频输入设备：\(mic.localizedName)"
                        ])
                    }
                    return
                }
                session.addInput(audioInput)
            } catch {
                session.commitConfiguration()
                DispatchQueue.main.async {
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": false,
                        "mediaType": "audio",
                        "error": true,
                        "status": "录音初始化失败：\(error.localizedDescription)"
                    ])
                }
                return
            }

            let output = AVCaptureAudioFileOutput()
            output.audioSettings = settings
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                DispatchQueue.main.async {
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": false,
                        "mediaType": "audio",
                        "error": true,
                        "status": "无法创建音频录制输出"
                    ])
                }
                return
            }
            session.addOutput(output)
            session.commitConfiguration()
            session.startRunning()

            self.audioCaptureSession = session
            self.audioFileOutput = output
            self.activeAudioName = mic.localizedName
            self.currentRecordingURL = outputURL
            self.isAudioRecording = true
            self.audioRecordStartTime = Date().timeIntervalSinceReferenceDate
            output.startRecording(to: outputURL, outputFileType: .wav, recordingDelegate: self)

            DispatchQueue.main.async {
                self.recordMeterTimer?.invalidate()
                self.recordMeterTimer = Timer.scheduledTimer(withTimeInterval: 0.066, repeats: true) { [weak self] _ in
                    guard let self = self, self.isAudioRecording, let out = self.audioFileOutput else { return }
                    if let conn = out.connection(with: .audio), let ch = conn.audioChannels.first {
                        let norm = max(0.0, min(1.0, (Double(ch.averagePowerLevel) + 52.0) / 48.0))
                        self.sendJS(funcName: "window.onRecordLevel", payload: norm)
                    }
                }

                self.sendJS(funcName: "window.onRecordState", payload: [
                    "recording": true,
                    "saved": false,
                    "mediaType": "audio",
                    "audioName": mic.localizedName,
                    "path": outputURL.path,
                    "fileName": outputURL.lastPathComponent,
                    "status": "🔴 正在录音（\(mic.localizedName)）：\(outputURL.lastPathComponent)"
                ])
            }
        }
    }

    private func availableDiskMB(for url: URL) -> Int64? {
        let dir = url.deletingLastPathComponent()
        if let vals = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = vals.volumeAvailableCapacityForImportantUsage {
            return bytes / (1024 * 1024)
        }
        if let vals = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let bytes = vals.volumeAvailableCapacity {
            return Int64(bytes) / (1024 * 1024)
        }
        return nil
    }

    private func startVideoRecordingSession(srtPath: String?) {
        let outputURL = buildRecordingURL(srtPath: srtPath, mediaType: "video")
        if let freeMB = availableDiskMB(for: outputURL), freeMB < 500 {
            sendJS(funcName: "window.onRecordState", payload: [
                "recording": false,
                "saved": false,
                "mediaType": "video",
                "error": true,
                "status": "磁盘剩余空间不足（仅剩 \(freeMB) MB），请先清理空间再录像"
            ])
            return
        }
        captureQueue.async {
            guard let output = self.movieOutput, let session = self.captureSession, session.isRunning else {
                DispatchQueue.main.async {
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": false,
                        "mediaType": "video",
                        "error": true,
                        "status": "摄像头尚未就绪"
                    ])
                }
                return
            }
            if output.isRecording {
                output.stopRecording()
            }
            if let videoConn = output.connection(with: .video) {
                let pixels = self.activeVideoWidth * self.activeVideoHeight
                let bitRate: Int
                if pixels >= 3840 * 2160 {
                    bitRate = self.activeVideoFps >= 50 ? 45_000_000 : 30_000_000
                } else if pixels >= 1920 * 1080 {
                    bitRate = self.activeVideoFps >= 50 ? 15_000_000 : 10_000_000
                } else {
                    bitRate = 5_000_000
                }
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: bitRate,
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                    ]
                ]
                output.setOutputSettings(videoSettings, for: videoConn)
            }
            self.currentRecordingURL = outputURL
            self.isVideoRecording = true
            self.videoRecordStartTime = Date().timeIntervalSinceReferenceDate
            output.startRecording(to: outputURL, recordingDelegate: self)

            let shortRes = self.resolutionLabels(width: self.activeVideoWidth, height: self.activeVideoHeight).shortLabel
            let resLabel = "\(shortRes) \(self.activeVideoFps)fps"

            DispatchQueue.main.async {
                self.recordMeterTimer?.invalidate()
                self.recordMeterTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    guard let self = self, self.isVideoRecording, let out = self.movieOutput else { return }
                    if let conn = out.connection(with: .audio), let ch = conn.audioChannels.first {
                        let norm = max(0.0, min(1.0, (Double(ch.averagePowerLevel) + 52.0) / 48.0))
                        self.sendJS(funcName: "window.onRecordLevel", payload: norm)
                    }
                }
                self.sendJS(funcName: "window.onRecordState", payload: [
                    "recording": true,
                    "saved": false,
                    "mediaType": "video",
                    "cameraName": self.activeCameraName,
                    "path": outputURL.path,
                    "fileName": outputURL.lastPathComponent,
                    "status": "🔴 正在录像（\(self.activeCameraName) · \(resLabel)）：\(outputURL.lastPathComponent)"
                ])
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        let isAudio = (output is AVCaptureAudioFileOutput)
        let recordedSec = max(0, Date().timeIntervalSinceReferenceDate - (isAudio ? audioRecordStartTime : videoRecordStartTime))
        if isAudio {
            isAudioRecording = false
            captureQueue.async {
                if let session = self.audioCaptureSession, session.isRunning {
                    session.stopRunning()
                }
                self.audioCaptureSession = nil
                self.audioFileOutput = nil
            }
        } else {
            isVideoRecording = false
        }

        let mediaType = isAudio ? "audio" : "video"
        let label = isAudio ? "录音" : "录像"
        let minBytes: Int64 = isAudio ? 44 : 0

        DispatchQueue.main.async {
            self.recordMeterTimer?.invalidate()
            self.recordMeterTimer = nil

            let attrs = try? FileManager.default.attributesOfItem(atPath: outputFileURL.path)
            let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            if let nsErr = error as NSError? {
                let finishedOK = (nsErr.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
                let isDiskFull = (nsErr.code == AVError.Code.diskFull.rawValue)
                let reason = isDiskFull ? "磁盘空间不足" : nsErr.localizedDescription
                self.sendJS(funcName: "window.onRecordState", payload: [
                    "recording": false,
                    "saved": finishedOK && sizeBytes > minBytes,
                    "mediaType": mediaType,
                    "error": true,
                    "path": outputFileURL.path,
                    "fileName": outputFileURL.lastPathComponent,
                    "durationSec": recordedSec,
                    "sizeBytes": sizeBytes,
                    "status": "⚠️ \(label)异常中断（\(reason)）"
                ])
                return
            }
            self.sendJS(funcName: "window.onRecordState", payload: [
                "recording": false,
                "saved": sizeBytes > minBytes,
                "mediaType": mediaType,
                "path": outputFileURL.path,
                "fileName": outputFileURL.lastPathComponent,
                "durationSec": recordedSec,
                "sizeBytes": sizeBytes,
                "status": "已保存\(label)：\(outputFileURL.lastPathComponent)"
            ])
        }
    }

    private func stopRecordingSession(notifyUI: Bool) {
        recordMeterTimer?.invalidate()
        recordMeterTimer = nil

        if isVideoRecording {
            captureQueue.async {
                if let out = self.movieOutput, out.isRecording {
                    out.stopRecording()
                } else {
                    self.isVideoRecording = false
                    guard notifyUI, let fileURL = self.currentRecordingURL else { return }
                    let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
                    let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let recordedSec = max(0, Date().timeIntervalSinceReferenceDate - self.videoRecordStartTime)
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": sizeBytes > 0,
                        "mediaType": "video",
                        "path": fileURL.path,
                        "fileName": fileURL.lastPathComponent,
                        "durationSec": recordedSec,
                        "sizeBytes": sizeBytes,
                        "status": sizeBytes > 0 ? "已保存录像：\(fileURL.lastPathComponent)" : "录像未写入数据"
                    ])
                }
            }
            return
        }

        if isAudioRecording {
            captureQueue.async {
                if let out = self.audioFileOutput, out.isRecording {
                    out.stopRecording()
                } else {
                    self.isAudioRecording = false
                    if let session = self.audioCaptureSession, session.isRunning {
                        session.stopRunning()
                    }
                    self.audioCaptureSession = nil
                    self.audioFileOutput = nil
                    guard notifyUI, let fileURL = self.currentRecordingURL else { return }
                    let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
                    let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let recordedSec = max(0, Date().timeIntervalSinceReferenceDate - self.audioRecordStartTime)
                    self.sendJS(funcName: "window.onRecordState", payload: [
                        "recording": false,
                        "saved": sizeBytes > 44,
                        "mediaType": "audio",
                        "path": fileURL.path,
                        "fileName": fileURL.lastPathComponent,
                        "durationSec": recordedSec,
                        "sizeBytes": sizeBytes,
                        "status": sizeBytes > 44 ? "已保存录音：\(fileURL.lastPathComponent)" : "录音未写入数据"
                    ])
                }
            }
        }
    }

    private func findFFmpegPath() -> String? {
        for p in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    private func exportRecording(sourcePath: String, format: String) {
        let srcURL = URL(fileURLWithPath: sourcePath)
        guard FileManager.default.fileExists(atPath: srcURL.path) else {
            sendJS(funcName: "window.onExportState", payload: ["exporting": false, "ok": false, "status": "源文件不存在"])
            return
        }

        let fmt = format.lowercased()
        let baseName = srcURL.deletingPathExtension().lastPathComponent
        let defaultName = "\(baseName).\(fmt)"

        DispatchQueue.main.async {
            let prevLevel = self.window.level
            self.window.level = .normal
            NSApp.activate(ignoringOtherApps: true)

            let panel = NSSavePanel()
            panel.title = "导出为 \(fmt.uppercased())"
            panel.nameFieldStringValue = defaultName
            panel.directoryURL = srcURL.deletingLastPathComponent()
            if let ut = UTType(filenameExtension: fmt) {
                panel.allowedContentTypes = [ut]
            }

            panel.begin { [weak self] response in
                guard let self = self else { return }
                self.window.level = prevLevel
                NSApp.activate(ignoringOtherApps: true)
                self.window.makeKeyAndOrderFront(nil)
                self.window.makeFirstResponder(self.webView)

                guard response == .OK, let destURL = panel.url else { return }
                self.performExport(srcURL: srcURL, destURL: destURL, fmt: fmt)
            }
        }
    }

    private func performExport(srcURL: URL, destURL: URL, fmt: String) {
        sendJS(funcName: "window.onExportState", payload: [
            "exporting": true,
            "status": "⏳ 正在导出 \(destURL.lastPathComponent)..."
        ])

        let srcExt = srcURL.pathExtension.lowercased()
        // Case 1: Same container/format -> instant copy
        if srcExt == fmt {
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    if FileManager.default.fileExists(atPath: destURL.path) {
                        try FileManager.default.removeItem(at: destURL)
                    }
                    try FileManager.default.copyItem(at: srcURL, to: destURL)
                    self.sendJS(funcName: "window.onExportState", payload: [
                        "exporting": false,
                        "ok": true,
                        "path": destURL.path,
                        "fileName": destURL.lastPathComponent,
                        "status": "✅ 已导出：\(destURL.lastPathComponent)"
                    ])
                } catch {
                    self.sendJS(funcName: "window.onExportState", payload: [
                        "exporting": false,
                        "ok": false,
                        "status": "导出失败：\(error.localizedDescription)"
                    ])
                }
            }
            return
        }

        // Case 2: Native AVAssetExportSession for MP4 and M4A (off main thread!)
        if fmt == "mp4" || fmt == "m4a" {
            DispatchQueue.global(qos: .userInitiated).async {
                let asset = AVURLAsset(url: srcURL)
                let preset = (fmt == "m4a") ? AVAssetExportPresetAppleM4A : AVAssetExportPresetPassthrough
                let chosenPreset = AVAssetExportSession.exportPresets(compatibleWith: asset).contains(preset)
                    ? preset
                    : (fmt == "m4a" ? AVAssetExportPresetAppleM4A : AVAssetExportPresetHighestQuality)

                guard let exporter = AVAssetExportSession(asset: asset, presetName: chosenPreset) else {
                    self.sendJS(funcName: "window.onExportState", payload: ["exporting": false, "ok": false, "status": "无法创建导出会话"])
                    return
                }
                if FileManager.default.fileExists(atPath: destURL.path) {
                    try? FileManager.default.removeItem(at: destURL)
                }
                exporter.outputURL = destURL
                exporter.outputFileType = (fmt == "m4a") ? .m4a : .mp4
                exporter.shouldOptimizeForNetworkUse = true
                exporter.exportAsynchronously {
                    if exporter.status == .completed {
                        self.sendJS(funcName: "window.onExportState", payload: [
                            "exporting": false,
                            "ok": true,
                            "path": destURL.path,
                            "fileName": destURL.lastPathComponent,
                            "status": "✅ 已导出：\(destURL.lastPathComponent)"
                        ])
                    } else {
                        let errMsg = exporter.error?.localizedDescription ?? "未知错误"
                        self.sendJS(funcName: "window.onExportState", payload: [
                            "exporting": false,
                            "ok": false,
                            "status": "导出失败：\(errMsg)"
                        ])
                    }
                }
            }
            return
        }

        // Case 3: MP3 or video -> WAV via ffmpeg
        guard let ffmpegPath = findFFmpegPath() else {
            sendJS(funcName: "window.onExportState", payload: [
                "exporting": false,
                "ok": false,
                "status": "导出 \(fmt.uppercased()) 需要安装 ffmpeg（推荐改选 M4A / MP4 / WAV）"
            ])
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpegPath)
            var args = ["-y", "-i", srcURL.path]
            if fmt == "mp3" {
                args += ["-vn", "-c:a", "libmp3lame", "-b:a", "320k", destURL.path]
            } else if fmt == "wav" {
                args += ["-vn", "-c:a", "pcm_s16le", "-ar", "48000", destURL.path]
            } else {
                args += [destURL.path]
            }
            proc.arguments = args
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    self.sendJS(funcName: "window.onExportState", payload: [
                        "exporting": false,
                        "ok": true,
                        "path": destURL.path,
                        "fileName": destURL.lastPathComponent,
                        "status": "✅ 已导出：\(destURL.lastPathComponent)"
                    ])
                } else {
                    self.sendJS(funcName: "window.onExportState", payload: [
                        "exporting": false,
                        "ok": false,
                        "status": "ffmpeg 转码失败（退出码 \(proc.terminationStatus)）"
                    ])
                }
            } catch {
                self.sendJS(funcName: "window.onExportState", payload: [
                    "exporting": false,
                    "ok": false,
                    "status": "转码启动失败：\(error.localizedDescription)"
                ])
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        switch action {
        case "startDrag":
            if let event = NSApp.currentEvent {
                window.performDrag(with: event)
            }
        case "setAlpha":
            if let val = body["value"] as? Double {
                window.alphaValue = CGFloat(max(0.35, min(1.0, val)))
            }
        case "setStealth":
            if let on = body["value"] as? Bool {
                window.sharingType = on ? .none : .readOnly
            }
        case "toggleVoice":
            if let enable = body["value"] as? Bool {
                if enable {
                    requestAndStartVoice()
                } else {
                    stopAudioAndTask(notifyUI: true)
                }
            }
        case "saveScript":
            if let txt = body["text"] as? String {
                extractHints(from: txt)
                try? txt.write(to: scriptFileURL, atomically: true, encoding: .utf8)
            }
        case "focusEditor":
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        case "readClipboard":
            let clip = NSPasteboard.general.string(forType: .string) ?? ""
            sendJS(funcName: "window.onClipboardText", payload: clip)
        case "pickSrt":
            openSrtFilePicker()
        case "setCaptureMode":
            let mediaType = (body["mediaType"] as? String) ?? "audio"
            if mediaType == "video" {
                prepareCameraPreview()
            } else {
                teardownCameraSession()
            }
        case "setCameraPreview":
            if let visible = body["visible"] as? Bool {
                cameraPreviewVisible = visible
                DispatchQueue.main.async {
                    self.cameraPreviewView?.isHidden = !visible || (self.captureSession == nil)
                }
            }
        case "startRecording":
            let srtPath = body["srtPath"] as? String
            let mediaType = (body["mediaType"] as? String) ?? "audio"
            requestAndStartRecording(srtPath: srtPath, mediaType: mediaType)
        case "stopRecording":
            stopRecordingSession(notifyUI: true)
        case "revealFile":
            if let path = body["path"] as? String {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        case "listDevices":
            sendDeviceListToUI()
        case "selectVideoDevice":
            if let id = body["id"] as? String {
                selectVideoDevice(id: id)
            }
        case "selectAudioDevice":
            if let id = body["id"] as? String {
                selectAudioDevice(id: id)
            }
        case "selectVideoResolution":
            let key = body["key"] as? String
            let fps = (body["fps"] as? Int) ?? (body["fps"] as? NSNumber)?.intValue
            selectVideoResolution(key: key, fps: fps)
        case "setCameraMirror":
            if let val = body["value"] as? Bool {
                cameraPreviewMirrored = val
                UserDefaults.standard.set(val, forKey: cameraMirrorKey)
                DispatchQueue.main.async {
                    if let preview = self.cameraPreviewView,
                       let conn = preview.previewLayer.connection,
                       conn.isVideoMirroringSupported {
                        conn.automaticallyAdjustsVideoMirroring = false
                        conn.isVideoMirrored = val
                    }
                    self.sendDeviceListToUI()
                }
            }
        case "openAppleVideoEffects":
            openAppleVideoEffects()
        case "exportRecording":
            if let path = body["path"] as? String, let fmt = body["format"] as? String {
                exportRecording(sourcePath: path, format: fmt)
            }
        case "quit":
            beginGracefulShutdown(fromTerminateDelegate: false)
        default:
            break
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
