import SwiftUI
import AppKit
import RecorderTranscription
import RecorderLogic

struct RecordingsListView: View {
    @Environment(AppState.self) private var app

    /// День, который сейчас «залип» в верхнем баре. Меняется мгновенно, когда верхняя видимая
    /// строка переходит в другой день (см. `.onPreferenceChange` ниже).
    @State private var stickyDay: Date?

    /// Начало текущего календарного дня. Заголовки «Today»/«Yesterday» считаются ОТ НЕГО,
    /// а не от `Date()` напрямую: вью живёт в MenuBarExtra сутками без пересоздания, и без
    /// явной зависимости от состояния SwiftUI не перерисовал бы список после полуночи —
    /// «Today» залипал бы на вчерашнем дне. Обновляется по `NSCalendarDayChanged`
    /// (система шлёт его в полночь и при пробуждении, если день сменился во сне).
    @State private var today = Calendar.current.startOfDay(for: Date())

    private static let scrollSpace = "recordingsScroll"
    /// Высота заголовка дня (общая для inline-разделителей и залипающего бара — чтобы
    /// inline-заголовок ровно уходил под бар вверху без зазора/наложения).
    static let dayHeaderHeight: CGFloat = 24
    /// Полоса под оверлейный скроллбар справа: контент списка отступает на неё, чтобы «⋯» не
    /// оказывалась под ползунком. Ширина окна увеличена на столько же (RecorderApp/ContentView/
    /// WindowConfigurator: 380→396), поэтому контент визуально остаётся на месте, а скроллбар уходит
    /// правее в свою полосу.
    private static let scrollerLane = Layout.space4
    /// Where a row's name starts: past the play button's column. Day headers and row dividers start
    /// here too, so they line up with the names, not with the icons.
    static let textInset = Layout.iconColumn + Layout.space2

    /// Заголовок для залипающего бара: текущий верхний день (или самый свежий, пока preference
    /// не сработал на старте).
    private var stickyTitle: String {
        let day = stickyDay
            ?? Calendar.current.startOfDay(for: app.recordings.first?.startedAt ?? Date())
        return Self.dayTitle(for: day, calendar: .current, today: today)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.titleSpacing) {
            HStack {
                Text("Recent recordings")
                    .font(.headline)
                Spacer()
                Button {
                    app.chooseFilesToTranscribe()
                } label: {
                    Image(systemName: "doc.badge.plus")
                }
                .buttonStyle(.borderless)
                .help("Transcribe a file…")
                .accessibilityLabel("Transcribe a file…")
                Button {
                    app.openRecordingsFolder()
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Open recordings folder")
            }

            if let note = app.importNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(app.importRefused ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if app.recordings.isEmpty {
                VStack(spacing: Layout.space2) {
                    Image(systemName: "waveform")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("No recordings yet")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, Layout.space6)
            } else {
                // Залипающий бар дня закреплён СВЕРХУ ВСЕГДА через `.safeAreaInset` (не по порогу
                // скролла — иначе у потолка мигало «исчез/появился»). safeAreaInset заодно сам
                // отодвигает ползунок скролла ПОД бар (нативно, без хаков), и контент едет под баром.
                // Бар — единственная вибрантная вью (стабильная, не пересоздаётся) → не мерцает; текст
                // = текущий верхний день, меняется мгновенно (по верхней видимой строке через preference).
                // Inline-заголовок самого верхнего дня НЕ рисуем (его метку несёт бар) — иначе был бы
                // дубль у потолка и при оттягивании вниз; у остальных дней разделители в потоке остаются.
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(dayGroups.enumerated()), id: \.element.id) { groupIndex, group in
                            if groupIndex > 0 {
                                DayHeaderLabel(title: group.title)
                            }
                            ForEach(Array(group.recordings.enumerated()), id: \.element.id) { index, recording in
                                RecordingRow(recording: recording)
                                    .background(GeometryReader { geo in
                                        Color.clear.preference(
                                            key: DayOffsetKey.self,
                                            value: [DayOffset(day: group.id,
                                                              minY: geo.frame(in: .named(Self.scrollSpace)).minY)])
                                    })
                                if index < group.recordings.count - 1 {
                                    Divider().opacity(0.4).padding(.leading, Self.textInset)
                                }
                            }
                        }
                    }
                }
                .contentMargins(.trailing, Self.scrollerLane, for: .scrollContent)
                .coordinateSpace(.named(Self.scrollSpace))
                .safeAreaInset(edge: .top, spacing: 0) {
                    StickyDayHeader(title: stickyTitle)
                }
                .onPreferenceChange(DayOffsetKey.self) { offsets in
                    // Верхний видимый день = строка с наибольшим minY среди тех, что дошли до бара
                    // (minY ≤ высоты бара). Фолбэк — первый (самый свежий) день.
                    let day = offsets.filter { $0.minY <= Self.dayHeaderHeight }
                        .max(by: { $0.minY < $1.minY })?.day
                        ?? Calendar.current.startOfDay(for: app.recordings.first?.startedAt ?? Date())
                    if day != stickyDay {
                        stickyDay = day   // мгновенная смена, без анимации
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: RunLoop.main)) { _ in
            today = Calendar.current.startOfDay(for: Date())
        }
    }

