import AVFoundation
import MediaPlayer
import UIKit

enum RepeatMode: String {
    case off, all, one
}

@MainActor
final class AudioPlayer: ObservableObject {
    static let shared = AudioPlayer()

    @Published private(set) var current: Song?
    @Published private(set) var isPlaying = false
    @Published var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isShuffled = false
    @Published var repeatMode: RepeatMode = .off
    @Published private(set) var queue: [Song] = []
    @Published private(set) var index = 0
    @Published var showNowPlaying = false
    /// 0...2 (0–200%). Up to 1 it's the player's own volume; above that the boost tap kicks in.
    @Published var volume: Float = (UserDefaults.standard.object(forKey: "volume") as? NSNumber)?.floatValue ?? 1 {
        didSet {
            UserDefaults.standard.set(volume, forKey: "volume")
            applyVolume()
        }
    }

    var isScrubbing = false

    private var original: [Song] = []
    private let player = AVPlayer()
    private var timeObserver: Any?
    private var observers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false

    private init() {
        player.automaticallyWaitsToMinimizeStalling = false
        applyVolume()
        configureSession()
        configureRemoteCommands()

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, !self.isScrubbing else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
            }
        }

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in
                guard let self, item === self.player.currentItem else { return }
                self.advance(auto: true)
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo
            Task { @MainActor in self?.handleInterruption(info) }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            Task { @MainActor in
                // Headphones unplugged → pause, like the system player.
                if reason == .oldDeviceUnavailable { self?.pause() }
            }
        })
    }

    private func applyVolume() {
        let v = min(max(volume, 0), 2)
        player.volume = min(v, 1)
        VolumeBoost.gain = max(v, 1)
    }

    // MARK: Session & remote

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        try? session.setActive(true)
    }

    private func configureRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in self?.seek(to: t) }
            return .success
        }
        c.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let on = e.shuffleType != .off
            Task { @MainActor in self?.setShuffle(on) }
            return .success
        }
        c.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            let mode: RepeatMode = e.repeatType == .one ? .one : (e.repeatType == .all ? .all : .off)
            Task { @MainActor in self?.repeatMode = mode }
            return .success
        }
        c.skipForwardCommand.isEnabled = false
        c.skipBackwardCommand.isEnabled = false
    }

    private func handleInterruption(_ info: [AnyHashable: Any]?) {
        guard let raw = info?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            resumeAfterInterruption = isPlaying
            isPlaying = false
            updateNowPlaying()
        case .ended:
            let opts = (info?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init) ?? []
            if resumeAfterInterruption && opts.contains(.shouldResume) { resume() }
        @unknown default: break
        }
    }

    // MARK: Queue control

    func play(_ songs: [Song], startAt song: Song? = nil, shuffled: Bool = false) {
        guard !songs.isEmpty else { return }
        original = songs
        isShuffled = shuffled
        if shuffled {
            var rest = songs.shuffled()
            if let song, let i = rest.firstIndex(of: song) {
                rest.remove(at: i)
                rest.insert(song, at: 0)
            }
            queue = rest
            load(0)
        } else {
            queue = songs
            load(song.flatMap { songs.firstIndex(of: $0) } ?? 0)
        }
    }

    func playNext(_ song: Song) {
        guard current != nil else { play([song]); return }
        queue.removeAll { $0.id == song.id && $0.id != current?.id }
        if let ci = queue.firstIndex(where: { $0.id == current?.id }) { index = ci }
        queue.insert(song, at: min(index + 1, queue.count))
        if !original.contains(song) { original.append(song) }
    }

    func setShuffle(_ on: Bool) {
        guard on != isShuffled else { return }
        isShuffled = on
        guard let current else { return }
        if on {
            queue = [current] + original.filter { $0.id != current.id }.shuffled()
            index = 0
        } else {
            queue = original
            index = original.firstIndex(where: { $0.id == current.id }) ?? 0
        }
        updateNowPlaying()
    }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    /// Picks up a renamed song or a corrected length.
    func songChanged(_ song: Song) {
        for i in queue.indices where queue[i].id == song.id { queue[i] = song }
        for i in original.indices where original[i].id == song.id { original[i] = song }
        if current?.id == song.id {
            current = song
            duration = song.duration
            updateNowPlaying(full: true)
        }
    }

    func removeFromQueue(_ id: String) {
        original.removeAll { $0.id == id }
        if current?.id == id {
            queue.removeAll { $0.id == id }
            if queue.isEmpty { stop() } else { load(min(index, queue.count - 1), autoplay: isPlaying) }
        } else {
            queue.removeAll { $0.id == id }
            if let cur = current, let i = queue.firstIndex(of: cur) { index = i }
        }
    }

    private func load(_ i: Int, autoplay: Bool = true) {
        guard queue.indices.contains(i) else { return }
        index = i
        let song = queue[i]
        current = song
        duration = song.duration
        currentTime = 0
        let item = AVPlayerItem(url: Paths.audio(for: song))
        VolumeBoost.attach(to: item)
        player.replaceCurrentItem(with: item)
        if autoplay {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.play()
            isPlaying = true
        } else {
            isPlaying = false
        }
        updateNowPlaying(full: true)
    }

    private func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        isPlaying = false
        queue = []
        original = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Transport

    func togglePlayPause() { isPlaying ? pause() : resume() }

    func resume() {
        guard current != nil else {
            let songs = LibraryStore.shared.songs
            if !songs.isEmpty { play(songs) }
            return
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        player.pause()
        isPlaying = false
        updateNowPlaying()
    }

    func next() { advance(auto: false) }

    private func advance(auto: Bool) {
        if auto && repeatMode == .one {
            seek(to: 0)
            player.play()
            return
        }
        if index + 1 < queue.count {
            load(index + 1)
        } else if repeatMode != .off || !auto {
            if repeatMode == .off && !auto {
                // Manual skip past the end wraps around but stays paused.
                load(0, autoplay: false)
            } else {
                load(0)
            }
        } else {
            pause()
            seek(to: 0)
        }
    }

    func previous() {
        if currentTime > 3 || index == 0 {
            seek(to: 0)
        } else {
            load(index - 1)
        }
    }

    func seek(to seconds: Double) {
        currentTime = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlaying()
    }

    // MARK: Lock screen / Control Center

    /// Built outside the main actor: MediaPlayer calls the image closure on a background queue.
    nonisolated private static func makeArtwork(_ img: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: img.size) { _ in img }
    }

    private func updateNowPlaying(full: Bool = false) {
        guard let song = current else { return }
        let center = MPNowPlayingInfoCenter.default()
        var info = full ? [String: Any]() : (center.nowPlayingInfo ?? [:])
        info[MPMediaItemPropertyTitle] = song.title
        info[MPMediaItemPropertyArtist] = song.artist
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queue.count
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if full, let img = Artwork.image(for: song.id) {
            info[MPMediaItemPropertyArtwork] = Self.makeArtwork(img)
        }
        center.nowPlayingInfo = info

        let c = MPRemoteCommandCenter.shared()
        c.changeShuffleModeCommand.currentShuffleType = isShuffled ? .items : .off
    }
}
