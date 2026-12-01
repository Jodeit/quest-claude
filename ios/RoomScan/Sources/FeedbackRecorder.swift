import AVFoundation
import CoreImage
import Foundation
import ReplayKit
import Speech
import UIKit

/// A feedback session: what the person scanning saw, what the app was doing and what they said, on
/// one timeline, so the app's UX can be looked at moment by moment afterwards. Off unless Settings
/// turns it on.
///
/// In Documents/Feedback/<started>-<room>/ (visible in the Files app):
/// - timeline.jsonl: one JSON object a line, `t` seconds from the start and `kind`: start (device,
///   iOS, app build), screen (the app's screen saved), phase, hint, coverage, stop, tap, photo,
///   note (what was said, transcribed on the phone, and its audio), error, end.
/// - screens/<t>.jpg: the app's own screen about once a second (iOS asks once to allow it; with a
///   no the rest is still recorded).
/// - notes/<t>.m4a: each hold-to-talk note.
///
/// With a roomscan server set, the session also streams there as it records (timeline lines every
/// couple of seconds, screens and notes as they're made), where a Claude connected to the server can
/// follow it (feedback_timeline, feedback_screen). The local copy is always complete; what doesn't
/// reach the server (no network) stays queued, and old screens are let go if the queue grows.
@MainActor
final class FeedbackRecorder: ObservableObject {
    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Feedback", isDirectory: true)
    }

    let folder: URL
    private let started = Date()
    private var log: FileHandle?
    private var lastHint: String??
    private var lastCoverage: String?
    private var lastCoverageTime = Date.distantPast
    private var lastStop: String?
    @Published private(set) var screensAllowed: Bool?
    @Published private(set) var screenCount = 0
    @Published private(set) var listening = false
    @Published private(set) var heard = ""
    @Published private(set) var noteCount = 0
    private let screens = ScreenGrabber()
    private var note: VoiceNote?
    private let client: ServerClient?
    private var outbox: [[String: Any]] = []
    private var files: [(kind: String, name: String)] = []
    private var liveTask: Task<Void, Never>?
    /// Streaming to the server: nil without one, true while sends get through.
    @Published private(set) var live: Bool?

    var sessionID: String { folder.lastPathComponent }

    init(room: String, client: ServerClient? = nil) {
        self.client = client
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let safe = room.replacingOccurrences(of: "[^A-Za-z0-9]+", with: "-", options: .regularExpression)
        folder = Self.root.appendingPathComponent("\(stamp.string(from: started))-\(safe)", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: folder.appendingPathComponent("screens"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: folder.appendingPathComponent("notes"), withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("timeline.jsonl")
        fm.createFile(atPath: url.path, contents: nil)
        log = try? FileHandle(forWritingTo: url)
        let info = Bundle.main.infoDictionary ?? [:]
        if client != nil {
            live = false
            liveTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    await self?.flush()
                }
            }
        }
        event("start", ["room": room, "device": Self.model(), "ios": UIDevice.current.systemVersion,
                        "app": "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))",
                        "screen": "\(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height))"])
    }

    var elapsed: Double { Date().timeIntervalSince(started) }

    /// One line on the timeline.
    func event(_ kind: String, _ fields: [String: Any] = [:]) {
        var line = fields
        line["t"] = (elapsed * 10).rounded() / 10
        line["kind"] = kind
        guard JSONSerialization.isValidJSONObject(line),
              let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        log?.write(data + Data("\n".utf8))
        if client != nil {
            outbox.append(line)
            if outbox.count > 5000 { outbox.removeFirst(outbox.count - 5000) }
        }
    }

    /// Sends what's waiting: the timeline lines, then a few files (screens, newest kept when behind).
    private func flush() async {
        guard let client else { return }
        if !outbox.isEmpty {
            let batch = outbox
            outbox = []
            do {
                try await client.feedbackEvents(sessionID, batch)
                live = true
            } catch {
                outbox = batch + outbox
                live = false
                return
            }
        }
        // Screens arrive once a second; when the network falls behind, the oldest go unsent (they're
        // still in the local session and its zip).
        let screens = files.filter { $0.kind == "screens" }
        if screens.count > 30 {
            let drop = Set(screens.prefix(screens.count - 30).map(\.name))
            files.removeAll { $0.kind == "screens" && drop.contains($0.name) }
        }
        for _ in 0..<4 {
            guard let f = files.first,
                  let data = try? Data(contentsOf: folder.appendingPathComponent(f.kind).appendingPathComponent(f.name)) else {
                if !files.isEmpty { files.removeFirst() }
                continue
            }
            do {
                try await client.feedbackFile(sessionID, kind: f.kind, name: f.name, data: data)
                files.removeFirst()
                live = true
            } catch {
                live = false
                return
            }
        }
    }

    // MARK: what the app was doing (only changes are written)

    func hint(_ text: String?) {
        guard lastHint != .some(text) else { return }
        lastHint = .some(text)
        event("hint", ["text": text ?? NSNull()])
    }

    func coverage(_ s: CoverageSnapshot) {
        let walls = s.walls.map { Int(($0.fraction * 100).rounded()) }
        let key = "\(Int(s.overall * 100))|\(walls)|\(s.weakWalls)"
        // At most every 3 seconds: coverage creeps up continuously while scanning.
        guard key != lastCoverage, Date().timeIntervalSince(lastCoverageTime) > 3 else { return }
        lastCoverage = key
        lastCoverageTime = Date()
        var f: [String: Any] = ["overall": Int((s.overall * 100).rounded()), "walls": walls, "weak": s.weakWalls, "label": s.label]
        if let floor = s.floorNear { f["floorNear"] = Int((floor * 100).rounded()) }
        if let h = s.hint { f["hint"] = h }
        event("coverage", f)
    }

    func stop(_ p: StopProgress?) {
        let key = p.map { "\($0.id)|\($0.percent)|\($0.up)|\($0.down)" } ?? "none"
        guard key != lastStop else { return }
        lastStop = key
        if let p {
            event("stop", ["id": p.id, "percent": p.percent, "up": p.up, "down": p.down, "complete": p.complete])
        } else {
            event("stop", ["id": NSNull()])
        }
    }

    // MARK: the screen

    func startScreens() {
        screens.start(into: folder.appendingPathComponent("screens"), clock: started) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case let .saved(file, t):
                    self.screenCount += 1
                    if self.client != nil { self.files.append(("screens", file)) }
                    self.event("screen", ["file": "screens/\(file)", "at": t])
                case let .started(ok, error):
                    self.screensAllowed = ok
                    self.event(ok ? "screens on" : "screens off", error.map { ["error": $0] } ?? [:])
                }
            }
        }
    }

    // MARK: hold-to-talk notes

    func beginNote() {
        guard note == nil else { return }
        let t = elapsed
        let file = String(format: "notes/%07.1f.m4a", t)
        heard = ""
        listening = true
        let n = VoiceNote(url: folder.appendingPathComponent(file)) { [weak self] text in
            Task { @MainActor in self?.heard = text }
        }
        note = n
        Task {
            if let error = await n.start() {
                event("error", ["where": "note", "message": error])
                listening = false
                note = nil
            } else {
                event("note start", ["file": file])
            }
        }
    }

    func endNote() {
        guard let n = note else { return }
        note = nil
        listening = false
        let file = n.url.lastPathComponent
        Task {
            let result = await n.finish()
            noteCount += 1
            if client != nil { files.insert(("notes", file), at: 0) }  // notes before screens
            event("note", ["text": result.text, "file": "notes/\(file)", "seconds": (result.seconds * 10).rounded() / 10])
            heard = ""
        }
    }

    // MARK: ending

    func finish() {
        if note != nil { endNote() }
        screens.stop()
        event("end", ["screens": screenCount, "notes": noteCount])
        try? log?.close()
        log = nil
        // One last send of what's waiting (the note just finished may still be writing its words).
        liveTask?.cancel()
        if client != nil {
            Task { [self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                for _ in 0..<10 where !outbox.isEmpty || !files.isEmpty {
                    await flush()
                    if live == false { break }
                }
            }
        }
    }

    /// The finished sessions, newest first.
    static func sessions() -> [URL] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("timeline.jsonl").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// A session zipped to send (iOS zips a folder that's read "for uploading").
    static func zip(_ dir: URL) throws -> URL {
        var made: URL?
        var failure: Error?
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &coordError) { zip in
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-\(dir.lastPathComponent).zip")
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: zip, to: dest)
                made = dest
            } catch { failure = error }
        }
        if let coordError { throw coordError }
        if let failure { throw failure }
        guard let made else { throw CocoaError(.fileWriteUnknown) }
        return made
    }

    /// "iPhone16,1"-style model id.
    private static func model() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// The app's own screen, a frame about once a second, as small JPEGs, through ReplayKit's in-app