    /// Записи, сгруппированные по календарному дню. `app.recordings` уже отсортирован по
    /// убыванию `startedAt`, поэтому просто режем на подряд идущие дни, сохраняя порядок.
    private var dayGroups: [DayGroup] {
        let cal = Calendar.current
        var groups: [DayGroup] = []
        for rec in app.recordings {
            let day = cal.startOfDay(for: rec.startedAt)
            if groups.last?.id == day {
                groups[groups.count - 1].recordings.append(rec)
            } else {
                groups.append(DayGroup(id: day,
                                       title: Self.dayTitle(for: day, calendar: cal, today: today),
                                       recordings: [rec]))
            }
        }
        return groups
    }

    /// Правила заголовка дня: сегодня → «Today», вчера → «Yesterday», в пределах месяца →
    /// «19.07 Monday», старше месяца → «19.07.2006». «Сегодня» приходит параметром
    /// (`today`, startOfDay), а не берётся из `Date()`: так заголовки — чистая функция
    /// состояния вью и пересчитываются при смене календарного дня.
    static func dayTitle(for day: Date, calendar cal: Calendar, today: Date) -> String {
        if day == today { return "Today" }
        if day == cal.date(byAdding: .day, value: -1, to: today) { return "Yesterday" }
        let oneMonthAgo = cal.date(byAdding: .month, value: -1, to: today) ?? day
        return day < oneMonthAgo
            ? fullDateFormatter.string(from: day)
            : dayWeekdayFormatter.string(from: day)
    }

    private static let dayWeekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "dd.MM EEEE"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "dd.MM.yyyy"
        return f
    }()
}

/// Один день в списке: `id` — начало дня (startOfDay), по нему же группируем.
private struct DayGroup: Identifiable {
    let id: Date
    let title: String
    var recordings: [Recording]
}

/// Минималистичный лейбл дня (вторичный caption) фиксированной высоты. Используется как
/// inline-разделитель между днями в потоке (без фона — он между группами, поверх стекла).
private struct DayHeaderLabel: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity,
                   minHeight: RecordingsListView.dayHeaderHeight,
                   maxHeight: RecordingsListView.dayHeaderHeight,
                   alignment: .leading)
            .padding(.leading, RecordingsListView.textInset)
    }
}

/// Залипающий бар текущего дня (закреплён через `.safeAreaInset(.top)`). Текст меняется мгновенно,
/// без анимации. Фон — стекло окна (`.behindWindow`): одна стабильная вибрантная вью (не пересоздаётся
/// при скролле → не мерцает), перекрывает inline-заголовок, уходящий под бар.
private struct StickyDayHeader: View {
    let title: String?
    var body: some View {
        Text(title ?? "")
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .padding(.leading, RecordingsListView.textInset)
            .frame(maxWidth: .infinity,
                   minHeight: RecordingsListView.dayHeaderHeight,
                   maxHeight: RecordingsListView.dayHeaderHeight,
                   alignment: .leading)
            .background(VisualEffectView(material: .hudWindow, blendingMode: .behindWindow))
    }
}

