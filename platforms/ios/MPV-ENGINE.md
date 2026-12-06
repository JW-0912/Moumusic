# mpv playback engine (iOS)

iOS plays through **mpv (libmpv)** instead of AVPlayer. macOS still uses
AVPlayer; the two engines are selected with `#if os(iOS)` in
`Sources/Kumone/Core/Player/PlayerService.swift`.

## Why

AVPlayer seeks a streamed FLAC by estimating byte offsets, so dragging the
progress bar or tapping a lyric line lands on the wrong audio and the lyrics
drift. mpv demuxes the stream itself and seeks exactly (`seek … absolute+exact`,
`hr-seek=yes`), which fixes it.

## Files

- `Sources/Kumone/Core/Player/MPVEngine.swift` — the libmpv wrapper. It
  keeps an AVPlayer-shaped surface (`play`/`pause`/`volume`/`rate`/`seek`/
  `currentTime`/`duration`/`timeControlStatus`) so `PlayerService` only
  branches where the engines genuinely differ. Audio only (`video=no`).
- `Sources/Kumone/Core/Player/PlayerService.swift` — engine swap, exact
  seeks in `drainSeek`, quality verification from mpv audio parameters
  (`MPVAudioParams` → `StreamFacts`) instead of `AVAssetTrack`, Bilibili
  listen mode hands mpv the raw DASH audio URL (mpv demuxes fragmented MP4
  natively; the AVPlayer HLS shim is macOS-only now).
- `Sources/Kumone/Core/Player/MoumusicEqualizer.swift` —
  `mpvAudioFilters()` renders the user's EQ as mpv `af` filters (native
  `equalizer` per band + `volume` preamp), re-applied live on any change.
- `Package.swift` — MPVKit (prebuilt libmpv XCFrameworks, LGPL) as an
  iOS-only dependency, vendored locally at `Vendor/MPVKit` (see below).
  `Package.resolved` is left for SPM to update on the next build.
- `Vendor/MPVKit/Package.swift` — trimmed local copy of mpvkit/MPVKit
  1.0.0: same 28 prebuilt XCFrameworks, but NO dummy C targets. Upstream
  wraps the libraries in `_MPVKit`/`_FFmpeg` targets that are just an empty
  `dummy.c`; Xcode 26's Swift Build runs a `RegisterExecutionPolicyException`
  task on the relocatable `.o` those targets produce, and that task throws,
  failing the build (swift-build PR #1254 fixes it only in newer toolchains).
  The system frameworks/libs upstream linked from those targets are now
  linked by `KumoneCore` (`Package.swift` linkerSettings) instead.

## Behaviour notes

- Spectrum: mpv has no AVFoundation audio tap, so on iOS the spectrum
  always uses the existing decorative animation (`markUntappable`).
- Quality labels, preview detection, lyric realignment and the diagnostic
  log work the same as before, reading mpv's `audio-*` properties and
  `duration` instead of an `AVAssetTrack`.
- Nothing else changed: queue, lyrics, LX sources, Now Playing and the
  bundle ID are untouched.