/// capture (it captures this app's windows, the camera view included; nothing else on the phone).
final class ScreenGrabber {
    enum Result { case started(Bool, String?), saved(String, Double) }

    private let lock = NSLock()
    private var last: TimeInterval = 0
    private var busy = false
    private let queue = DispatchQueue(label: "feedback.screens", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])

    func start(into dir: URL, clock: Date, report: @escaping (Result) -> Void) {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else { report(.started(false, "screen capture isn't available")); return }
        recorder.isMicrophoneEnabled = false
        recorder.startCapture(handler: { [weak self] buffer, type, error in
            guard let self, error == nil, type == .video else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.lock.lock()
            let due = !self.busy && now - self.last >= 1
            if due { self.busy = true; self.last = now }
            self.lock.unlock()
            guard due, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
            let t = Date().timeIntervalSince(clock)
            let image = CIImage(cvPixelBuffer: pixels)
            self.queue.async {
                defer { self.lock.lock(); self.busy = false; self.lock.unlock() }
                let scale = 540 / Swift.max(1, image.extent.width)
                let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
                guard let jpeg = self.context.jpegRepresentation(of: small, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                                 options: [quality: 0.6]) else { return }
                let name = String(format: "%07.1f.jpg", t)
                if (try? jpeg.write(to: dir.appendingPathComponent(name))) != nil { report(.saved(name, (t * 10).rounded() / 10)) }
            }
        }, completionHandler: { error in
            report(.started(error == nil, error?.localizedDescription))
        })
    }

    func stop() {
        let recorder = RPScreenRecorder.shared()
        if recorder.isRecording { recorder.stopCapture { _ in } }
    }
}

