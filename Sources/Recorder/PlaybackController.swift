import Foundation
import Observation
import AVFoundation
import CoreMedia

/// Воспроизведение сохранённых записей: один `AVPlayer`, питающий мини-плеер.
/// Транзиентное UI-состояние, отдельное от машины состояний записи в `AppState`.
/// `@MainActor` — все мутации на главном акторе; единственные async-границы
/// (`status`-KVO, completion перемотки, periodic time observer) защищены счётчиком
/// поколения `generation` от устаревших колбэков после смены трека/закрытия.
@MainActor
@Observable
final class PlaybackController {
    enum Phase: Equatable {
        case idle
        case loading(UUID)
        case playing(UUID)
        case paused(UUID)
        case failed(UUID)
    }

    private(set) var phase: Phase = .idle
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0      // авторитетно: из манифеста (recording.duration)
    private(set) var errorText: String?

    /// Привязан к слайдеру громкости (должен быть settable). Применяется к плееру
    /// мгновенно; в `UserDefaults` пишется только на конце драга — `persistVolume()`.
    var volume: Float = 1.0 {
        didSet { player.volume = volume }
    }

    // Производные (читаются вьюхами; доступ к ним отслеживает `phase`).
    var activeID: UUID? {
        switch phase {
        case .idle: return nil
        case let .loading(id), let .playing(id), let .paused(id), let .failed(id): return id
        }
    }
    var isPlaying: Bool { if case .playing = phase { return true } else { return false } }
    var isVisible: Bool { phase != .idle }

    private let player = AVPlayer()
    private var currentItem: AVPlayerItem?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    /// Инкрементится в `play()`/`close()`/`stopIfActive()`; колбэки сверяют своё
    /// поколение и игнорируют событие, если оно устарело.
    private var generation = 0

    // Сериализация скрабинга/перемотки (см. `seek`).
    private var isScrubbing = false
    private var isSeeking = false
    private var pendingSeekFraction: Double?

    // Громкость до мьюта — чтобы восстановить уровень при размьюте.
    private var volumeBeforeMute: Float = 1.0

    private static let volumeKey = "playbackVolume"

    init() {
        let stored = (UserDefaults.standard.object(forKey: Self.volumeKey) as? Double).map { Float($0) } ?? 1.0
        volume = min(max(stored, 0), 1)
        player.volume = volume

        // Один periodic observer на всё время жизни плеера; [weak self] исключает цикл.
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard !self.isScrubbing, !self.isSeeking else { return }
                guard case .playing = self.phase else { return }
                let t = time.seconds
                if t.isFinite { self.currentTime = t }
            }
        }
    }

    // MARK: - Контролы

    func toggle(_ recording: Recording, url: URL, manifestDuration: TimeInterval) {
        if activeID == recording.id {
            if isPlaying { pause() } else { resume() }
        } else {
            play(recording, url: url, manifestDuration: manifestDuration)
        }
    }

    func play(_ recording: Recording, url: URL, manifestDuration: TimeInterval) {
        generation += 1
        let gen = generation
        removeItemObservers()
        errorText = nil
        isScrubbing = false
        isSeeking = false
        pendingSeekFraction = nil

        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        currentItem = item
        duration = manifestDuration   // длительность из манифеста — сразу, без async-гейта
        currentTime = 0
        phase = .loading(recording.id)

        // Старт игры — по готовности; .failed — видимая ошибка.
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let status = observed.status
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return }
                    switch status {
                    case .readyToPlay:
                        if case .loading(let id) = self.phase, id == recording.id {
                            self.player.play()
                            self.phase = .playing(recording.id)
                        }
                    case .failed:
                        self.errorText = observed.error?.localizedDescription ?? "Couldn't play this recording."
                        self.phase = .failed(recording.id)
                    default:
                        break
                    }
                }
            }
        }

        // Конец файла: явный seek в 0 (AVPlayer иначе встаёт на конце) — replay с начала.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                guard (note.object as? AVPlayerItem) === self.currentItem else { return }
                self.player.pause()
                self.player.seek(to: .zero)
                self.currentTime = 0
                self.phase = .paused(recording.id)
            }
        }

        player.replaceCurrentItem(with: item)
        player.volume = volume
    }

    func pause() {
        guard case .playing(let id) = phase else { return }
        player.pause()
        let t = player.currentTime().seconds
        if t.isFinite { currentTime = t }
        phase = .paused(id)
    }

    func resume() {
        guard case .paused(let id) = phase else { return }
        if duration > 0, currentTime >= duration - 0.05 {   // если на конце — играть с начала
            player.seek(to: .zero)
            currentTime = 0
        }
        player.play()
        phase = .playing(id)
    }

    /// Поставить воспроизведение на паузу, потому что стартует запись: открытый
    /// микрофон иначе перехватил бы звук через колонки. Бар остаётся видимым,
    /// Play в UI заблокирован на время записи.
    func pauseForRecording() {
        switch phase {
        case .playing(let id):
            player.pause()
            let t = player.currentTime().seconds
            if t.isFinite { currentTime = t }
            phase = .paused(id)
        case .loading(let id):
            player.pause()
            phase = .paused(id)   // не дать авто-старт по готовности item'а
        default:
            break
        }
    }

    // MARK: - Перемотка

    /// Визуальный предпросмотр во время драга (без реальной перемотки).
    func scrubPreview(toFraction f: Double) {
        guard duration > 0, duration.isFinite else { return }
        isScrubbing = true
        currentTime = min(max(f, 0), 1) * duration
    }

    /// Зафиксировать перемотку на отпускании.
    func commitScrub(toFraction f: Double) {
        guard duration > 0, duration.isFinite else { isScrubbing = false; return }
        seek(toFraction: f)
    }

    func seek(toFraction f: Double) {
        guard duration > 0, duration.isFinite else { return }
        let clamped = min(max(f, 0), 1)
        currentTime = clamped * duration
        if isSeeking {
            pendingSeekFraction = clamped   // коалесинг: отдадим последний на completion
            return
        }
        issueSeek(toFraction: clamped)
    }

    private func issueSeek(toFraction f: Double) {
        isSeeking = true
        let target = CMTime(seconds: f * duration, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let next = self.pendingSeekFraction {
                        self.pendingSeekFraction = nil
                        self.issueSeek(toFraction: next)
                    } else {
                        self.isSeeking = false
                        self.isScrubbing = false
                    }
                }
            }
        }
    }

    // MARK: - Снос

    func close() {
        teardown()
        phase = .idle
    }

    func stopIfActive(_ id: UUID) {
        guard activeID == id else { return }
        teardown()
        phase = .idle
    }

    func persistVolume() {
        UserDefaults.standard.set(Double(volume), forKey: Self.volumeKey)
    }

    /// Клик по иконке громкости: переключение Mute ⇄ Default. Mute транзиентный
    /// (не персистится в `UserDefaults`), размьют возвращает прежний уровень.
    func toggleMute() {
        if volume > 0.001 {
            volumeBeforeMute = volume
            volume = 0
        } else {
            volume = volumeBeforeMute > 0.001 ? volumeBeforeMute : 1.0
            persistVolume()
        }
    }

    private func teardown() {
        generation += 1
        player.pause()
        player.replaceCurrentItem(with: nil)
        removeItemObservers()
        currentItem = nil
        currentTime = 0
        duration = 0
        errorText = nil
        isScrubbing = false
        isSeeking = false
        pendingSeekFraction = nil
    }

    private func removeItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
