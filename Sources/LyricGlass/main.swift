import AppKit
import LyricsCore
import PlaybackKit

func argument(_ flag: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: flag), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

if CommandLine.arguments.contains("--check-lyrics") {
    // Metadata-only diagnostics: never print or upload lyric contents.
    let title = argument("--title") ?? "Yellow"
    let artist = argument("--artist") ?? "Coldplay"
    let album = argument("--album") ?? "Parachutes"
    guard let duration = Double(argument("--duration") ?? "266"), duration.isFinite, duration > 0 else {
        fputs("--duration must be a positive number of seconds\n", stderr); exit(2)
    }
    let selected = argument("--source")
    guard selected == nil || selected == "all" || LyricsSource(rawValue: selected!) != nil else {
        fputs("--source must be all, lrclib, netease, qq, kugou or lrcmux\n", stderr); exit(2)
    }
    Task {
        do {
            let started = ProcessInfo.processInfo.systemUptime
            let cache = argument("--cache-dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
            let sources = selected.flatMap(LyricsSource.init(rawValue:)).map { [$0] } ?? LyricsSource.allCases
            let song = Song(id: "probe:\(title):\(artist)", title: title, artist: artist, album: album, duration: duration)
            let provider = LyricsProvider(cacheDirectory: cache, sources: sources)
            let record = try await provider.fetch(song: song, forceReload: CommandLine.arguments.contains("--fresh"))
            let count = LyricsTimeline(lrc: record.syncedLyrics ?? "").lines.count
            let output: [String: Any] = ["title": record.trackName, "artist": record.artistName, "album": record.albumName ?? "",
                "duration": record.duration, "source": record.sourceKind.rawValue, "upstream": record.upstreamSource ?? "", "cached": record.cached,
                "synced": record.hasSyncedLyrics, "timed_lines": count,
                "elapsed_ms": Int((ProcessInfo.processInfo.systemUptime - started) * 1000)]
            let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
            print(String(data: data, encoding: .utf8)!)
            exit(record.hasSyncedLyrics ? 0 : 2)
        } catch { fputs("Lyrics check failed: \(error.localizedDescription)\n", stderr); exit(1) }
    }
    dispatchMain()
} else if CommandLine.arguments.contains("--diagnose-spotify") || CommandLine.arguments.contains("--diagnose-player") {
    let selected = CommandLine.arguments.contains("--diagnose-spotify") ? "spotify" : argument("--player") ?? "auto"
    guard let mode = PlaybackMode(rawValue: selected),
          let watch = Double(argument("--watch") ?? "0"), watch.isFinite, (0...120).contains(watch) else {
        fputs("Use --player auto|spotify|apple-music and --watch 0...120 seconds\n", stderr); exit(2)
    }
    let monitor = PlaybackMonitor()
    let outputFlag = CommandLine.arguments.firstIndex(of: "--output")
    let output = outputFlag.flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil }
    func diagnose() {
      let result: [String: Any]
      let update = monitor.poll(mode: mode)
      let selectedPlayer = update.player?.rawValue ?? mode.rawValue
      do {
        let sample = try update.result.get()
        result = ["ok": true, "mode": mode.rawValue, "player": selectedPlayer, "title": sample.song?.title ?? "", "artist": sample.song?.artist ?? "",
                  "album": sample.song?.album ?? "", "duration": sample.song?.duration ?? 0,
                  "position": sample.position, "playing": sample.playing]
      } catch { result = ["ok": false, "mode": mode.rawValue, "player": selectedPlayer, "error": error.localizedDescription] }
      let data = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
      if let output { try? data.write(to: URL(fileURLWithPath: output)) }
      print(String(data: data, encoding: .utf8)!)
      fflush(stdout)
    }
    diagnose()
    if watch > 0 {
        let timer = Timer(timeInterval: 1, repeats: true) { _ in diagnose() }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.run(until: Date().addingTimeInterval(watch))
        timer.invalidate()
    }
} else {
    let app = NSApplication.shared
    // LaunchServices may start a second copy when the development bundle and installed
    // bundle live at different paths. Only one host may open history or claim hotkeys.
    if let id = Bundle.main.bundleIdentifier,
       let host = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: {
           $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
               && ($0.launchDate ?? .distantPast) <= (NSRunningApplication.current.launchDate ?? Date())
       }) {
        host.activate(options: [])
        exit(0)
    }
    UserDefaults.standard.addSuite(named: "ai.yufan.lyricglass.prototype")
    UserDefaults.standard.addSuite(named: "ai.yufan.speech")
    MainActor.assumeIsolated {
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
