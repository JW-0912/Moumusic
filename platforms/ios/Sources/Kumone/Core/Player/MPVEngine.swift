#if os(iOS)
import AVFoundation
import Combine
import Foundation
import Libmpv

/// Audio format facts for the file mpv is playing.
///
/// Mirrors the subset of `AVAssetTrack` data `PlayerService` uses to verify
/// the served quality tier (codec, sample rate, channels, bit depth, data
/// rate), read from mpv's `audio-*` properties instead of AVFoundation.
struct MPVAudioParams {
    var codecName: String = ""
    var formatID: AudioFormatID = 0
    var sampleRate: Double = 0
    var channelCount: Int = 0
    var bitsPerSample: Int = 0
    /// Bits per second; 0 when mpv has not reported one yet.
    var bitrate: Double = 0

    var isComplete: Bool { !codecName.isEmpty && sampleRate > 0 }
}

/// mpv (libmpv) audio engine, replacing AVPlayer on iOS.
///
/// AVPlayer seeks a streamed FLAC by estimating byte offsets, so a scrub or
/// a lyric tap lands on the wrong audio and the lyrics drift. mpv demuxes the
/// stream itself and seeks exactly, which is what fixes it.
///
/// The class keeps an AVPlayer-shaped surface (`play`/`pause`/`volume`/
/// `rate`/`seek`/`currentTime`/`duration`/`timeControlStatus`) so
/// `PlayerService` only branches where the two engines genuinely differ
/// (item/asset handling, the spectrum tap, quality probing). It is
/// `@MainActor`, like `PlayerService`: libmpv calls back on its own threads,
/// and the wakeup callback hops to the main thread before draining events.
///
/// The engine lives for the life of the app (`PlayerService.shared` owns it),
/// so there is no teardown path; mpv is destroyed with the process.
@MainActor
final class MPVEngine {

    /// Mirrors `AVPlayer.TimeControlStatus` so shared call sites compile
    /// against either engine.
    enum TimeControlStatus {
        case paused
        case playing
        case waitingToPlayAtSpecifiedRate
    }

    /// Fired (on the main thread) with the current position, throttled to ~10 Hz.
    var onTimeUpdate: ((TimeInterval) -> Void)?
    /// Fired when the buffering state changes.
    var onBufferingChange: ((Bool) -> Void)?
    /// Fired when the current file ends naturally.
    var onEnded: (() -> Void)?
    /// Fired when the current file fails to load, with the load id it belonged to.
    var onLoadError: ((Int) -> Void)?
    /// Fired once the audio parameters for the current file are known.
    var onAudioParams: ((MPVAudioParams) -> Void)?

    private var mpv: OpaquePointer?
    private var loadID = 0
    private var hasItemValue = false
    private var isBufferingValue = false
    private var lastTimePos: TimeInterval = 0
    private var lastTimeUpdateDelivered = Date.distantPast
    private var params = MPVAudioParams()
    private var paramsDelivered = false
    private var pendingSeekCompletion: (() -> Void)?
    private var seekTimeoutTask: Task<Void, Never>?
    private var equalizerCancellables = Set<AnyCancellable>()

    init() {
        guard let handle = mpv_create() else {
            mpv = nil
            return
        }
        mpv = handle
        setOption("terminal", "no")
        // Audio only: never open a video track or a video output.
        setOption("video", "no")
        // Exact seeks: without this, mpv may snap a seek to a keyframe and
        // the lyrics drift by the same offset AVPlayer produced.
        setOption("hr-seek", "yes")
        guard mpv_initialize(handle) >= 0 else {
            mpv_terminate_destroy(handle)
            mpv = nil
            return
        }
        observe("time-pos", MPV_FORMAT_DOUBLE)
        observe("paused-for-cache", MPV_FORMAT_FLAG)
        observe("audio-codec-name", MPV_FORMAT_STRING)
        observe("audio-params/samplerate", MPV_FORMAT_INT64)
        observe("audio-params/channel-count", MPV_FORMAT_INT64)
        observe("audio-params/format", MPV_FORMAT_STRING)
        observe("audio-bitrate", MPV_FORMAT_INT64)
        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let engine = Unmanaged<MPVEngine>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { engine.drainEvents() }
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        subscribeEqualizerChanges()
    }