/// День + вертикальная позиция строки (в системе координат скролла) — по этим маркерам
/// определяем, чей день сейчас у потолка списка.
private struct DayOffset: Equatable {
    let day: Date
    let minY: CGFloat
}

private struct DayOffsetKey: PreferenceKey {
    static let defaultValue: [DayOffset] = []
    static func reduce(value: inout [DayOffset], nextValue: () -> [DayOffset]) {
        value.append(contentsOf: nextValue())
    }
}

private struct RecordingRow: View {
    @Environment(AppState.self) private var app
    let recording: Recording

    /// Delete-with-undo: клик «Delete» не удаляет сразу, а запускает 5-секундный отсчёт с
    /// кольцом-прогрессом вместо «⋯». Клик по центру кольца отменяет; иначе по истечении — удаление.
    @State private var isPendingDelete = false
    @State private var ringProgress: CGFloat = 0
    @State private var cancelHovered = false
    @State private var deleteTask: Task<Void, Never>?

    private static let deleteDelay: TimeInterval = 5
    /// Прозрачность контента строки в КОНЦЕ отсчёта (старт — 1.0, гаснет плавно за `deleteDelay`).
    private static let dimmedOpacity: Double = 0.4

    private var isActive: Bool { app.playback.activeID == recording.id }
    private var isActivePlaying: Bool { isActive && app.playback.isPlaying }
    private var transcriptReady: Bool {
        if case .done = app.transcriptStatus(for: recording) { return true }
        return false
    }

    /// Прозрачность контента строки во время отсчёта удаления: плавно гаснет с 1.0 до `dimmedOpacity`
    /// СИНХРОННО с заполнением кольца — обе величины ведёт `ringProgress` (анимируется линейно за
    /// `deleteDelay` в `startPendingDelete`). Вне отсчёта `ringProgress == 0` → полная непрозрачность,
    /// а отмена (сброс `ringProgress = 0` без анимации) мгновенно возвращает строку в норму.
    private var contentOpacity: Double {
        1 - Double(ringProgress) * (1 - Self.dimmedOpacity)
    }