/// One hold-to-talk note: the audio to a file and, as it's said, the words (on the phone when it
/// can; Apple's servers otherwise, as with any dictation).
final class VoiceNote {
    let url: URL
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var text = ""
    private var startedAt = Date()
    private let onText: (String) -> Void

    init(url: URL, onText: @escaping (String) -> Void) {
        self.url = url
        self.onText = onText
    }

    /// Nil when listening, else why not.
    func start() async -> String? {
        guard await AVAudioApplication.requestRecordPermission() else { return "microphone not allowed" }
        let speech = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
                                                               AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000])
            if speech == .authorized, let recognizer = SFSpeechRecognizer(), recognizer.isAvailable {
                let r = SFSpeechAudioBufferRecognitionRequest()
                r.shouldReportPartialResults = true
                if recognizer.supportsOnDeviceRecognition { r.requiresOnDeviceRecognition = true }
                request = r
                task = recognizer.recognitionTask(with: r) { [weak self] result, _ in
                    guard let self, let result else { return }
                    self.text = result.bestTranscription.formattedString
                    self.onText(self.text)
                }
            }
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
                self?.request?.append(buffer)
                try? self?.file?.write(from: buffer)
            }
            engine.prepare()
            try engine.start()
            startedAt = Date()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Stops listening and waits a moment for the last words.
    func finish() async -> (text: String, seconds: Double) {
        let seconds = Date().timeIntervalSince(startedAt)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        request?.endAudio()
        try? await Task.sleep(nanoseconds: 700_000_000)
        task?.cancel()
        file = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return (text, seconds)
    }
}
