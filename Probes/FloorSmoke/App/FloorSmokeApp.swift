import AetherEngine
import Foundation
import SwiftUI

// Plays every clip in Documents/ for a few seconds and exits 0 when each one reached .playing with
// its clock moving, 1 otherwise. Scripts/floor-smoke.sh copies the clips in and reads the
// `SMOKE` lines from stderr (stdout is block-buffered when it is not a terminal).
@main
struct FloorSmokeApp: App {
    var body: some Scene { WindowGroup { SmokeView() } }
}

struct SmokeView: View {
    @State private var engine: AetherEngine?

    var body: some View {
        Group {
            if let engine { AetherPlayerSurface(engine: engine) } else { Color.black }
        }
        .ignoresSafeArea()
        .task { await run() }
    }

    private func run() async {
        say("os=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let clips = ((try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["webm", "mkv", "mp4"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !clips.isEmpty else { return finish(false, "no clips in \(docs.path)") }

        let player: AetherEngine
        do { player = try AetherEngine() } catch { return finish(false, "engine init: \(error)") }
        engine = player

        var passed = true
        for clip in clips {
            let name = clip.lastPathComponent
            do {
                try await player.load(url: clip)
            } catch {
                say("clip=\(name) FAIL load: \(error)")
                passed = false
                continue
            }
            // 2 s of clock inside 20 s: generous for a cold simulator, far below the clip length.
            var reached = false
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(500))
                if player.errorInfo != nil { break }
                if player.state == .playing && player.currentTime >= 2 { reached = true; break }
            }
            let line = "clip=\(name) backend=\(player.playbackBackend) state=\(player.state) "
                + "time=\(String(format: "%.2f", player.currentTime)) error=\(String(describing: player.errorInfo))"
            say((reached ? "ok " : "FAIL ") + line)
            passed = passed && reached
        }
        player.stop()
        finish(passed, passed ? "every clip played" : "a clip did not play")
    }

    private func finish(_ passed: Bool, _ reason: String) {
        say("RESULT \(passed ? "PASS" : "FAIL") \(reason)")
        exit(passed ? 0 : 1)
    }
}

private func say(_ line: String) {
    FileHandle.standardError.write(Data("SMOKE \(line)\n".utf8))
}
