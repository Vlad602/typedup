# План: встроенный плеер для прослушивания записей

Ветка: `feature/audio-player`. Статус: **РЕАЛИЗОВАНО** (2026-06-17). Документация `PRD/01–04` и `README`
обновлены (§10). Этот файл — историческая справка по плану/аудиту; можно удалить после мержа в `main`.

> ✅ Реализовано: `PlaybackController.swift`, `Views/MiniPlayerView.swift`, `TimeFormat.swift`;
> правки `AppState`, `RecordingsListView`, `ContentView`, `VisualEffect`. Сборка `build-app.sh` + `diag` зелёные.
> Проверено вживую: мини-плеер выезжает сверху, играет, прогресс/громкость/время работают, синхрон строки↔бар,
> стоп при закрытии окна и quit. Аудио-нюансы (перемотка на слух, пауза/закрытие, блок при записи) — за пользователем (§9).

> Прошёл состязательный аудит (6 рецензентов против реального кода). Исправления черновика и закрытые
> пробелы помечены **[аудит]**. Решения пользователя от 2026-06-17 помечены **[U]**.

## 0. Принятые решения (§8 закрыт)
- **[U] Размещение:** мини-плеер **выезжает сверху и сдвигает контент вниз** (in-flow), а не overlay.
  Исходное требование «не двигать элементы» пользователем **смягчено** в пользу «пусть немного сдвигает вниз весь контент».
- **[U] Во время активной записи Play заблокирован** (микрофон рекордера перехватил бы воспроизведение через колонки).
- **[U] По концу записи — сброс позиции в 0** (бар остаётся видимым, повторный Play — с начала).
- Уже решено по умолчанию: метки времени показываем; громкость персистится (default 1.0); закрытие окна останавливает плеер.

---

## 1. Цель и объём

Прослушивать сохранённые записи **внутри приложения**: кнопка Play у каждой записи + единый мини-плеер
вверху окна (прогресс, перемотка, громкость, Play/Pause, закрыть).

**В объёме:** кнопка Play/Pause в строке; мини-плеер с Play/Pause, прогресс-полосой (клик/драг = перемотка),
громкостью, крестиком; плавное **выезжание сверху** со сдвигом контента; один активный трек.

**Вне объёма:** перемотка ±15 c, скорость, эквалайзер, плейлист, управление из меню-бара,
воспроизведение незавершённой записи, сохранение позиции между запусками, волноформа.

---

## 2. UX-спека

### 2.1 Кнопка у записи
- Кнопка Play **слева от названия** в каждой строке.
- Play у незаигранной записи → загрузить и играть, иконка → Pause.
- Pause → пауза без сброса позиции, иконка → Play, мини-плеер **остаётся**.
- Play у загруженной-на-паузе → продолжить с текущей позиции.
- Play у **другой** записи во время воспроизведения → переключиться (старая стоп), мини-плеер показывает новую.
- **[аудит]** Стиль: `.borderless` (тихий глиф), акцентный тинт **только** у активной строки.
- **[U]** Во время активной записи кнопки Play **неактивны** (см. §2.6).
- **[аудит]** Строка и мини-плеер синхронны: оба читают `app.playback.phase`/`activeID`/`isPlaying` **внутри `body`**
  (не кэшировать в init). Строка читает `activeID`/`isPlaying`/`phase`, **но не `currentTime`** (иначе список перерисовывается каждый тик).

### 2.2 Мини-плеер (вверху окна) — выезжает сверху **[U]**
- По умолчанию **скрыт**. Появляется при первом старте воспроизведения.
- **[U] Появление — in-flow:** бар — первый элемент в вертикальном стеке окна (под верхним отступом ~34 px
  для светофора), выезжает сверху (`.move(edge:.top)` + opacity) и **сдвигает остальной контент вниз**.
  Окно `.windowResizability(.contentSize)` → **высота окна плавно растёт** на высоту бара при показе и уменьшается при скрытии.
