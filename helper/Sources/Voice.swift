import AppKit
import Speech

/// Turns a spoken recording from the phone into text, on this Mac.
/// English only, through Apple's own recognizer running on the device: about half a second, and the
/// audio never leaves the Mac. (An earlier version also offered other languages through Whisper;
/// that path took up to a minute, so it was removed.)
enum Voice {
    private static let queue = DispatchQueue(label: "telehand.voice")

    private static func firstExecutable(_ paths: [String]) -> String? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static let ffmpeg = firstExecutable(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"])

    private static var appleAllowed: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    /// Asks macOS for Speech Recognition once. Shows the system prompt the first time.
    static func requestPermission() {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return }
        SFSpeechRecognizer.requestAuthorization { status in
            log("speech recognition permission: \(status == .authorized ? "allowed" : "not allowed")")
        }
    }

    private static var onDevice: Bool {
        SFSpeechRecognizer(locale: Locale(identifier: "en-US"))?.supportsOnDeviceRecognition ?? false
    }

    /// What `hello` tells the phone about voice.
    static func info() -> [String: Any] {
        let english = [["id": "en-US", "name": "English"]]
        guard appleAllowed else {
            return ["ready": false, "langs": english,
                    "why": "Speech Recognition is not allowed for \(Identity.name) on the Mac. Turn it on in System Settings, Privacy & Security, Speech Recognition."]
        }
        guard onDevice else {
            return ["ready": false, "langs": english, "why": "This Mac cannot turn English speech into text by itself yet. Open System Settings, Keyboard, Dictation once so it downloads English."]
        }
        return ["ready": true, "langs": english]
    }

    /// `stillWanted` is asked just before the work starts, so recordings from a phone that has gone are skipped.
    static func transcribe(_ data: Data, mime: String, lang: String, stillWanted: @escaping () -> Bool = { true },
                           done: @escaping (_ text: String?, _ error: String?) -> Void) {
        queue.async {
            guard stillWanted() else { return }
            let started = Date()
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("telehand-voice-\(UUID().uuidString)", isDirectory: true)
            let finish: (String?, String?) -> Void = { text, error in
                try? FileManager.default.removeItem(at: dir)
                done(text, error)
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let ext = mime.contains("webm") ? "webm" : mime.contains("ogg") ? "ogg" : mime.contains("wav") ? "wav" : "m4a"
                let input = dir.appendingPathComponent("in.\(ext)")
                try data.write(to: input)
                let wav = dir.appendingPathComponent("speech.wav")
                guard convert(input, to: wav) else { finish(nil, "The Mac could not read that recording."); return }

                let converted = Date()
                guard appleAllowed, onDevice else { finish(nil, "Speech recognition is not available on the Mac right now."); return }
                apple(wav, locale: "en-US") { text, error in
                    let took = Date().timeIntervalSince(started), heard = Date().timeIntervalSince(converted)
                    log(String(format: "voice: %d KB recording, %.1f s in all (%.1f s listening), %@", data.count / 1024, took, heard,
                               text.map { "\($0.count) characters of text" } ?? "failed"))
                    if let text { finish(text, nil) }
                    else { finish(nil, error ?? "The Mac could not understand that. Try again.") }
                }
            } catch {
                finish(nil, "The Mac could not save that recording.")
            }
        }
    }

    /// Words the recognizer should expect: the names of the apps that are open, plus the person's own
    /// list in the app's Application Support folder, vocabulary.txt (one word or phrase per line).
    private static func vocabulary() -> [String] {
        var words = DispatchQueue.main.sync {
            NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap { $0.localizedName }
        }
        let file = Identity.supportDir.appendingPathComponent("vocabulary.txt")
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            words += text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        }
        var seen = Set<String>()
        return Array(words.filter { seen.insert($0.lowercased()).inserted }.prefix(300))
    }

    // MARK: Steps

    /// Runs a tool and waits for it, with a time limit. Returns its exit status, or nil if it had to be stopped.
    private static func run(_ tool: String, _ args: [String], limit: TimeInterval, env: [String: String]? = nil) -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if let env { p.environment = env }
        let finished = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in finished.signal() }
        do { try p.run() } catch { return nil }
        if finished.wait(timeout: .now() + limit) == .timedOut {
            p.terminate()
            return nil
        }
        return p.terminationStatus
    }

    /// Any recording to 16 kHz mono WAV, which both recognizers read.
    private static func convert(_ input: URL, to wav: URL) -> Bool {
        if let ffmpeg, run(ffmpeg, ["-nostdin", "-loglevel", "error", "-y", "-i", input.path, "-ac", "1", "-ar", "16000", "-t", "75", wav.path], limit: 15) == 0 {
            return true
        }
        // Without ffmpeg, macOS can still convert AAC, which is what Safari on iPhone and Chrome on Android record.
        return run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", input.path, wav.path], limit: 15) == 0
    }

    private static func apple(_ wav: URL, locale: String, done: @escaping (String?, String?) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
            done(nil, "Speech recognition is not available on the Mac right now."); return
        }
        let request = SFSpeechURLRecognitionRequest(url: wav)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.contextualStrings = vocabulary()   // the person's own words: app names, project names
        guard recognizer.supportsOnDeviceRecognition else { done(nil, nil); return }
        request.requiresOnDeviceRecognition = true   // keep the audio on this Mac
        var answered = false
        let lock = NSLock()
        let once: (String?, String?) -> Void = { text, error in
            lock.lock(); defer { lock.unlock() }
            guard !answered else { return }
            answered = true
            // Answer straight away, off the voice queue, so a quick English answer never waits behind a slow job.
            DispatchQueue.global(qos: .userInitiated).async { done(text, error) }
        }
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                once(result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines), nil)
            } else if let error {
                let ns = error as NSError
                // Silence is not a failure: it is an empty answer.
                if ns.domain == "kAFAssistantErrorDomain", [1110, 203].contains(ns.code) { once("", nil) }
                else { once(nil, "The Mac could not understand that recording.") }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 12) {
            task.cancel()
            once(nil, "Turning the recording into text took too long.")
        }
    }
}