    var body: some View {
        HStack(spacing: Layout.space2) {
            Button {
                app.playback.toggle(recording,
                                    url: app.fileURL(for: recording),
                                    manifestDuration: recording.duration)
            } label: {
                Image(systemName: isActivePlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: Layout.iconColumn, height: Layout.iconColumn)   // увеличенная hit area
                    .contentShape(Rectangle())
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .disabled(app.isRecording)
            .help(isActivePlaying ? "Pause" : "Play")
            .accessibilityLabel(isActivePlaying ? "Pause" : "Play")
            .opacity(contentOpacity)

            VStack(alignment: .leading, spacing: Layout.noteSpacing) {
                RecordingNameField(recording: recording)
                Text("\(TimeFormat.dateString(recording.startedAt)) · \(TimeFormat.durationString(recording.duration))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(contentOpacity)

            // Fixed columns: the badges and "⋯" stand in the same place in every row.
            VideoBadge(recording: recording)
                .frame(width: Layout.iconColumn)
                .opacity(contentOpacity)

            TranscriptBadge(recording: recording)
                .frame(width: Layout.iconColumn)
                .opacity(contentOpacity)

            trailingControl
        }
        .padding(.vertical, Layout.rowPadding)
        .contextMenu { actionsMenuItems }
        .onDisappear { deleteTask?.cancel() }   // строка ушла из виду → отменяем отложенное удаление
    }

    /// Ширина правого слота. И «⋯»-меню, и кольцо отсчёта удаления живут в ОДНОМ фиксированном
    /// футпринте этой ширины: борд-лесс `Menu` на рантайме меряется по своему «идеалу», а не по
    /// ширине лейбла, поэтому без общего слота появление кольца сдвигало бы соседние бейджи
    /// (video/transcript). Слот делает футпринт постоянным — переключение не двигает строку.
    private static let trailingSlot = Layout.iconColumn

    /// Правый контрол: «⋯»-меню либо кольцо отсчёта удаления (когда `isPendingDelete`) — всегда
    /// в одном фиксированном слоте `trailingSlot`, поэтому переключение не двигает соседей.
    @ViewBuilder private var trailingControl: some View {
        ZStack {
            if isPendingDelete {
                deleteCountdown
            } else {
                moreActionsMenu
            }
        }
        .frame(width: Self.trailingSlot, height: Self.trailingSlot)
    }

    /// «⋯»-меню действий над записью. Лейбл — прозрачный на весь слот (ловит клик), а видимая
    /// «⋯» рисуется overlay'ем ПО ЦЕНТРУ слота. Так надо, потому что борд-лесс `Menu` резервирует
    /// место под скрытый индикатор-шеврон на трейлинге и смещает свой лейбл влево; overlay
    /// центрирует иконку ровно в той же точке, где кольцо удаления (концентрично, без сдвига).
    private var moreActionsMenu: some View {
        Menu {
            actionsMenuItems
        } label: {
            Color.clear.contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .overlay {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
        }
        .help("More actions")
        .accessibilityLabel("More actions")
    }

    /// Пункты меню (общие для «⋯» и правого клика). «Show text» неактивен, пока транскрипта нет.
    @ViewBuilder private var actionsMenuItems: some View {
        Button { app.export(recording) } label: { Label("Save as…", systemImage: "square.and.arrow.down") }
        Button { app.reveal(recording) } label: { Label("Show audio", systemImage: "folder") }
        Button { app.revealTranscript(recording) } label: { Label("Show text", systemImage: "text.bubble") }
            .disabled(!transcriptReady)
        Button {
            app.copyTranscript(recording, heading: "\(recording.name)\n\(TimeFormat.dateString(recording.startedAt)) · \(TimeFormat.durationString(recording.duration))")
        } label: { Label("Copy text", systemImage: "doc.on.doc") }
            .disabled(!transcriptReady)
        // A submenu, as "Export" is in Mac apps: the save panel then needs no format menu of its own.
        Menu {
            ForEach(TranscriptExport.Format.allCases, id: \.self) { format in
                Button(Self.exportTitle(format)) {
                    app.exportTranscript(recording, heading: "\(TimeFormat.dateString(recording.startedAt)) · \(TimeFormat.durationString(recording.duration))", as: format)
                }
                .disabled(!transcriptReady)   // each item too: a submenu's own "disabled" is not always heeded
            }
        } label: { Label("Export", systemImage: "square.and.arrow.up") }
            .disabled(!transcriptReady)
        switch app.transcriptStatus(for: recording) {
        case .none:
            Button { app.transcribe(recording) } label: { Label("Transcribe", systemImage: "plus.bubble") }
        case .queued, .running:
            Button { app.stopTranscribing(recording) } label: { Label("Stop transcribing", systemImage: "stop.circle") }
        case .done, .failed:
            EmptyView()
        }
        Divider()
        Button(role: .destructive) { startPendingDelete() } label: { Label("Delete", systemImage: "trash") }
    }

    /// Кольцо-прогресс отсчёта: заполняется за `deleteDelay`; в центре 🗑, при наведении → ✕ (отмена).
    private var deleteCountdown: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2)
            Circle()
                .trim(from: 0, to: ringProgress)
                .stroke(Color.red, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))   // старт сверху
            Image(systemName: cancelHovered ? "xmark" : "trash")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(cancelHovered ? Color.red : .secondary)
        }
        .frame(width: 26, height: 26)
        .frame(width: Self.trailingSlot, height: Self.trailingSlot)   // общий с «⋯»/play футпринт
        .contentShape(Circle())
        .onHover { cancelHovered = $0 }
        .onTapGesture { cancelPendingDelete() }
        .help("Cancel delete")
        .accessibilityLabel("Cancel delete")
    }