- **[аудит — упрощение от решения U]** Так как бар в потоке и ниже отступа 34 px, он **не перекрывает** ни заголовок,
  ни кнопки-светофоры → **никакого overlay, leading-инсета под светофор и хаков z-order не нужно**.
- Содержит: **Play/Pause**, **прогресс-полосу** (клик/драг = перемотка), **метки времени** (текущее/общее),
  **регулятор громкости**, **крестик «Закрыть»**.

### 2.3 Пауза
- Стоп, **позиция сохранена**, иконка → Play (строка и мини-плеер), плеер **не исчезает**.

### 2.4 Закрыть (крестик)
- Стоп, позиция сброшена, мини-плеер плавно уезжает вверх (контент возвращается), кнопки строк → Play.

### 2.5 Конец записи **[U] сброс в 0**
- **[аудит]** AVPlayer по умолчанию (`actionAtItemEnd = .pause`) встаёт на `currentTime == duration`, не на 0.
  Поэтому в `didPlayToEndTime` **явно** `seek(to:.zero)` + `currentTime=0`, `phase=.paused`. Бар остаётся виден.
  Повторный Play — с начала.

### 2.6 Прослушивание во время записи — заблокировано **[U]**
- Пока `app.isRecording == true` (вся сессия записи, включая паузу записи) кнопки Play **disabled**.
- **Если запись стартует во время воспроизведения** (авто-захват митинга или ручной старт) → активное воспроизведение
  **ставится на паузу** (`playback.pause()`); бар остаётся, но Play недоступен до конца записи.
- Причина: рекордер пишет физический микрофон (`captureMicrophone=true`, `micGain=2.5`) — при колонках воспроизведение
  попало бы в новый файл. `excludesCurrentProcessAudio` исключает только системный звук нашего процесса, не акустику в микрофон.

---

## 3. Движок воспроизведения

**Выбор: `AVPlayer` (`AVPlayerItem` + `AVURLAsset`).** **[аудит — обоснование исправлено]**
- **НЕ** из-за «багов AVAudioPlayer на фрагментированном mp4» (опровергнуто: `RecordingsStore` уже читает эти файлы
  через `AVAudioFile`; финализированные файлы имеют нормальный moov — `RecordingWriter.finish()` → `finishWriting`).
- Причина — эргономика: `addPeriodicTimeObserver` (плавный прогресс без ручного `Timer`), точная перемотка
  `seek(to:toleranceBefore:.zero,toleranceAfter:.zero)`, `player.volume`. AVAudioPlayer — допустимый запасной вариант.

**[аудит] Длительность — из манифеста, сразу.** `recording.duration` авторитетна (пауза-агностична; для orphan’ов —
из `AVAudioFile`). Использовать немедленно; **никакого async-гейта** на `asset.load(.duration)`. Вычисления доли — под
`guard duration > 0 && duration.isFinite`.

**[аудит] `duration == 0` = «неизвестно», не «непроигрываемо».** `RecordingsStore.audioDuration` возвращает 0, если
`AVAudioFile` не открыл файл (неполный orphan), но AVPlayer его часто играет. **Play не дизейблить по `duration==0`** —
единственный признак непроигрываемости — `AVPlayerItem.status == .failed`.

**Аудио-сессия:** на macOS `AVAudioSession` нет. AVPlayer выводит на устройство по умолчанию.

---

## 4. Архитектура и изменения по файлам

### 4.1 Новый тип `PlaybackController` (`Sources/Recorder/PlaybackController.swift`)
**[аудит] Состояние — явный enum фаз** (Bool’ы не выражают «грузится»/«ошибка»):

