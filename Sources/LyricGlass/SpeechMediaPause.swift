import AppKit
import Darwin
import PlaybackKit

/// Restore only media whose identity and paused playhead still match this recording.
enum SpeechMediaPause {
    typealias Resume = @Sendable () async -> Void
    typealias Sample = @Sendable (DesktopPlayer) async throws -> PlaybackSample

    struct Interruption {
        var actions: [Resume] = []
        var failures: [String] = []
        func restore() async {
            await withTaskGroup(of: Void.self) { group in
                for action in actions { group.addTask { await action() } }
            }
        }
    }

    private static let quickTime = "com.apple.QuickTimePlayerX"
    private static let tv = "com.apple.TV"
    private static let browsers = ["com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac",
                                   "com.brave.Browser", "com.google.Chrome.canary", "company.thebrowser.Browser"]

    // The system's now-playing target can be a browser, podcast or third-party media player.
    // Resolve the optional framework at runtime, without reading any now-playing metadata.
    private static let sendPause: (() -> Bool)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
        let send = unsafeBitCast(symbol, to: SendCommand.self)
        return { send(1, nil) } // kMRPause
    }()

    private static func hasAudioOutput(_ bundle: String) -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        return (try? PetAudioReaction.outputProcesses(bundleID: bundle)).map { !$0.isEmpty }
    }

    private static func browserCommand(safari: Bool, token: UUID, resume: Bool) -> String {
        // Do not inspect URLs, page text or account data. Ignore live MediaStreams (e.g. calls).
        let key = "Symbol.for('lyricglass." + token.uuidString + "')"
        let action = resume
            ? "const m=e[k];delete e[k];if(m&&e.paused&&!e.ended&&e.currentSrc===m.src&&Math.abs(e.currentTime-m.pos)<1)e.play().catch(()=>{})"
            : "if(!e.paused&&!e.ended&&!e.srcObject){e.pause();e[k]={src:e.currentSrc,pos:e.currentTime}}"
        let js = "(()=>{const k=\(key);const p=w=>{try{for(const e of w.document.querySelectorAll('audio,video')){\(action)}for(let i=0;i<w.frames.length;i++)p(w.frames[i])}catch{}};p(window);return true})()"
        let command = safari ? "do JavaScript \"\(js)\" in t" : "execute t javascript \"\(js)\""
        return """
        set okCount to 0
        set lastFailure to 0
        repeat with w in windows
            repeat with t in tabs of w
                try
                    \(command)
                    set okCount to okCount + 1
                on error number n
                    set lastFailure to n
                    if n is -1743 then error number n
                end try
            end repeat
        end repeat
        if okCount is 0 and lastFailure is not 0 then error number lastFailure
        """
    }

    @discardableResult private static func perform(_ body: String, bundle: String) async throws -> String {
        try Task.checkCancellation()
        // A separate interpreter keeps slow or unresponsive automation off the UI thread.
        // Identifiers and script text come exclusively from the fixed lists above.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", """
        if application id "\(bundle)" is running then
            with timeout of 1 second
                tell application id "\(bundle)"
                    \(body)
                end tell
            end timeout
        end if
        """]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        defer { if task.isRunning { task.terminate() } }
        let deadline = ContinuousClock.now + .seconds(2)
        while task.isRunning {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw SpeechError("播放器响应超时") }
            try await Task.sleep(for: .milliseconds(15))
        }
        guard task.terminationStatus == 0 else { throw SpeechError("播放器未接受暂停指令") }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func pauseApp(bundle: String, pid: pid_t, sample: @escaping Sample) async throws -> Resume? {
        let sameProcess: @Sendable () -> Bool = {
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundle
        }
        if let player = DesktopPlayer.allCases.first(where: { $0.bundleIdentifier == bundle }) {
            let before = try? await sample(player)
            try PlayerController().perform(.pause, on: player)
            guard let before, before.playing, let song = before.song else { return nil }
            let paused = try? await sample(player)
            let position = paused.flatMap { $0.song?.id == song.id ? $0.position : nil } ?? before.position
            return {
                guard sameProcess(), let current = try? await sample(player),
                      !current.playing, current.song?.id == song.id,
                      abs(current.position - position) < 1.5 else { return }
                try? PlayerController().perform(.play, on: player)
            }
        }

        if browsers.contains(bundle) {
            if hasAudioOutput(bundle) == false { return nil }
            let token = UUID(), safari = bundle == "com.apple.Safari"
            try await perform(browserCommand(safari: safari, token: token, resume: false), bundle: bundle)
            return {
                guard sameProcess() else { return }
                _ = try? await perform(browserCommand(safari: safari, token: token, resume: true), bundle: bundle)
            }
        }

        // Keep only window IDs / persistent IDs and positions, never paths or titles.
        let pause = bundle == quickTime ? """
        set resultText to ""
        repeat with w in windows
            if exists document of w then
                set d to document of w
                if playing of d and file of d is not missing value then
                    set windowID to id of w
                    stop d
                    set resultText to resultText & windowID & ":" & (round ((current time of d) * 1000)) & linefeed
                end if
            end if
        end repeat
        return resultText
        """ : """
        if player state is not playing then return ""
        pause
        return (persistent ID of current track as text) & ":" & (round (player position * 1000))
        """
        let records = try await perform(pause, bundle: bundle)
        let commands = records.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let fields = line.split(separator: ":")
            guard fields.count == 2, let ms = Int(fields[1]), ms >= 0 else { return nil }
            if bundle == quickTime, let id = Int(fields[0]) {
                return """
                if exists window id \(id) then
                    set d to document of window id \(id)
                    if not playing of d and current time of d > (\(ms) / 1000 - 1) and current time of d < (\(ms) / 1000 + 1) then play d
                end if
                """
            }
            guard bundle == tv, fields[0].allSatisfy(\.isHexDigit) else { return nil }
            return "if player state is paused and persistent ID of current track is \"\(fields[0])\" and player position > (\(ms) / 1000 - 1) and player position < (\(ms) / 1000 + 1) then play"
        }
        guard !commands.isEmpty else { return nil }
        return {
            guard sameProcess() else { return }
            _ = try? await perform(commands.joined(separator: "\n"), bundle: bundle)
        }
    }

    static func pause(sample: @escaping Sample) async -> Interruption {
        let apps = NSWorkspace.shared.runningApplications
        let targets = Set([quickTime, tv] + browsers + DesktopPlayer.allCases.map(\.bundleIdentifier))
        var result = Interruption()
        await withTaskGroup(of: (Resume?, String?).self) { group in
            for app in apps {
                guard let bundle = app.bundleIdentifier, targets.contains(bundle) else { continue }
                let pid = app.processIdentifier, name = app.localizedName ?? bundle
                group.addTask {
                    do { return (try await pauseApp(bundle: bundle, pid: pid, sample: sample), nil) }
                    catch { return (nil, hasAudioOutput(bundle) == false ? nil : name) }
                }
            }
            for await (action, failure) in group {
                if let action { result.actions.append(action) }
                if let failure { result.failures.append(failure) }
            }
        }
        // Capture targeted players first: a global pause would erase their prior playing state.
        _ = sendPause?()
        return result
    }
}
