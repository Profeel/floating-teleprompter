import Cocoa
import WebKit
import Speech
import AVFoundation

class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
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

    override init() {
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        if exeURL.lastPathComponent == "MacOS" {
            self.baseDir = exeURL.deletingLastPathComponent().appendingPathComponent("Resources")
        } else {
            self.baseDir = exeURL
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
        window.minSize = NSSize(width: 520, height: 220)
        window.isMovableByWindowBackground = false

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "bridge")

        webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")

        window.contentView?.addSubview(webView)

        let htmlURL = baseDir.appendingPathComponent("ui.html")
        webView.loadFileURL(htmlURL, allowingReadAccessTo: baseDir)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let text = (try? String(contentsOf: scriptFileURL, encoding: .utf8))
            ?? "点击右上角「改词」粘贴你的口播脚本..."
        extractHints(from: text)
        sendJS(funcName: "window.loadScriptText", payload: text)
    }

    private func extractHints(from text: String) {
        var hints: Set<String> = ["AI", "Agent", "Obsidian", "Markdown", "GitHub", "MCP", "Skill"]
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && $0.count <= 24 }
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

    // MARK: - Voice-Follow Speech Recognition
    private func requestAndStartVoice() {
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

        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            sendJS(funcName: "window.onVoiceState", payload: [
                "active": false,
                "status": "系统语音识别暂不可用，请检查系统听写设置"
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
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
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

        // Watchdog: recycle smoothly if user speaks for 3.5s without recognizer output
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
        case "quit":
            stopAudioAndTask(notifyUI: false)
            NSApp.terminate(nil)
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