```
@MainActor @Observable final class PlaybackController {
    enum Phase: Equatable { case idle, loading(UUID), playing(UUID), paused(UUID), failed(UUID) }
    private(set) var phase: Phase = .idle
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0          // из манифеста (recording.duration)
    var volume: Float = 1.0                               // var — нужен для Binding (§4.6)
    private(set) var errorText: String?                  // UI-аффорданс ошибки (§4.8)
    // derived: activeID / isPlaying / isVisible — из phase
    func toggle(_ r: Recording, url: URL, manifestDuration: TimeInterval)
    func play(_ r: Recording, url: URL, manifestDuration: TimeInterval)
    func pause(); func resume()
    func seek(toFraction f: Double)
    func setVolume(_ v: Float, persist: Bool)            // persist=false на драге, true на onEnded
    func close()                                         // полный teardown + phase=.idle
    func stopIfActive(_ id: UUID)                        // для delete
}
```

- **[аудит] Один `AVPlayer` на жизнь контроллера.** Переключение трека — `replaceCurrentItem`; periodic observer — у player
  (добавить один раз); end-notification — у **item** (снимать со старого, вешать на новый при switch).
- **[аудит] Без NSObject.** Блочные API: `addPeriodicTimeObserver(forInterval:queue:.main){…}` и
  `NotificationCenter.addObserver(forName:.AVPlayerItemDidPlayToEndTime, object: item, queue:.main){…}` — оба `[weak self]`
  + `MainActor.assumeIsolated{…}` (идиома из AppState.swift). @Observable на не-NSObject под Swift 5 — норм. KVO `status`
  через `observe(\.status)` или `addObserver`.
- **[аудит] Teardown без `deinit`** (@MainActor-deinit не трогает main-state): весь снос — в `close()`/`stopIfActive`
  (removeTimeObserver у **того же** player → снять item-observer → `replaceCurrentItem(nil)`).
- **[аудит] Generation-guard:** счётчик инкрементится в `play()`/`close()`/`stopIfActive()`. Колбэки игнорируют событие,
  если поколение устарело или `notification.object !== currentItem` (Apple: блок может выполниться после `remove`).

### 4.2 Связь с `AppState`
- `let playback = PlaybackController()`; вьюхи читают `app.playback.*` (вложенный @Observable, read-only). Инвариант «AppState — точка входа UI» сохранён.
- **[аудит] Хук удаления — первой строкой `AppState.delete(_:)`, ДО `store.deleteFile`** (сейчас первая строка —
  `store.deleteFile`, AppState.swift:203): `playback.stopIfActive(recording.id)` (синхронно чистит состояние, не полагаясь
  на освобождение файла; стейл-колбэки гасит guard).
- **[U] Гейтинг записи (§2.6):** в `AppState.startRecording()` (после успешного старта) → `playback.pause()`, если что-то играет.
  Вьюхам выставлять `disabled(app.isRecording)` на Play-кнопки (строка и мини-плеер). Достаточно `isRecording` —
  он `@Observable`, UI обновится.
- **[аудит]** Export / Show-in-Finder активной записи безопасны (copy/reveal без эксклюзива) — спец-обработка не нужна.

### 4.3 UI: мини-плеер (`Sources/Recorder/Views/MiniPlayerView.swift` + `ContentView`)
- **[U] In-flow, не overlay.** В `ContentView` обернуть содержимое так, чтобы бар был первым элементом и сдвигал остальное:
  ```
  VStack(spacing: 0) {
      if app.playback.isVisible {
          MiniPlayerView()
              .environment(app)
              .transition(.move(edge: .top).combined(with: .opacity))
      }
      existingContent   // заголовок «Recorder», StatusCard, тумблер, список
  }
  .animation(.easeInOut(duration: 0.25), value: app.playback.isVisible)
  ```
  (или `withAnimation` вокруг мутаций фазы). Верхний отступ 34 px под светофор сохраняется на внешнем контейнере, бар — ниже него.