    // MARK: - AVPlayer-shaped surface

    /// Whether a file is currently loaded.
    var hasItem: Bool { hasItemValue }

    /// Player gain, 0...1. mpv's `volume` property is 0...100.
    var volume: Float {
        get {
            guard let value = doubleProperty("volume") else { return 1 }
            return Float(min(max(value / 100, 0), 1))
        }
        set { setDoubleProperty("volume", Double(newValue) * 100) }
    }

    /// Playback speed, 0.5...2.0.
    var rate: Float {
        get { Float(doubleProperty("speed") ?? 1) }
        set { setDoubleProperty("speed", Double(newValue)) }
    }

    /// Last observed position. mpv reports `time-pos` through property
    /// observations; the cache keeps karaoke reads cheap and finite.
    var currentTime: TimeInterval { lastTimePos }

    /// Duration in seconds, or 0 while unknown.
    var duration: TimeInterval {
        guard let value = doubleProperty("duration"), value.isFinite, value > 0 else { return 0 }
        return value
    }

    var timeControlStatus: TimeControlStatus {
        if !hasItemValue { return .paused }
        if isBufferingValue { return .waitingToPlayAtSpecifiedRate }
        return (flagProperty("pause") ?? true) ? .paused : .playing
    }

    func play() {
        setFlagProperty("pause", false)
    }

    func pause() {
        setFlagProperty("pause", true)
    }

    /// Start playback right away at the given rate, without waiting for the
    /// buffer to fill first.
    func playImmediately(atRate rate: Float) {
        self.rate = rate
        setFlagProperty("pause", false)
    }

    /// Stop playback and unload the current file.
    func stop() {
        hasItemValue = false
        setBuffering(false)
        // A pending seek is abandoned, not left hanging: its completion
        // clears the caller's in-flight flag so the next seek can run.
        completePendingSeek()
        command("stop")
    }

    /// Load a URL, replacing the current file. Returns a load id; a load
    /// error is reported with that id so a superseded load (fast
    /// next/previous tap) is never mistaken for the current track failing.
    @discardableResult
    func load(url: URL, headers: [String: String]) -> Int {
        loadID += 1
        let id = loadID
        hasItemValue = false
        lastTimePos = 0
        lastTimeUpdateDelivered = .distantPast
        params = MPVAudioParams()
        paramsDelivered = false
        // A pending seek is abandoned, not left hanging: its completion
        // clears the caller's in-flight flag so the next seek can run.
        completePendingSeek()
        if headers.isEmpty {
            _ = mpv_set_property_string(mpv, "http-header-fields", "")
        } else {
            let value = headers.map { "\($0.key): \($0.value)" }.joined(separator: ",")
            _ = mpv_set_property_string(mpv, "http-header-fields", value)
        }
        applyEqualizer()
        setBuffering(true)
        command("loadfile", args: [url.absoluteString, "replace"])
        return id
    }

