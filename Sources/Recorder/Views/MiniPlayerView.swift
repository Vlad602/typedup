import SwiftUI
import AppKit
import RecorderLogic

/// Мини-плеер под заголовком окна: Play/Pause, прогресс-полоса (клик/драг = перемотка),
/// громкость (иконка; по наведению всплывает вертикальный ползунок overlay'ем, не двигая
/// другие элементы; клик = Mute/Default), крестик «закрыть». Появляется in-flow.
struct MiniPlayerView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        HStack(spacing: Layout.space2) {
            Button(action: togglePlayPause) {
                Image(systemName: app.playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 28)   // увеличенная hit area
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(app.isRecording || isFailed)
            .help(app.playback.isPlaying ? tr("Pause") : tr("Play"))
            .accessibilityLabel(app.playback.isPlaying ? tr("Pause") : tr("Play"))

            if isFailed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                Text(app.playback.errorText ?? tr("Couldn't play this recording."))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Spacer(minLength: 0)
            } else {
                Text(TimeFormat.clock(app.playback.currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                ProgressScrubber()
                    .frame(maxWidth: .infinity)

                Text(TimeFormat.clock(app.playback.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                VolumeControl()
            }

            Button {
                app.playback.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 24, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(tr("Close player"))
            .accessibilityLabel(tr("Close player"))
        }
        .padding(.horizontal, Layout.space3)
        .padding(.vertical, Layout.space3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Layout.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Layout.cardRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var isFailed: Bool {
        if case .failed = app.playback.phase { return true } else { return false }
    }

    private func togglePlayPause() {
        if app.playback.isPlaying { app.playback.pause() } else { app.playback.resume() }
    }
}

// MARK: - Громкость (иконка + всплывающий вертикальный ползунок)

private struct VolumeControl: View {
    @Environment(AppState.self) private var app
    @State private var showSlider = false
    @State private var editing = false
    @State private var hideTask: DispatchWorkItem?

    private var isMuted: Bool { app.playback.volume <= 0.001 }
    private var icon: String { isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill" }

    var body: some View {
        Button(action: { app.playback.toggleMute() }) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(isMuted ? tr("Unmute") : tr("Mute"))
        .accessibilityLabel(isMuted ? tr("Unmute") : tr("Mute"))
        .onHover { setHover($0) }
        // Ползунок всплывает overlay'ем НАД иконкой — не двигает другие элементы.
        // Заметное перекрытие иконки + grace-задержка перед скрытием делают переход
        // курсора с иконки на ползунок надёжным (не пропадает от лёгкого движения).
        .overlay(alignment: .bottom) {
            VerticalVolumeSlider(editing: Binding(
                get: { editing },
                set: { value in
                    editing = value
                    if value { cancelHide() }
                }
            ))
            .frame(width: 18, height: 100)   // было 30 — узкая рамка вокруг трека/кружка
            .padding(.vertical, 12)
            .padding(.horizontal, 6)   // видимая «пилюля» = 18 + 12 = 30 pt (было 54 → почти вдвое уже)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(0.1), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
            .padding(.horizontal, 12)   // прозрачный отступ возвращает зону наведения к прежней ширине (30 + 24 = 54 pt)
            .contentShape(Rectangle())
            .onHover { setHover($0) }
            .opacity(showSlider ? 1 : 0)
            .allowsHitTesting(showSlider)
            .offset(y: -16)   // перекрывает верх иконки — без «мёртвого» зазора
            .animation(.easeInOut(duration: 0.15), value: showSlider)
        }
    }

    private func setHover(_ hovering: Bool) {
        cancelHide()
        if hovering {
            showSlider = true
        } else {
            // Grace-задержка: лёгкое движение/зазор между иконкой и ползунком не прячет.
            let work = DispatchWorkItem { if !editing { showSlider = false } }
            hideTask = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }
    }

    private func cancelHide() {
        hideTask?.cancel()
        hideTask = nil
    }
}

/// Вертикальный регулятор громкости (верх = 1, низ = 0). Сам управляет
/// `app.playback.volume`; не двигает окно (фон — `WindowDragBlocker`).
private struct VerticalVolumeSlider: View {
    @Environment(AppState.self) private var app
    @Binding var editing: Bool

    var body: some View {
        let vol = CGFloat(min(max(app.playback.volume, 0), 1))
        GeometryReader { geo in
            let h = geo.size.height
            let knob: CGFloat = 12
            let usable = max(1, h - knob)
            let knobOffset = vol * usable
            ZStack(alignment: .bottom) {
                Capsule().fill(.white.opacity(0.15)).frame(width: 4)
                Capsule().fill(Color.accentColor).frame(width: 4, height: knob / 2 + knobOffset)
                Circle()
                    .fill(.white)
                    .frame(width: knob, height: knob)
                    .shadow(radius: 1)
                    .offset(y: -knobOffset)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        editing = true
                        let frac = 1 - Double((value.location.y - knob / 2) / usable)
                        app.playback.volume = Float(min(max(frac, 0), 1))
                    }
                    .onEnded { _ in
                        editing = false
                        app.playback.persistVolume()
                    }
            )
        }
        .background(WindowDragBlocker())
    }
}

// MARK: - Прогресс-полоса

/// Кастомная прогресс-полоса: клик в любую точку и драг = перемотка.
/// Высокая hit area (24 pt) при тонкой видимой полосе; драг по ней НЕ двигает окно.
private struct ProgressScrubber: View {
    @Environment(AppState.self) private var app

    var body: some View {
        let pb = app.playback
        let fraction: Double = (pb.duration > 0 && pb.duration.isFinite)
            ? min(max(pb.currentTime / pb.duration, 0), 1)
            : 0
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.15))
                    .frame(height: 5)
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: max(0, w * fraction), height: 5)
                Circle()
                    .fill(.white)
                    .frame(width: 13, height: 13)
                    .shadow(radius: 1)
                    .offset(x: min(max(w * fraction - 6.5, -6.5), w - 6.5))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())   // вся высота полосы кликабельна
            .background(WindowDragBlocker())   // клик/драг по таймлайну не двигает окно
            .gesture(
                // Доля считается от location (а не translation): чистый клик
                // перематывает в точку нажатия.
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        guard w > 0 else { return }
                        app.playback.scrubPreview(toFraction: value.location.x / w)
                    }
                    .onEnded { value in
                        guard w > 0 else { return }
                        app.playback.commitScrub(toFraction: value.location.x / w)
                    }
            )
        }
        .frame(height: 24)
    }
}

// MARK: - Блокировка перетаскивания окна

/// Фоновая NSView с `mouseDownCanMoveWindow = false` — нажатие/драг по области, на
/// которую она положена, НЕ двигает окно (окно `isMovableByWindowBackground = true`).
/// Кладётся фоном на таймлайн и ползунок громкости; SwiftUI-жесты при этом работают.
private struct WindowDragBlocker: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { BlockerView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class BlockerView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
    }
}
