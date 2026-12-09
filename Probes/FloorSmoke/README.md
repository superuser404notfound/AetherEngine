# Floor smoke test

Plays a VP9 and an H.264 clip through the engine on the iOS 17.5 and tvOS 17.5 simulators and
passes when both reach `.playing` with their clock moving.

```bash
Scripts/floor-smoke.sh ios     # or tvos; a second argument picks another runtime version
```

**Why it exists.** The package's floor is iOS / tvOS 17.4 and macOS 14.4. Every build checks the code
against it, so a call that needs a newer OS without an `#available` check does not compile. But CI
runs on a current OS, so the branches taken below 18 never execute there: `BlockingWork` without a
task executor, the layer's video renderer on 17. This runs them once a week
(`.github/workflows/floor-smoke.yml`) and before each release.

**What it does not cover.**

- The native AVPlayer path. The Simulator has no hardware video decoders, so even H.264 plays on the
  software path there.
- macOS 14. Xcode 27 does not run on it.
- Anything a real iPad or Apple TV on 17 would do differently from the Simulator.

**How it runs.** The script installs the runtime through `xcodes` (Homebrew) when it is missing,
because Xcode 27 no longer offers 17.x runtimes. It generates the clips with `ffmpeg`, builds the app
in `App/` at a 17.4 deployment target and copies the clips into its Documents folder. The app logs
`SMOKE` lines to stderr and exits 0 or 1. Work files go to `.build/floor-smoke-<platform>/`.

The project is generated from `project.yml` (`xcodegen generate --spec project.yml` in this folder)
and committed, so running the probe needs Xcode and nothing else.

**After a local run.** The runtime stays installed (`xcrun simctl runtime list`). Remove it with
`xcrun simctl runtime delete <id>`. Every `simctl runtime add` also leaves a copy of the image in
`/Library/Developer/CoreSimulator/Cryptex/Images/Inbox/` that the delete does not touch (measured on
Xcode 27: 7.3 GB for iOS, 3.7 GB for tvOS, a failed add included). Only root can remove it:
`sudo rm -f /Library/Developer/CoreSimulator/Cryptex/Images/Inbox/*.dmg`. A CI runner is thrown away
after the job, so this matters only on your own Mac.