    /// Exact seek. The completion fires when playback restarts at the new
    /// position, or after a short timeout (a seek while paused has no
    /// restart event, and the caller already updated the UI optimistically).
    func seek(to seconds: TimeInterval, completion: (() -> Void)? = nil) {
        let target = max(0, seconds)
        if let completion {
            pendingSeekCompletion = completion
            seekTimeoutTask?.cancel()
            seekTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.completePendingSeek()
            }
        }
        command("seek", args: [String(target), "absolute+exact"])
    }

    /// Wait for the demuxer to report the audio parameters, giving up after
    /// `timeout`. Polls instead of a stored continuation: a superseded wait
    /// (fast next/previous tap) must never steal the next track's result.
    func waitForAudioParams(timeout: TimeInterval) async -> MPVAudioParams? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if params.isComplete { return params }
            if Date() >= deadline { return nil }
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled { return nil }
        }
    }

    // MARK: - Events

    private func drainEvents() {
        guard let mpv else { return }
        while let event = mpv_wait_event(mpv, 0) {
            let id = event.pointee.event_id
            if id == MPV_EVENT_NONE { break }
            switch id {
            case MPV_EVENT_START_FILE, MPV_EVENT_FILE_LOADED:
                hasItemValue = true
                if id == MPV_EVENT_FILE_LOADED { refreshAudioParams() }
            case MPV_EVENT_END_FILE:
                hasItemValue = false
                setBuffering(false)
                if let data = event.pointee.data {
                    let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                    if end.reason == MPV_END_FILE_REASON_EOF {
                        onEnded?()
                    } else if end.reason == MPV_END_FILE_REASON_ERROR {
                        onLoadError?(loadID)
                    }
                }
            case MPV_EVENT_PLAYBACK_RESTART:
                setBuffering(false)
                completePendingSeek()
            case MPV_EVENT_PROPERTY_CHANGE:
                handlePropertyChange(event.pointee.data)
            default:
                break
            }
        }
    }

    private func handlePropertyChange(_ data: UnsafeMutableRawPointer?) {
        guard let data else { return }
        let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee
        let name = String(cString: property.name)
        switch name {
        case "time-pos":
            guard property.format == MPV_FORMAT_DOUBLE, let ptr = property.data else { return }
            let value = ptr.assumingMemoryBound(to: Double.self).pointee
            guard value.isFinite, value >= 0 else { return }
            lastTimePos = value
            setBuffering(false)
            let now = Date()
            guard now.timeIntervalSince(lastTimeUpdateDelivered) >= 0.1 else { return }
            lastTimeUpdateDelivered = now
            onTimeUpdate?(value)
        case "paused-for-cache":
            guard property.format == MPV_FORMAT_FLAG, let ptr = property.data else { return }
            setBuffering(ptr.assumingMemoryBound(to: CInt.self).pointee != 0)
        case "audio-codec-name", "audio-params/samplerate",
             "audio-params/channel-count", "audio-params/format", "audio-bitrate":
            refreshAudioParams()
        default:
            break
        }
    }

    private func completePendingSeek() {
        guard let completion = pendingSeekCompletion else { return }
        pendingSeekCompletion = nil
        seekTimeoutTask?.cancel()
        seekTimeoutTask = nil
        completion()
    }

    // MARK: - Audio parameters

    private func refreshAudioParams() {
        var next = params
        if let codec = stringProperty("audio-codec-name"), !codec.isEmpty {
            next.codecName = codec
            next.formatID = Self.formatID(forCodec: codec)
        }
        if let rate = intProperty("audio-params/samplerate"), rate > 0 {
            next.sampleRate = Double(rate)
        }
        if let channels = intProperty("audio-params/channel-count"), channels > 0 {
            next.channelCount = Int(channels)
        }
        if let format = stringProperty("audio-params/format"), !format.isEmpty {
            next.bitsPerSample = Self.bitsPerSample(forAudioFormat: format)
        }
        if let bitrate = intProperty("audio-bitrate"), bitrate > 0 {
            next.bitrate = Double(bitrate)
        }
        params = next
        if next.isComplete, !paramsDelivered {
            paramsDelivered = true
            onAudioParams?(next)
        }
    }

    private static func formatID(forCodec codec: String) -> AudioFormatID {
        switch codec.lowercased() {
        case "flac": return kAudioFormatFLAC
        case "alac": return kAudioFormatAppleLossless
        case "eac3": return kAudioFormatEnhancedAC3
        case "ac3": return kAudioFormatAC3
        case "mp3": return kAudioFormatMPEGLayer3
        case "aac": return kAudioFormatMPEG4AAC
        default: return 0
        }
    }

    /// Bit depth inferred from mpv's decoded sample format. mpv decodes in
    /// the source's own depth (16-bit FLAC arrives as s16, 24-bit as s32),
    /// so this is a usable Hi-Res signal, not a guess from the container.
    private static func bitsPerSample(forAudioFormat format: String) -> Int {
        let lower = format.lowercased()
        if lower.contains("16") { return 16 }
        if lower.contains("24") { return 24 }
        if lower.contains("32") || lower.contains("float") || lower.contains("double") { return 32 }
        if lower.contains("8") { return 8 }
        return 0
    }

    // MARK: - Equalizer

    private func subscribeEqualizerChanges() {
        let equalizer = MoumusicEqualizer.shared
        equalizer.$isEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applyEqualizer() } }
            .store(in: &equalizerCancellables)
        equalizer.$bandGains
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applyEqualizer() } }
            .store(in: &equalizerCancellables)
        equalizer.$preampGain
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applyEqualizer() } }
            .store(in: &equalizerCancellables)
    }

    /// Apply the user's EQ as mpv `af` filters. mpv applies `af` live, so a
    /// settings change takes effect on the playing track.
    private func applyEqualizer() {
        guard let mpv else { return }
        _ = mpv_set_property_string(mpv, "af", MoumusicEqualizer.shared.mpvAudioFilters() ?? "")
    }

    // MARK: - libmpv helpers

    private func setOption(_ name: String, _ value: String) {
        guard let mpv else { return }
        let status = mpv_set_option_string(mpv, name, value)
        if status < 0 {
            print("MPV option \(name)=\(value) failed: \(String(cString: mpv_error_string(status)))")
        }
    }

    private func observe(_ name: String, _ format: mpv_format) {
        guard let mpv else { return }
        _ = mpv_observe_property(mpv, 0, name, format)
    }

    private func setBuffering(_ value: Bool) {
        guard value != isBufferingValue else { return }
        isBufferingValue = value
        onBufferingChange?(value)
    }

    private func doubleProperty(_ name: String) -> Double? {
        guard let mpv else { return nil }
        var value: Double = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &value) >= 0 else { return nil }
        return value
    }

    private func intProperty(_ name: String) -> Int64? {
        guard let mpv else { return nil }
        var value: Int64 = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_INT64, &value) >= 0 else { return nil }
        return value
    }

    private func stringProperty(_ name: String) -> String? {
        guard let mpv else { return nil }
        var value: UnsafeMutablePointer<CChar>?
        guard mpv_get_property(mpv, name, MPV_FORMAT_STRING, &value) >= 0,
              let value else { return nil }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    private func flagProperty(_ name: String) -> Bool? {
        guard let mpv else { return nil }
        var value: CInt = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &value) >= 0 else { return nil }
        return value != 0
    }

    private func setDoubleProperty(_ name: String, _ value: Double) {
        guard let mpv else { return }
        var value = value
        _ = mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &value)
    }

    private func setFlagProperty(_ name: String, _ flag: Bool) {
        guard let mpv else { return }
        var value: CInt = flag ? 1 : 0
        _ = mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &value)
    }

    /// Runs an mpv command (e.g. `loadfile`, `seek`, `stop`), mirroring the
    /// MPVKit demo's argument handling.
    private func command(_ name: String, args: [String] = []) {
        guard let mpv else { return }
        let parts: [String?] = [name] + args + [nil]
        var cargs = parts.map { $0.flatMap { UnsafePointer<CChar>(strdup($0)) } }
        defer {
            for ptr in cargs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr!))
            }
        }
        let status = mpv_command(mpv, &cargs)
        if status < 0 {
            print("MPV command \(name) \(args) failed: \(String(cString: mpv_error_string(status)))")
        }
    }
}
#endif