    /// Запуск отложенного удаления: кольцо стартует, отменяемый `Task` удаляет через `deleteDelay`.
    private func startPendingDelete() {
        guard !isPendingDelete else { return }
        cancelHovered = false
        ringProgress = 0
        isPendingDelete = true
        withAnimation(.linear(duration: Self.deleteDelay)) { ringProgress = 1 }
        deleteTask?.cancel()
        deleteTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.deleteDelay))
            guard !Task.isCancelled, isPendingDelete else { return }
            app.delete(recording)
        }
    }

    private func cancelPendingDelete() {
        deleteTask?.cancel()
        deleteTask = nil
        cancelHovered = false
        isPendingDelete = false
        ringProgress = 0
    }

    /// The formats of "Export", named as Windows' save dialog names them.
    static func exportTitle(_ format: TranscriptExport.Format) -> String {
        switch format {
        case .markdown: "Markdown…"
        case .srt: "SubRip subtitles…"
        case .vtt: "WebVTT subtitles…"
        }
    }
}

/// Иконка «есть видео» в строке записи (слева от бейджа транскрипции). Рисуется, только
/// если у записи есть видеофайл; клик → показать `.mp4` в Finder. Нет видео → ничего.
private struct VideoBadge: View {
    @Environment(AppState.self) private var app
    let recording: Recording

    var body: some View {
        if recording.videoFileName != nil {
            Button {
                app.revealVideo(recording)
            } label: {
                Image(systemName: "display")
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Show video")
            .accessibilityLabel("Show video")
        }
    }
}

/// Индикатор статуса транскрипции в строке записи. Когда транскрипт готов (`done`)
/// — это кнопка: клик открывает `.txt`. При ошибке (`failed`) клик перезапускает.
/// `queued`/`running` — клик останавливает (под указателем — значок «стоп»); `none` — кнопка «Transcribe» (ставит в очередь).
private struct TranscriptBadge: View {
    @Environment(AppState.self) private var app
    let recording: Recording
    @State private var hovered = false