- Окно `.windowResizability(.contentSize)` → **высота растёт/уменьшается** при показе/скрытии бара. Это принято (§0). Проверить плавность (§9).
- **[аудит] Окно таскается за фон** (`isMovableByWindowBackground=true`). Бар — **не-перетаскивающий**: интерактивная подложка
  (`.contentShape(Rectangle())` на фоне бара), чтобы драг по полосе не двигал окно; проверить, что DragGesture скраббера выигрывает.
- **[аудит] Стекло (инвариант #11 / решение #23):** фон бара — **не-непрозрачный in-window материал** (`.regularMaterial`),
  **не** второй `NSVisualEffectView(.behindWindow)`; не трогать `isOpaque`/`backgroundColor`. Проверить, что стекло цело (§9).
- **[аудит] Ширина:** все контролы + паддинги должны влезать в принудительные ~380 px (≈308 pt полезных) — иначе компактнее.
- **Состав (слева направо):** Play/Pause · прогресс-полоса (растягивается) · метки времени · громкость · крестик.

### 4.4 UI: кнопка в строке (`Views/RecordingsListView.swift`, `RecordingRow`)
- Ведущая Play/Pause перед `VStack(name/date)`.
- `let isActive = app.playback.activeID == recording.id`; `let icon = (isActive && app.playback.isPlaying) ? "pause.fill" : "play.fill"`
  (читать `isPlaying` так, чтобы у активной строки `&&` не отсёк его).
- Действие: `app.playback.toggle(recording, url: app.fileURL(for: recording), manifestDuration: recording.duration)`.
- `.borderless`, тинт акцентом только при `isActive`. `.disabled(app.isRecording)` **[U]**. Export/trash — справа без изменений.
- **[аудит] Пустой список** (RecordingsListView.swift:22) не трогаем.

### 4.5 Прогресс-полоса с перемоткой
- Кастомная (`GeometryReader` + `DragGesture(minimumDistance:0, coordinateSpace:.local)`), не `Slider`.
- **[аудит] Доля = clamp(`value.location.x / width`, 0…1) и в `onChanged`, и в `onEnded`** — читать **location**, а не
  `translation`. Различение тап/драг убрать: клик = скрабинг нулевой длины, `seek` на `onEnded` всегда.
- **[аудит] `isScrubbing`** ставить на **первом `onChanged`**, снимать **в completion-хэндлере `seek(to:completionHandler:)`**
  (seek асинхронен). Перекрывающиеся seek’и коалесить (`pendingTarget`, отдавать последний). Пока seek в полёте — игнорировать тики observer’а.
- Защита доли от `duration<=0`/NaN перед делением.

### 4.6 Громкость
- `Slider(value: 0…1)` + иконка динамика. **[аудит] Биндинг через `@Bindable var pb = app.playback`** в `MiniPlayerView`,
  `$pb.volume` (из `@Environment` вложенный объект read-only).
- **[аудит] Persist на КОНЦЕ драга:** живое значение → `AVPlayer.volume` сразу; UserDefaults — в `onEditingChanged:false`.
  Чтение: `object(forKey:"playbackVolume") as? Double ?? 1.0` (иначе `float(forKey:)` отсутствующего ключа = 0.0 = «мьют»), clamp 0…1.

### 4.7 Форматтер длительности **[аудит]**
- Сейчас формат дублируется (`RecordingRow.durationString` + `AppState.elapsedString`). Метки времени бара — **единый helper**, не третья копия.

### 4.8 Ошибки воспроизведения (видимы пользователю) **[аудит]**
- На `AVPlayerItem.status == .failed` → `phase=.failed(id)`, `errorText`, показ **в баре мини-плеера** (или дизейбл/«тряска» кнопки строки).
  **Не** через `AppState.lastErrorText` (он привязан к записи и рендерится только при `!isRecording`, StatusCard.swift:29).

### 4.9 Закрытие окна во время воспроизведения **[аудит — решено]**
- Окно одиночное, приложение живёт в трее, контролов плеера в меню-баре нет → играющий без UI звук недопустим.
  **Стоп при закрытии окна** через AppKit `NSWindow.willCloseNotification` для главного окна (как термин-обработчики в AppState.init),
  **не** `.onDisappear` (ненадёжен для переоткрываемого `Window`, ложно срабатывает на hide/Space-switch). Проверить отсутствие ложных срабатываний.

### 4.10 Строки и сборка **[аудит]**
- Новые строки (тултипы/`.help`, метки, текст ошибки, a11y) — **инлайновые английские литералы** (решение #24); без
  `NSLocalizedString`/`.strings`. Если добавится ресурс-файл — обновить `Scripts/build-app.sh`.
- Новые файлы — только в таргете `Recorder`. **`swift build --product diag` должен собираться.**

### 4.11 Доступность **[аудит]**
- `.accessibilityLabel`/`.help` на иконочные Play/Pause/Close/громкость. Кастомный скраббер не доступен с клавиатуры/VoiceOver
  (в отличие от `Slider`) — добавить `.accessibilityElement` + adjustable-действие **или** явно принять компромисс. Опц.: пробел = Play/Pause.

---

## 5. Машина состояний воспроизведения **[аудит + U]**

```
                 toggle/play (если !isRecording)
   ┌────────┐ ───────────────► ┌──────────┐ status .readyToPlay ┌──────────┐
   │ idle   │                  │ loading  │ ──────────────────► │ playing  │
   │(скрыт) │ ◄── close() ───── │ (id)     │                     │ (id)     │
   └────────┘                  └────┬─────┘                     └────┬─────┘
        ▲                           │ status .failed                │ pause() / старт записи [U]
        │ close()/window-close      ▼                               ▼
        │                      ┌──────────┐                    ┌──────────┐
        └───────────────────── │ failed   │      resume()/     │ paused   │
        stopIfActive(delete)   │ (id)     │      toggle ◄────── │ (id)     │
                               └──────────┘                    └──────────┘
   конец файла: playing → (seek 0) → paused(id), currentTime=0, бар виден  [U]
   toggle(другая): любое → loading(новый id) → playing
   во время записи: Play disabled; старт записи во время playing → paused  [U]
```

| Переход | Триггер | Что происходит |
|---|---|---|
| idle → loading | Play (если `!isRecording`) | `replaceCurrentItem`, generation++, `isVisible=true`, observer’ы |
| loading → playing | `status==.readyToPlay` | `player.play()` |
| loading/любое → failed | `status==.failed` | `errorText`, видимый аффорданс (§4.8) |
| playing → paused | Pause **или старт записи [U]** | `player.pause()`, позиция сохранена |
| paused → playing | Play/resume (если `!isRecording`) | `player.play()` (если в конце — сперва seek 0) |
| любое → playing (другая) | Play у другой | стоп старой (снять item-observer), loading новой |
| playing → paused(конец) | `didPlayToEnd` (object===item) | seek 0, `currentTime=0`, бар виден |
| любое → idle | крестик / закрытие окна / `stopIfActive` | полный teardown |

Все мутации — `@MainActor`; реальные гонки только на async-границах AVPlayer (load/seek/доставка колбэков) —
закрыты generation-guard’ом, completion-хэндлером seek и проверкой `object`.

---

## 6. Пошаговая реализация

1. **`PlaybackController`**: enum-фазы, один AVPlayer, periodic+item observer’ы (`[weak self]`, assumeIsolated, generation-guard),
   KVO `status`, volume (persist на edit-end), `seek` с completion, `close`/`stopIfActive`, teardown, EOF→seek 0.
2. **`AppState`**: `let playback`; `stopIfActive` первой строкой `delete(_:)`; `playback.pause()` в `startRecording()` **[U]**.
3. **`RecordingRow`**: ведущая Play/Pause (`.borderless`, тинт у активной, `.disabled(app.isRecording)`), чтение `phase`/`activeID`/`isPlaying` в body.
4. **`MiniPlayerView`**: бар (материал/не-драг-окна, ширина ≤308pt), Play/Pause (`.disabled(app.isRecording)`), метки, громкость (`@Bindable`), крестик, аффорданс ошибки.
5. **Прогресс-полоса**: GeometryReader+DragGesture (location-доля, isScrubbing до completion, коалесинг), защита от duration<=0.
6. **`ContentView`**: in-flow `VStack(spacing:0){ if isVisible {bar.transition} ; content }` + `.animation(value:isVisible)`; единый форматтер (§4.7).
7. **Закрытие окна**: `NSWindow.willCloseNotification` → `playback.close()`.
8. **Сборка** `bash Scripts/build-app.sh` + `swift build --product diag`; ручная проверка §9.
9. **Документация** §10 (DoD).

---

## 7. Edge cases (учтены)

| # | Случай | Решение |
|---|---|---|
| E1 | Старт второй записи при играющей первой | generation++, снять item-observer старой, `replaceCurrentItem`, играть новую |
| E2 | Удаление активной записи | `stopIfActive` первой строкой `delete()`, синхронный teardown, guard гасит стейл-колбэки |
| E3 | Конец файла | `didPlayToEnd`(object===item) → seek 0 + `currentTime=0` + paused, бар виден **[U]** |
| E4 | Перемотка за пределы / `duration<=0`/NaN | clamp; деление под `guard duration>0 && isFinite` |
| E5 | **Запись идёт + Play** | **заблокировано [U]**; старт записи во время playing → playing ставится на паузу (§2.6) |
| E6 | `status==.failed` | видимый аффорданс (§4.8); **Play не дизейблить по `duration==0`** |
| E7 | `recording.duration==0` у orphan’а | играбелен → пробовать; длительность взять у плеера |
| E8 | Длительность | манифестная сразу, без async-гейта |
| E9 | Закрытие окна при воспроизведении | стоп через `NSWindow.willCloseNotification` (§4.9) |
| E10 | Завершение приложения | плеер транзиентен |
| E11 | Observer после teardown/switch | generation-guard + `object===currentItem`; remove у того же player до nil |
| E12 | Быстрые клики / перекрывающиеся seek | идемпотентные pause/resume; коалесинг seek’ов; `isScrubbing` до completion |
| E13 | Тик observer’а перетирает драг/seek | `isScrubbing` с первого onChanged до seek-completion; игнор тиков при pending seek |
| E14 | Новая авто-запись в список при прослушивании | `ForEach` по `id` стабилен; но **старт записи поставит playback на паузу [U]** и заблокирует Play |
| E15 | Replay после конца | EOF уже сделал seek 0 → Play с начала |
| E16 | Громкость 0 / нет ключа | дефолт 1.0 через `object(forKey:) as? Double ?? 1.0` |
| E17 | Очень короткая (<3 c) / длинная (>1 ч) | короткая: бар сразу 100% в конце без мигания; длинная: интервал observer’а ~0.2–0.25 c, без скачка |
| E18 | Export / Show-in-Finder активной | безопасно, на плеер не влияет |
| E19 | Первый запуск, 0 записей | пустой стейт цел; первый Play играет сразу (манифестная длительность) |
| E20 | Двойной таймер (elapsed записи + currentTime плеера) | разные observable-свойства в разных вьюхах → непересекающиеся перерисовки (при записи Play всё равно заблокирован) |
| E21 | Высота окна при показе/скрытии бара **[U]** | растёт/уменьшается плавно (`.contentSize`); проверить отсутствие рывков |

---

## 8. Вопросы пользователю — ЗАКРЫТЫ (см. §0)
Все три решены: размещение (in-flow, сдвиг вниз), Play при записи (блокировать), конец файла (сброс в 0).
Опционально оставлены дефолты: метки времени — показываем; громкость — персистится; закрытие окна — стоп.

---

## 9. Проверка (ручная — аудио)

Сборка `bash Scripts/build-app.sh` и `swift build --product diag` без ошибок. В `Recorder.app`:
1. Play у записи → звук, иконка → Pause, бар **выехал сверху**, контент сдвинулся вниз, **высота окна плавно выросла**, стекло цело.
2. Pause → стоп, позиция сохранена, иконка → Play (строка и бар), плеер на месте.
3. Pause из мини-плеера → иконка строки флипнулась (и наоборот) — синхронность.
4. Клик в разные точки полосы → перемотка туда; драг → плавный скраб без «отскока».
5. Громкость меняет звук; на старте звук слышен (не мьют). Крестик → стоп + бар уехал вверх, контент вернулся, высота окна вернулась.
6. Play одной, затем Play другой → переключение.
7. Доиграть до конца → стоп, позиция 0, бар виден; повторный Play — с начала.
8. Удалить играющую запись → стоп, бар скрылся, без глюков/крэша.
9. Драг по бару (не по контролу) не двигает окно; кнопки светофора работают (бар ниже них — не перекрывает).
10. Закрыть окно при воспроизведении → звук остановился; переоткрыть из трея — плеер скрыт.
11. Битый/нулевой файл → видимая ошибка, не тихий no-op. Orphan с `duration 0` → играется.
12. **[U]** Начать запись (или авто-захват) во время воспроизведения → playback встал на паузу, Play-кнопки disabled; после конца записи — снова активны.
13. (Опц.) Очень короткая (<3 c) и длинная (>1 ч) записи.

> Аудио проверяется только вживую — не утверждать «работает» без подтверждения пользователя.

---

## 10. Документация (Definition of Done — после реализации)

| Файл | Что обновить |
|---|---|
| `PRD/01-decisions.md` | **#30 [U]** «встроенный плеер»: in-flow-бар со сдвигом контента (исходное «не двигать» смягчено пользователем); блокировка Play во время записи; сброс в 0 на конце. Под-заметки **[D]**: AVPlayer-ради-плавности (не из-за фрагментации); EOF→seek 0; стоп при закрытии окна. **[аудит]** #28 занят, лог немонотонный — #30 свободен, перепроверить |
| `PRD/02-features.md` | новая функция «Воспроизведение записей (мини-плеер)» |
| `PRD/03-state-map.md` | состояния плеера idle/loading/playing/paused/failed + гейтинг записи |
| `PRD/04-ai-context-map.md` | новые файлы `PlaybackController.swift`, `Views/MiniPlayerView.swift`; **новые инварианты**: (a) бар in-flow вверху VStack, под отступом 34 px → окно `.contentSize` растёт при показе (намеренно); (b) AVPlayer-не-AVAudioPlayer и почему; (c) снятие observer’ов/teardown в close, не deinit; (d) Play заблокирован во время записи (микрофон); **константа** `playbackVolume`. Добавить каталог `PRD/plans/` в «Карту файлов» |
| `README.md` | пользовательское описание прослушивания и мини-плеера |
| этот файл | **[аудит]** после DoD — удалить или пометить «superseded» |

---

## 11. Риски

- **R1.** Утечка воспроизведения в запись — закрыта блокировкой Play во время записи **[U]**.
- **R2.** Окно таскается за фон vs драг скраббера — не-драг подложка бара; проверить вживую.
- **R3.** Рывки высоты окна при показе/скрытии (`.contentSize`) — проверить плавность анимации (§9.1/9.5).
- **R4.** Утечки/крэши observer’ов AVPlayer — `[weak self]`, removeTimeObserver у того же player, generation-guard, teardown в `close()`.
- **R5.** Ширина бара не влезает в 380 px — компактные контролы; проверить (§9).
- **R6.** Тихий провал Play — видимый аффорданс (§4.8), не через `lastErrorText`.
