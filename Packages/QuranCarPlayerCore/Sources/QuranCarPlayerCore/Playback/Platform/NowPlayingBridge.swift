#if canImport(MediaPlayer)
import Foundation
import MediaPlayer

/// Localized text the bridge needs but does not own.
public struct NowPlayingLabels: Sendable {
    /// Shown in place of an album title when the audio is a test fixture.
    public let testAudioNotice: String
    public init(testAudioNotice: String) { self.testAudioNotice = testAudioNotice }
}

/// Publishes Now Playing metadata and routes remote commands (lock screen, CarPlay
/// Now Playing, steering wheel, headphones) into the shared coordinator.
@MainActor
public final class NowPlayingBridge {
    private let coordinator: PlaybackCoordinator
    private let labels: @MainActor (ResolvedLanguage) -> NowPlayingLabels
    private let artworkProvider: @MainActor (Surah, Reciter?, ResolvedLanguage) -> MPMediaItemArtwork?
    private let infoCenter = MPNowPlayingInfoCenter.default()
    private let commandCenter = MPRemoteCommandCenter.shared()
    private struct MetadataKey: Equatable {
        let recording: RecordingID?
        let language: ResolvedLanguage
        let duration: TimeInterval?
        let isPlaying: Bool
        let canSeekByInterval: Bool
        let timelineRevision: UInt
    }

    private var publishedKey: MetadataKey?
    private var artwork: MPMediaItemArtwork?
    private var observation: ObservationToken?
    private var targets: [(MPRemoteCommand, Any)] = []

    public init(
        coordinator: PlaybackCoordinator,
        labels: @escaping @MainActor (ResolvedLanguage) -> NowPlayingLabels,
        artworkProvider: @escaping @MainActor (Surah, Reciter?, ResolvedLanguage) -> MPMediaItemArtwork? = { _, _, _ in nil }
    ) {
        self.coordinator = coordinator
        self.labels = labels
        self.artworkProvider = artworkProvider
        registerCommands()
        observation = coordinator.addObserver { [weak self] snapshot in
            self?.update(with: snapshot)
        }
    }

    deinit {
        for (command, target) in targets { command.removeTarget(target) }
    }

    // MARK: Remote commands

    private func registerCommands() {
        add(commandCenter.playCommand) { coordinator in coordinator.play(); return .success }
        add(commandCenter.pauseCommand) { coordinator in coordinator.pause(); return .success }
        add(commandCenter.togglePlayPauseCommand) { coordinator in coordinator.togglePlayPause(); return .success }
        add(commandCenter.nextTrackCommand) { coordinator in
            guard coordinator.snapshot.canSkipForward else { return .noActionableNowPlayingItem }
            coordinator.next(); return .success
        }
        add(commandCenter.previousTrackCommand) { coordinator in coordinator.previous(); return .success }
        add(commandCenter.changePlaybackPositionCommand) { coordinator, event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            coordinator.seek(to: event.positionTime); return .success
        }
        let interval = PlaybackCoordinator.skipInterval
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: interval)]
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: interval)]
        add(commandCenter.skipBackwardCommand) { coordinator in
            coordinator.seek(by: -interval) ? .success : .noActionableNowPlayingItem
        }
        add(commandCenter.skipForwardCommand) { coordinator in
            coordinator.seek(by: interval) ? .success : .noActionableNowPlayingItem
        }
        commandCenter.changeRepeatModeCommand.isEnabled = false
        commandCenter.changeShuffleModeCommand.isEnabled = false
        commandCenter.seekForwardCommand.isEnabled = false
        commandCenter.seekBackwardCommand.isEnabled = false
    }

    private func add(_ command: MPRemoteCommand,
                     _ handler: @escaping @MainActor (PlaybackCoordinator) -> MPRemoteCommandHandlerStatus) {
        add(command) { coordinator, _ in handler(coordinator) }
    }

    private func add(_ command: MPRemoteCommand,
                     _ handler: @escaping @MainActor (PlaybackCoordinator, MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] event in
            // Remote commands are delivered on the main thread.
            MainActor.assumeIsolated {
                guard let self else { return .commandFailed }
                return handler(self.coordinator, event)
            }
        }
        targets.append((command, target))
    }

    // MARK: Metadata

    /// Replace the system's retained artwork even if the track and timeline are unchanged.
    public func refreshArtwork() {
        publishedKey = nil
        update(with: coordinator.snapshot)
    }

    private func update(with snapshot: PlaybackSnapshot) {
        let language = snapshot.language.resolved()
        let key = MetadataKey(recording: snapshot.currentRecording, language: language,
                              duration: snapshot.duration, isPlaying: snapshot.transport == .playing,
                              canSeekByInterval: snapshot.canSeekByInterval,
                              timelineRevision: snapshot.timelineRevision)
        // Now Playing extrapolates elapsed time from the rate; ordinary ticks need no IPC.
        guard key != publishedKey else { return }
        let refreshArtwork = key.recording != publishedKey?.recording || language != publishedKey?.language
        publishedKey = key
        commandCenter.nextTrackCommand.isEnabled = snapshot.canSkipForward
        commandCenter.previousTrackCommand.isEnabled = snapshot.canSkipBackward
        commandCenter.skipBackwardCommand.isEnabled = snapshot.canSeekByInterval
        commandCenter.skipForwardCommand.isEnabled = snapshot.canSeekByInterval
        commandCenter.changePlaybackPositionCommand.isEnabled = snapshot.duration != nil && snapshot.currentRecording != nil

        guard snapshot.currentRecording != nil, let surah = coordinator.currentSurah else {
            artwork = nil
            infoCenter.nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: "\(surah.number). \(surah.displayName(for: language))",
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.transport == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        let reciter = coordinator.currentReciter
        if let reciter {
            info[MPMediaItemPropertyArtist] = reciter.displayName(for: language)
        }
        if refreshArtwork { artwork = artworkProvider(surah, reciter, language) }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        if snapshot.isTestAudio {
            info[MPMediaItemPropertyAlbumTitle] = labels(language).testAudioNotice
        }
        // Only report a duration when it is actually known; never fabricate progress.
        if let duration = snapshot.duration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        infoCenter.nowPlayingInfo = info
    }
}
#endif
