import AVFoundation
import MediaPlayer
import UIKit

/// Reproductor con cola, segundo plano y controles en pantalla de bloqueo.
@MainActor
final class Player: ObservableObject {
    enum RepeatMode { case off, all, one }

    @Published private(set) var queue: [Track] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var shuffle = false
    @Published var repeatMode: RepeatMode = .off
    @Published var errorMessage: String?
    /// Diagnóstico de velocidad de la última canción (se muestra en la pantalla del reproductor).
    @Published private(set) var loadInfo: String?

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }

    private let player = AVPlayer()
    private var originalQueue: [Track] = []
    private var urlCache: [String: (url: URL, date: Date)] = [:]
    private var inflight: [String: Task<URL, Error>] = [:]
    private var artwork: MPMediaItemArtwork?
    private var loadTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var playbackObservation: NSKeyValueObservation?
    private var loadStarted: Date?
    private var linkSeconds: Double = 0
    private var failuresInARow = 0
    private var realDuration: Double?   // la duración de verdad; la que calcula AVPlayer a veces sale inflada
    private var endHandled = false
    private var wasPlayingBeforeInterruption = false
    private var stallCheck: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private static let cacheKey = "urlCache"
    private static let cacheLifetime: TimeInterval = 3 * 3600 // los enlaces de YouTube caducan a las ~6 h

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        loadCache()
        // Empieza a sonar en cuanto hay algo de audio, sin esperar a llenar mucho búfer
        player.automaticallyWaitsToMinimizeStalling = false

        playbackObservation = player.observe(\.timeControlStatus) { [weak self] player, _ in
            guard player.timeControlStatus == .playing else { return }
            Task { @MainActor in
                self?.markStartedPlaying()
                // Ya está sonando: si se corta la cobertura, que espere y siga sola en vez de pararse
                self?.player.automaticallyWaitsToMinimizeStalling = true
            }
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor in self?.tick(time) }
        }

        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.trackEnded() }
        }

        // Se queda sin datos a mitad de canción (túnel, mala cobertura…)
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in self?.handleStall(item) }
        }
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in self?.handleBrokenItem(item) }
        }

        // Al desconectar CarPlay, Bluetooth o cascos, iOS pausa: que la app lo sepa
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            guard AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            Task { @MainActor in self?.pause() }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            guard let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
            Task { @MainActor in self?.handleInterruption(type, shouldResume: shouldResume) }
        }

        setupRemoteCommands()
    }

    // MARK: Control

    func play(_ tracks: [Track], startAt i: Int = 0) {
        guard tracks.indices.contains(i) else { return }
        originalQueue = tracks
        if shuffle {
            var rest = tracks
            let first = rest.remove(at: i)
            queue = [first] + rest.shuffled()
            index = 0
        } else {
            queue = tracks
            index = i
        }
        failuresInARow = 0
        load()
    }

    func playShuffled(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        shuffle = true
        play(tracks, startAt: Int.random(in: 0..<tracks.count))
    }

    func playNext(_ track: Track) {
        guard current != nil else { play([track]); return }
        queue.insert(track, at: index + 1)
        originalQueue.append(track)
    }

    func addToQueue(_ track: Track) {
        guard current != nil else { play([track]); return }
        queue.append(track)
        originalQueue.append(track)
    }

    func toggleShuffle() {
        shuffle.toggle()
        guard let cur = current else { return }
        if shuffle {
            var rest = queue
            rest.remove(at: index)
            queue = [cur] + rest.shuffled()
            index = 0
        } else {
            queue = originalQueue
            index = originalQueue.firstIndex(of: cur) ?? 0
        }
    }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    func togglePlay() {
        isPlaying ? pause() : resume()
    }

    func pause() {
        player.pause()
        isPlaying = false
        wasPlayingBeforeInterruption = false
        stallCheck?.cancel()
        updateNowPlaying()
    }

    func resume() {
        guard player.currentItem != nil else { load(); return }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        isPlaying = true
        updateNowPlaying()
    }

    func next() {
        guard !queue.isEmpty else { return }
        if index + 1 < queue.count {
            index += 1
        } else if repeatMode == .all {
            index = 0
        } else {
            pause()
            seek(to: 0)
            return
        }
        load()
    }

    func previous() {
        if currentTime > 3 || index == 0 {
            seek(to: 0)
        } else {
            index -= 1
            load()
        }
    }

    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
        if let real = realDuration, seconds < real - 1 { endHandled = false }
        updateNowPlaying()
    }

    // MARK: Carga

    private func load(fresh: Bool = false, at position: Double = 0) {
        guard let track = current else { return }
        if fresh { urlCache[track.id] = nil }
        loadTask?.cancel()
        stallCheck?.cancel()
        player.pause()
        player.automaticallyWaitsToMinimizeStalling = false // para que arranque rápido
        player.replaceCurrentItem(with: nil)
        isLoading = true
        currentTime = 0
        duration = 0
        realDuration = nil
        errorMessage = nil
        artwork = nil
        loadInfo = nil
        let started = Date()
        loadStarted = started
        updateNowPlaying()
        loadArtwork(for: track)

        // Pide tiempo extra a iOS para poder cargar la siguiente con la pantalla apagada
        beginBackgroundWork()

        loadTask = Task {
            do {
                let url = try await resolve(track.id)
                guard !Task.isCancelled, current?.id == track.id else { return }
                linkSeconds = Date().timeIntervalSince(started)
                try? AVAudioSession.sharedInstance().setActive(true)
                let item = AVPlayerItem(url: url)
                realDuration = Self.realDuration(of: url, track: track)
                endHandled = false
                if let realDuration { duration = realDuration }
                watchForFailure(item, track: track, retried: fresh)
                player.replaceCurrentItem(with: item)
                if position > 0 {
                    player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) { _ in }
                    currentTime = position
                }
                player.play()
                isPlaying = true
                isLoading = false
                failuresInARow = 0
                updateNowPlaying()
                prepareNext()
                endBackgroundWork()
            } catch {
                guard !Task.isCancelled, current?.id == track.id else { return }
                failuresInARow += 1
                guard failuresInARow < 8 else {
                    endBackgroundWork()
                    isLoading = false
                    isPlaying = false
                    errorMessage = "No se pudo reproducir «\(track.title)»"
                    updateNowPlaying()
                    return
                }
                // Suele ser falta de cobertura un momento: espera y lo vuelve a intentar con la misma;
                // si vuelve a fallar, salta a la siguiente
                errorMessage = "Sin conexión, reintentando…"
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled, current?.id == track.id else { return }
                if failuresInARow.isMultiple(of: 2), index + 1 < queue.count {
                    next()
                } else {
                    load(fresh: true, at: position)
                }
            }
        }
    }

    /// Apunta cuánto tardó en conseguir el enlace y en empezar a sonar.
    private func markStartedPlaying() {
        guard let started = loadStarted, player.currentItem != nil else { return }
        loadStarted = nil
        let total = Date().timeIntervalSince(started)
        loadInfo = String(format: "Enlace: %.1f s · Sonando a los %.1f s", linkSeconds, total)
    }

    private func beginBackgroundWork() {
        endBackgroundWork()
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            Task { @MainActor in self?.endBackgroundWork() }
        }
    }

    private func endBackgroundWork() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func resolve(_ id: String) async throws -> URL {
        if isCached(id), let cached = urlCache[id] { return cached.url }
        // Si ya se está preparando (precarga), espera a esa misma búsqueda
        if let task = inflight[id] { return try await task.value }
        let task = Task { try await YouTubeService.audioURL(for: id) }
        inflight[id] = task
        defer { inflight[id] = nil }
        let url = try await task.value
        urlCache[id] = (url: url, date: Date())
        saveCache()
        return url
    }

    /// Cuando ya está sonando una canción, prepara solo la siguiente para que no haya silencio entre canciones.
    private func prepareNext() {
        guard index + 1 < queue.count else { return }
        let id = queue[index + 1].id
        guard !isCached(id), inflight[id] == nil else { return }
        Task { _ = try? await resolve(id) }
    }

    private func isCached(_ id: String) -> Bool {
        guard let cached = urlCache[id] else { return false }
        return Date().timeIntervalSince(cached.date) < Self.cacheLifetime
    }

    /// Si el enlace guardado ya no vale (caducado o cambiaste de wifi a datos), pide uno nuevo una vez.
    private func watchForFailure(_ item: AVPlayerItem, track: Track, retried: Bool) {
        statusObservation = item.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard let self, self.current?.id == track.id, !self.isLoading else { return }
                if retried, self.index + 1 < self.queue.count {
                    // Ya se reintentó: en vez de quedarse parada, pasa a la siguiente
                    self.errorMessage = "No se pudo reproducir «\(track.title)»"
                    self.next()
                } else {
                    self.load(fresh: true, at: self.currentTime)
                }
            }
        }
    }

    /// Se ha quedado sin datos: que siga intentando sonar, y si en 20 s no se recupera, recarga en el mismo punto.
    private func handleStall(_ item: AVPlayerItem?) {
        // Solo si ya había empezado a sonar: los tirones del arranque no cuentan
        guard let item, item === player.currentItem, isPlaying, loadStarted == nil else { return }
        player.automaticallyWaitsToMinimizeStalling = true
        player.play()
        stallCheck?.cancel()
        beginBackgroundWork()
        stallCheck = Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, item === player.currentItem, isPlaying else {
                endBackgroundWork()
                return
            }
            if player.timeControlStatus != .playing {
                load(fresh: true, at: currentTime)
            } else {
                endBackgroundWork()
            }
        }
    }

    /// La descarga se ha roto a mitad de canción: recarga desde donde iba.
    private func handleBrokenItem(_ item: AVPlayerItem?) {
        guard let item, item === player.currentItem, isPlaying, !isLoading else { return }
        load(fresh: true, at: currentTime)
    }

    private func loadCache() {
        guard let raw = UserDefaults.standard.dictionary(forKey: Self.cacheKey) else { return }
        for (id, value) in raw {
            guard let entry = value as? [String: Any],
                  let string = entry["url"] as? String, let url = URL(string: string),
                  let date = entry["date"] as? Date,
                  Date().timeIntervalSince(date) < Self.cacheLifetime else { continue }
            urlCache[id] = (url: url, date: date)
        }
    }

    private func saveCache() {
        let fresh = urlCache.filter { Date().timeIntervalSince($0.value.date) < Self.cacheLifetime }
        let raw = fresh.mapValues { ["url": $0.url.absoluteString, "date": $0.date] as [String: Any] }
        UserDefaults.standard.set(raw, forKey: Self.cacheKey)
    }

    private func trackEnded() {
        guard !endHandled else { return }
        endHandled = true
        if repeatMode == .one {
            seek(to: 0)
            endHandled = false
            player.play()
        } else {
            next()
        }
    }

    private func tick(_ time: CMTime) {
        currentTime = time.seconds.isFinite ? time.seconds : 0
        if let real = realDuration {
            // Se pasa a la siguiente al llegar a la duración real, sin esperar al silencio del final
            if currentTime >= real - 0.3, player.currentItem != nil, !isLoading {
                trackEnded()
            }
        } else if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0, d != duration {
            duration = d
            updateNowPlaying()
        }
    }

    /// YouTube indica la duración exacta en el propio enlace (`dur=`); si no, se usa la de la búsqueda.
    private static func realDuration(of url: URL, track: Track) -> Double? {
        if let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "dur" })?.value,
           let seconds = Double(value), seconds > 0 {
            return seconds
        }
        guard let text = track.duration else { return nil }
        var seconds = 0.0
        for (i, part) in text.split(separator: ":").reversed().enumerated() {
            guard let n = Double(part) else { return nil }
            seconds += n * pow(60, Double(i))
        }
        // La de la búsqueda va redondeada a segundos: +1 para no cortar el final
        return seconds > 0 ? seconds + 1 : nil
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool) {
        switch type {
        case .began:
            // Llamada, Siri, aviso del navegador… se recuerda si estaba sonando
            if isPlaying { wasPlayingBeforeInterruption = true }
            isPlaying = false
            updateNowPlaying()
        case .ended:
            if wasPlayingBeforeInterruption { resume() }
            wasPlayingBeforeInterruption = false
        @unknown default:
            break
        }
    }

    // MARK: Pantalla de bloqueo

    private func updateNowPlaying() {
        guard let track = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadArtwork(for track: Track) {
        guard let url = track.thumbnailURL else { return }
        Task {
            guard let result = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: result.0).map(Self.squareCrop),
                  current?.id == track.id else { return }
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            updateNowPlaying()
        }
    }

    /// Las miniaturas de YouTube son 4:3 con franjas negras; recorta el centro cuadrado.
    private static func squareCrop(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let side = min(h, w * 9 / 16)
        let rect = CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side)
        guard let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped)
    }

    private func setupRemoteCommands() {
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
            Task { @MainActor in self?.togglePlay() }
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
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
    }
}