    var body: some View {
        switch app.transcriptStatus(for: recording) {
        case .none:
            // Not transcribed and not queued ("Transcribe automatically" off): a click queues it.
            Button {
                app.transcribe(recording)
            } label: {
                Image(systemName: "plus.bubble")
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Transcribe")
            .accessibilityLabel("Transcribe")
        case .queued:
            stopButton(app.speechModel.isReady ? "Transcription queued" : "Waiting for speech recognition to be ready") {
                Image(systemName: "clock").foregroundStyle(.secondary)
            }
        case .running:
            stopButton("Transcribing") { ProgressView().controlSize(.small) }
        case .done:
            Button {
                app.openTranscript(recording)
            } label: {
                Image(systemName: "text.bubble")
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Open transcription")
            .accessibilityLabel("Open transcription")
        case .failed:
            Button {
                app.transcribe(recording)
            } label: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Transcription failed. Click to retry.")
            .accessibilityLabel("Retry transcription")
        }
    }

    /// Queued or running: its sign, a stop sign under the pointer; a click stops it.
    private func stopButton(_ state: String, @ViewBuilder sign: () -> some View) -> some View {
        Button {
            app.stopTranscribing(recording)
        } label: {
            sign()
                .opacity(hovered ? 0 : 1)
                .overlay { if hovered { Image(systemName: "stop.circle").foregroundStyle(.secondary) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .onHover { hovered = $0 }
        .onDisappear { hovered = false }
        .help("\(state). Click to stop.")
        .accessibilityLabel("Stop transcribing")
        .accessibilityValue(state)
    }
}

/// Имя записи: клик → инлайн-редактирование. Enter, потеря фокуса или клик в любое
/// другое место — сохранить; Esc — отмена. Коммит идемпотентен (флаг `isEditing`),
/// чтобы submit/blur/клик-мимо не сработали дважды; имя и имя файла синхронизирует
/// `AppState.rename`.
private struct RecordingNameField: View {
    @Environment(AppState.self) private var app
    let recording: Recording

    @State private var isEditing = false
    @State private var draft = ""
    @State private var clickMonitor: Any?
    @State private var availableWidth: CGFloat = 0
    @FocusState private var focused: Bool

    var body: some View {
        if isEditing {
            TextField("Name", text: $draft)
                .textFieldStyle(.plain)
                .fontWeight(.medium)
                .focused($focused)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onSubmit(commit)
                .onExitCommand(perform: cancel)
                .onChange(of: focused) { _, nowFocused in
                    if !nowFocused { commit() }
                }
                .onDisappear(perform: stopOutsideClickMonitor)
        } else {
            Text(recording.name)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GeometryReader { geo in
                        Color.clear.onChange(of: geo.size.width, initial: true) { _, w in
                            availableWidth = w
                        }
                    }
                )
                // Тултип — ТОЛЬКО при реальном переполнении (есть «…»); иначе nil → нет тултипа.
                .overlay(NameTooltip(text: isTruncated ? recording.name : nil))
                .contentShape(Rectangle())   // вся ширина строки кликабельна
                .onTapGesture(perform: startEditing)
        }
    }

    private static let nameFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)

    /// true, если имя не влезает в доступную ширину (SwiftUI рисует «…»). Ширина строки
    /// меряется шрифтом под стать `Text` (system body, medium); запас 0.5pt гасит шум.
    private var isTruncated: Bool {
        guard availableWidth > 0 else { return false }
        let needed = (recording.name as NSString).size(withAttributes: [.font: Self.nameFont]).width
        return needed > availableWidth + 0.5
    }

    private func startEditing() {
        draft = recording.name
        isEditing = true
        // Фокус — на следующем тике: TextField ещё не в иерархии в этом проходе.
        DispatchQueue.main.async { focused = true }
        startOutsideClickMonitor()
    }

    private func commit() {
        guard isEditing else { return }
        isEditing = false
        stopOutsideClickMonitor()
        app.rename(recording, to: draft)
    }

    private func cancel() {
        guard isEditing else { return }
        isEditing = false
        stopOutsideClickMonitor()
    }

    // Клик мимо поля (пустое место, кнопка, другая строка) завершает правку и
    // убирает каретку. AppKit сам по себе не снимает фокус с NSTextField при клике
    // по «пустоте», поэтому на время правки ловим mouse-down локальным монитором.
    // Клик ВНУТРЬ поля пропускаем — иначе нельзя было бы переставить каретку.
    private func startOutsideClickMonitor() {
        stopOutsideClickMonitor()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
            if !Self.clickHitsTextField(event) {
                DispatchQueue.main.async { commit() }
            }
            return event   // не глотаем событие — оконный drag/клики работают как раньше
        }
    }

    private func stopOutsideClickMonitor() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }

    /// true, если клик пришёлся внутрь активного поля ввода (поле-редактор — NSTextView,
    /// подкласс NSText): тогда правку не завершаем.
    private static func clickHitsTextField(_ event: NSEvent) -> Bool {
        guard let hit = event.window?.contentView?.hitTest(event.locationInWindow) else { return false }
        var node: NSView? = hit
        while let cur = node {
            if cur is NSText || cur is NSTextField { return true }
            node = cur.superview
        }
        return false
    }
}

/// Нативный AppKit-тултип. SwiftUI `.help` в этом прозрачном окне рядом с tap-жестом
/// не всплывает, поэтому кладём прозрачную накладку с `toolTip`. `hitTest` → nil:
/// клики проходят насквозь к тексту (правка по клику работает), а тултип-трекинг
/// AppKit от hitTest не зависит и показывает полное имя при наведении.
private struct NameTooltip: NSViewRepresentable {
    let text: String?

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughView()
        view.toolTip = text
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        nsView.toolTip = text
    }

    final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
