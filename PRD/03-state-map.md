# Карта состояний

Три связанных уровня состояний: **детект митинга**, **запись** и **производные UI**
(текст статуса, иконка трея). Источник истины — `AppState` (`@Observable`, `@MainActor`).

---

## 1. Детект митинга (`MeetingMonitor` → `AppState.isMeetingActive`)

```
        ┌──────────────────────────────┐
        │   notInCall (нет митинга)     │
        └──────────────┬───────────────┘
                       │ семья процессов источника держит вход И выход
                       │ (N подряд активных опросов: app ~3 c / browser ~6 c)
                       ▼
        ┌──────────────────────────────┐
        │   inCall (митинг идёт)        │  activeMeetingName = "Zoom" / "Chrome" / …
        └──────────────┬───────────────┘
                       │ источник звонка неактивен
                       ▼
        ┌──────────────────────────────┐   источник вернулся   ┌─────────┐
        │   quiet (звонок затих)        │ ────────────────────▶ │ inCall  │ (удержанный звук → в файл)
        └──────────────┬───────────────┘                        └─────────┘
                       │ 30 c без него, или другое приложение набрало порог старта
                       ▼
                   notInCall (удержанный звук выброшен; другое приложение → сразу новый inCall)
```

- Опрос: каждые 1.5 c (`MeetingMonitor.pollInterval`).
- Старт: `startStreak` подряд активных опросов — **2 для нативных приложений** (~3 c), **4 для
  браузеров** (~6 c: браузерный сигнал слабее, фильтрует голосовой ввод под музыку). Порог = минимум
  среди активных источников (активное нативное приложение не ждёт браузерного порога).
- Логика — `CallDebouncer` (`RecorderLogic`), чистая, на тестовых часах проверяет `call-debounce-test`.
- Тишина: `stopGrace = 30 c` (`CallDebouncer`). Пока звонок «затих», `AppState.isCallQuiet = true`,
  запись держит звук в памяти (`CallRecorder.hold` → `releaseHold` при возврате; при конце — выброс в
  `stop()`). Другой источник, набравший порог старта, пока звонок затих, — новый звонок (старый
  кончается сразу). Второй источник рядом с живым звонком ничего не меняет.
- Сигнал «активно» = `isRunningInput && isRunningOutput` у семьи процессов источника (главный + хелперы;
  вход и выход могут быть в разных процессах). Источники и их bundle-префиксы — `MeetingSources.all`;
  включённый набор задаётся тумблерами настроек (`detectMeetingApps`/`detectBrowserMeetings`).

---

## 2. Запись (`AppState`: `isRecording`, `isPaused`)

```
            ┌───────────────────────┐
            │   idle (нет записи)    │◄───────────────┐
            └───────────┬───────────┘                 │
                        │ startRecording()            │
                        │ (авто или ⏺ вручную)         │ stopRecording()
                        ▼                              │ (⏹ или конец митинга)
            ┌───────────────────────┐                 │
       ┌───►│  recording (идёт)     │─────────────────┤
       │    └───────────┬───────────┘                 │
 resume│                │ pauseRecording() (⏸)         │
 (▶)   │                ▼                              │
       │    ┌───────────────────────┐                 │
       └────│  paused (на паузе)    │─────────────────┘
            └───────────────────────┘   stopRecording() (⏹)
```

| Переход | Триггер | Что происходит |
|---|---|---|
| idle → recording | автозахват обнаружил митинг, **или** кнопка ⏺ | создаётся `CallRecorder`, открывается файл, идёт запись |
| recording → paused | кнопка ⏸ | `setPaused(true)`, аудио отбрасывается, таймер замирает |
| paused → recording | кнопка ▶ | `setPaused(false)`, запись продолжается в тот же файл |
| recording/paused → idle | кнопка ⏹, **или** конец митинга при автозахвате | файл финализируется и попадает в список |
| recording/paused → (то же состояние) | захват оборвался: 3 с без системного звука (сторож `CoreAudioCapture` — например, пропало устройство вывода); у запасного способа — система убила SCStream (`-3821`, напр. low-disk purge) | `restartCapture()`: новый захват, **тот же файл/запись**; ≤3 подряд, иначе → idle с сохранением (решение #42) |

**Время:** `currentRecordedTime() = accumulatedTime + (now − segmentStartedAt)`. На паузе
`segmentStartedAt = nil`, поэтому таймер и итоговая длительность не учитывают паузы.
Обрыв/рестарт стрима на учёт времени не влияет (запись формально не прерывается).

**Важно:** автозахват стартует только из `idle`; ручная пауза/стоп не конфликтуют с детектом.
Если пользователь сам остановил запись во время идущего митинга (`userStoppedCurrentCall = true`),
автозахват не перезапускает её до конца этого митинга — в том числе после перезапуска приложения:
остановка записывается в настройки (`StoppedCall`), и запуск, который в первые 20 с находит звонок в той
же программе не позже чем через 15 минут после последней отметки, считает его тем же звонком. Запись,
начатая кнопкой, флаг снимает. Выход из приложения во время записи флаг не ставит.

---

## 3. Производное: текст статуса (`AppState.statusText`)

UI на английском (см. решение #24). Значения `statusText`:

Где `via` = « · <имя источника>» (напр. « · Zoom», « · Chrome»), если `activeMeetingName` задано.

| Условие | Текст (EN) |
|---|---|
| `isRecording && isPaused` | "Recording paused" |
| `isRecording` | "Recording" |
| `isMeetingActive && !autoCapture` | "Meeting in progress{via} · auto-capture off" |
| `isMeetingActive && userStoppedCurrentCall` | "Meeting in progress{via} · recording stopped" |
| `isMeetingActive` | "Meeting detected{via}…" |
| иначе | "No active meeting" |

## 4. Производное: индикатор и иконка трея

| Состояние | Точка в карточке | Иконка в трее |
|---|---|---|
| idle | серая | `waveform` (монохром) |
| recording | 🔴 красная | 🔴 `record.circle.fill` (красный) |
| paused | 🟠 оранжевая | 🟠 `pause.circle.fill` (оранжевый) |

## 5. Производное: контролы в карточке (`StatusCard`)

В простое — одна кнопка-меню записи; во время записи слева от пауза/стоп — контрол экрана (см. §8).

| Состояние | Кнопки |
|---|---|
| idle | ⏺ ▾ (Start audio record / Start video record) |
| recording, аудио (`off`/`placeholder`) | 🖥 Start screen record · ⏸ Pause · ⏹ Stop |
| recording, видео (`capturing`) | 🖥⃝ ▾ (Stop screen recording / Change recorded window) · ⏸ Pause · ⏹ Stop |
| paused | (контрол экрана как выше) · ▶ Resume · ⏹ Stop |

---

## 6. Воспроизведение (`PlaybackController.phase`)

Независимая от записи машина (плеер прослушивания). Источник истины — `PlaybackController`
(`@Observable`, `@MainActor`), живёт в `AppState.playback`.

```
                 toggle/play (если !isRecording)
        idle ───────────────► loading(id) ──readyToPlay──► playing(id)
       (скрыт) ◄── close() ───────┬                            │
          ▲                       │ status .failed             │ pause() / старт записи
          │ close() /             ▼                            ▼
          │ window-close /     failed(id)                   paused(id)
          │ stopIfActive  ◄── resume()/toggle ──────────────────┘
          └──────────────
   конец файла: playing → seek(0) → paused(id), currentTime=0, бар виден
   toggle(другая запись): любое → loading(новый id) → playing
```

- `isVisible = phase != .idle`; `isPlaying = phase == .playing`; `activeID` — id из любой не-idle фазы.
- **Длительность** — из манифеста (`recording.duration`), без async-гейта; деление доли — под `duration > 0 && isFinite`.
- **Перемотка** — `seek` с completion-хэндлером; `isScrubbing` держится до завершения seek; перекрытия коалесятся.
- **Async-границы** (status-KVO, completion перемотки, periodic observer) защищены счётчиком `generation`
  и проверкой `notification.object === currentItem` от устаревших колбэков.
- **Гейтинг записи:** пока `AppState.isRecording`, кнопки Play `disabled`; `startRecording` зовёт
  `pauseForRecording()` (микрофон иначе перехватил бы воспроизведение через колонки).

| Переход | Триггер | Что происходит |
|---|---|---|
| idle → loading | Play (если `!isRecording`) | `replaceCurrentItem`, `generation++`, бар появляется |
| loading → playing | `status==.readyToPlay` | `player.play()` |
| → failed | `status==.failed` | `errorText`, видимый аффорданс в баре |
| playing → paused | Pause / старт записи | `player.pause()`, позиция сохранена |
| paused → playing | Play/Resume | играем (если на конце — сперва `seek 0`) |
| → idle | крестик / закрытие окна / удаление активной | полный teardown |

---

## 7. Транскрипция (`AppState.transcriptStatus[id]: TranscriptStatus`)

Состояние транскрипции на **каждую запись** (по `id`). Источник — `AppState.transcriptStatus`
(`@Observable`), которое ведёт фоновая `TranscriptionQueue` (actor) через колбэк `applyTranscriptStatus`.

```
                enqueue (stopRecording / backfill при старте / retryTranscript)
   none/failed ───────────────────────► queued
        ▲                                  │ берётся из очереди (по одному за раз)
        │ retry                            ▼
        │                              running ──ASR+диаризация+склейка+запись .txt──► done
        │                                  │
        └────────── failed ◄───────────────┘ (любая ошибка пайплайна)
```

| Переход | Триггер | Что происходит |
|---|---|---|
| none → queued | конец записи (`stopRecording`), backfill в `init` — оба только при `autoTranscribe` и не для записи с `transcribeWhenAsked`; кнопка **Transcribe** в строке / «⋯»; импорт своего файла («Transcribe a file…», features §29) — всегда, выключатель не смотрится | id ставится в очередь, бейдж «часы» |
| (конец записи) → none | `autoTranscribe` выключен | запись помечается `transcribeWhenAsked`, в строке кнопка **Transcribe** (`plus.bubble`); после перезапуска остаётся `none` и при включённом выключателе |
| queued → running | очередь дошла до задачи **и подготовка моделей закончилась** (`ModelSetup.run()`, §9) | декод 16 кГц → WhisperKit (ASR) + FluidAudio (диаризация), спиннер. Пока модели качаются, задача остаётся `queued` («Waiting for speech recognition to be ready») |
| running → done | `.txt` записан | пишется `Transcripts/<basename>.txt`, `recording.transcribedAt = now` (persist), бейдж 💬 |
| running → failed | ошибка (моделей нет: подготовка не удалась, например без сети; сбой движка) | бейдж ⚠️, в меню «retry»; когда подготовка моделей после неудачи всё же удалась — ставится заново сама |
| queued / running → none | **Stop transcribing**: клик по значку, на Маке и «⋯» (`TranscriptionQueue.stop`; Windows — `transcription::stop`) | из очереди или процесс убит; `transcribeWhenAsked = true`, сама не начнётся; статус ставит очередь, не строка: иначе опоздавший `running` остался бы навсегда |
| done (если `.txt` уже есть) | повторный enqueue | пропуск (идемпотентность) |

- **Транзиентность:** `queued`/`running` живут только в памяти текущей сессии. После перезапуска
  статус выводится из диска: есть `Transcripts/<basename>.txt` (или `recording.transcribedAt != nil`)
  → `done`, иначе backfill снова поставит в очередь (если `autoTranscribe` включён и запись не
  `transcribeWhenAsked`; иначе — `none` с кнопкой **Transcribe**).
- **Windows** — то же: `transcription::State` держит `queued` (отправлено, не взято), `running`,
  `failed`; остановленная — `running = None` сразу, по нему же воркер узнаёт, что пора закончить;
  строка без `.txt` и вне этих множеств — `none` (кнопка Transcribe). `add` при выключенном
  выключателе не ставит в очередь, а пишет путь в `settings.json` (`transcribe_when_asked`); `left_over`
  при запуске пропускает их и при выключенном берёт только те, где нажали Transcribe
  (`transcribe_requested`; на Маке — `transcribeWhenAsked == false`): нажатие переживает выход.
- **Очистка старых записей** (features §28) смотрит на эти состояния: `queued` и `running` (и на Маке —
  запись в плеере) не удаляются; на Маке — и запись, чьего аудио сейчас нет, и та, у которой не ушёл в
  Корзину хоть один файл (остаётся в списке); оба — не трогают файл, который вернули из Корзины. Проход: при запуске и раз в час; на Windows пропускается целиком,
  пока идёт запись (`recorder::recording`).
- **Сторона — по дорожке, люди внутри стороны — по голосу.** У записи в три дорожки системная —
  собеседники, микрофон — комната; каждая сторона расшифровывается и диаризуется на своей дорожке
  (`CallSides`). И в микрофоне, и в звонке может быть несколько человек — их различает диаризация.
  Старые записи с одной дорожкой — по голосу на миксе.
- **База голосов живёт одну запись:** внутри `running`, непосредственно перед диаризацией,
  `RecordingSpeakerSession` очищает `speakerManager`; после возврата или ошибки очищает через
  `defer`. Во время обработки чанков одной записи база сохраняется. UI-состояния очереди не меняются.
- **`running` = идёт процесс расшифровки этой записи** (с 2026-11-12, `TranscriptionWorker`): очередь
  запускает его на каждую запись и ждёт выхода. Вышел с кодом 0 — `.txt` пишется, `done`; упал, вышел с
  ошибкой или превысил лимит времени — `failed` с причиной («the transcription process crashed (signal
  11)», «took longer than … and was stopped» и т. п.), очередь идёт дальше. Модели живут только в этом
  процессе: у приложения их нет ни до, ни во время, ни после.
- **Off-main / off-realtime:** очередь — `actor` в приложении, движок — в отдельном процессе; путь
  записи (#6) не затрагивается (читается уже финализированный `.m4a`, точнее его клон).

---

## 8. Запись экрана (`AppState.screenCaptureState: ScreenCaptureState`)

Опциональный слой поверх записи. Пока `off` — видеофайла нет. Как только экран включили (первый раз за
сеанс), движок `ScreenRecorder` создаётся и живёт до стопа, а видеофайл пишется **на всю длину**:
реальный кадр в `capturing`, чёрный «No picture» в `placeholder`.

```
   ┌──────────────────────────────┐
   │   off (видео не пишется)      │  ← сброс при stopRecording
   └──────────────┬───────────────┘
      кнопка экрана → пикер → выбор
                   ▼
   ┌──────────────────────────────┐   меню «Stop screen recording»
   │   capturing (реальный кадр)   │ ───────────────────────────────┐
   └──────────────┬───────────────┘   onError (падение стрима)       ▼
                  ▲                                        ┌──────────────────────┐
                  └── пикер (повторное включение) ──────── │ placeholder (No pic.) │
                                                           └──────────────────────┘
```

| Переход | Триггер | Что происходит |
|---|---|---|
| off → capturing | меню «Start video record» (из простоя, стартует и запись) или кнопка «Start screen record» (во время аудио) → пикер | `beginScreenEngine(offset:filter:)`: 2-й SCStream, back-fill `[0, offset)`, тее аудио |
| capturing → placeholder | меню «Stop screen recording» | `switchToPlaceholder()`: стрим стоп, таймер пишет чёрный «No picture» |
| placeholder → capturing | кнопка «Start screen record» → пикер | `switchToCapture(filter:)`: новый стрим |
| capturing → capturing | меню «Change recorded window» → пикер | `switchToCapture(filter:)`: смена таргета без остановки файла |
| capturing → placeholder | `onError` (окно закрыли / грант отозвали) | `handleScreenError()`: запись и файл живут дальше |
| capturing/placeholder → off | `stopRecording` (⏹ / конец митинга / Quit) | `ScreenRecorder.finish()` финализирует `.mp4`, `videoFileName` в манифест |

- **Синхрон с аудио — master clock из тее-семплов** (`offset + тее/48000`); пауза записи замораживает
  тее → видео встаёт в лок-степе (отдельной паузы видео нет). Инварианты #19–#20 в `04`.
- **Авто-захват хадла стартует только аудио** — экран всегда включается вручную (нужен пикер).
- **Один таргет за раз** (свой in-app пикер `ScreenPickerView`: экраны + окна из `SCShareableContent`).

**Разрешение «запись экрана»** (нужно только видео; спрашивается в окне выбора экрана, `ScreenPickerView`):

| Переход | Триггер | Что происходит |
|---|---|---|
| screenRecordingAsked: false → true | первое «Allow…» в окне выбора экрана | системное окно macOS (один раз за жизнь приложения) → System Settings; дальше кнопка «Open Settings…» открывает список сразу |
| screenRecordingNeedsRestart: false → true | включили в System Settings, пока приложение работало (узнаётся у свежего процесса, раз в 2 с, пока разрешение запрошено и не видно) | панель: «Switched on… has to restart to use it» + «Restart Typed Up» |
| screenRecordingNeedsRestart: true → false | выключили обратно; либо разрешение стало видно | панель как прежде |
| screenRecordingAllowed: false → true | перезапуск после включения: «Restart Typed Up», «Quit & Reopen» от macOS или любой другой | работающее приложение само разрешения не увидит никогда — только следующий запуск; с разрешением окно показывает список экранов и окон |

---

## 9. Модели расшифровки (`AppState.speechModel: ModelSetup.Phase`)

Подготовка моделей при запуске (`ModelSetup`, `RecorderTranscription/ModelSetup.swift`). Один прогон за раз:
кто спросил во время прогона (запуск, «Retry», очередь расшифровки), ждёт его; после `ready` спрашивать
бесплатно.

```
 запуск ─► checking ──(Whisper целиком на диске; первая загрузка уже была)──────────────► ready
              │ Whisper не весь                    │ первой загрузки этой модели ещё не было   ▲
              ▼                                    ▼                                          │
        downloading(доля) ──скачан──► preparing (первая загрузка + выгрузка) ─────────────────┘
              │ ошибка                     │ ошибка
              ▼                            ▼
           failed ──── через 60 с / «Retry» / очередь перед записью ──► checking …
```

| Переход | Триггер | Что происходит |
|---|---|---|
| → checking | запуск, повтор | модели голосов (один раз за процесс): на диске и с отметкой — ничего; нет — только скачивание; на диске без отметки — одна загрузка для проверки (§16 в `02-features.md`). Потом проверка Whisper на диске; в окне ничего не видно |
| checking → downloading | на диске не вся модель | `WhisperKit.download`; доля = байты на диске / 626 718 238, раз в 0,5 с, целыми процентами; `nil` — ещё ничего не найдено (полоса без процента) |
| → preparing | `speechModelPrepared` в `UserDefaults` ≠ модель | загрузка с `prewarm`, сразу `unloadModels()`; ключ пишется после успеха |
| → ready | всё прошло | очередь больше не ждёт; если до этого были неудачи — упавшие расшифровки ставятся заново |
| → failed | любой шаг упал (нет сети…) | строка «isn’t downloaded yet» + «Retry», повтор раз в 60 с (`AppState.startSpeechModelSetup`) |

- Видно в окне (строка над списком, `speechModelShown`: downloading / preparing / failed), в меню трея и в
  окне знакомства (§10). `checking` при уже скачанной модели — несколько секунд при каждом запуске, без строки.
- **Settings → Transcripts → «Speech recognition»** (2026-11-30) показывает **любое** состояние, включая
  `checking` и `ready` (полоса: downloading — со значением, checking / preparing — без; failed — «Retry»).
  Windows: то же из `Model` очереди расшифровки (`Checking` / `Downloading(%)` / `Missing` / `Ready`), окно
  Settings перерисовывается по событию `settings-changed`, которое шлёт `transcription::change`.

### Модель имён (`AppState.nameModel: NameModelSetup.Phase`)

Отдельный прогон (`NameModelSetup`), расшифровку не держит: без модели подписывается только владелец.
Идёт, только пока имена других людей включены (`AppState.findsNames`: выбор в настройках, а без него —
включено от 12 ГБ памяти, `MemoryUse.roomForNames`). Выключены — прогон не начинается, повторы после
неудачи прекращаются, строки о модели в окне и в меню не показываются, в окне знакомства — «Off»;
включили — прогон начинается (или сразу `ready`, если файл уже на диске). Скачивание, которое уже
идёт, выключатель не останавливает — файл просто не используется.

```
 запуск ─(файл есть, отметка есть)────────────────────────────────────────────────► ready
    │ нет
    ▼
 waiting ──(модель расшифровки скачана: её фаза preparing / ready)──┐
                                                                    ▼
        (файл нужного размера без отметки) ─────────────────► verifying ──sha256 совпал──► ready
                                                                 ▲    │ не совпал: файл удалён
        downloading(доля) ──скачан───────────────────────────────┘    ▼
              ▲   │ ошибка / нет места                         downloading … / failed
              │   ▼
              └─ failed(noSpace | other) ── через 60 с / «Retry» ──► снова
```

| Переход | Триггер | Что происходит |
|---|---|---|
| → ready сразу | при запуске файл на месте, нужного размера, со скрытой отметкой | ни сети, ни пересчёта sha256 |
| waiting → downloading | модель расшифровки скачана (`AppState.speechModelChanged`) **и имена включены**, либо имена включили позже; места хватает | `HubApiWrapper.snapshot` на закреплённой ревизии; доля — байты на диске |
| → verifying | файл целиком на диске (после скачивания или положен заранее) | sha256 всего файла, ~2 с |
| verifying → ready | совпал с закреплённым | скрытая отметка рядом с файлом; `installedURL` начинает отдавать путь |
| verifying → downloading / failed | не совпал | файл удалён; положенный заранее — качается сразу, скачанный — со следующей попытки |
| → failed(noSpace) | свободно меньше, чем осталось скачать + 0,5 ГБ | строка «not enough disk space (needs N GB)» + «Retry» |
| → failed(other) | ошибка скачивания (нет сети…) | строка «aren’t downloaded yet. No internet?» + «Retry»; повтор раз в 60 с |

---

## 10. Разрешения и окно знакомства (`AppState.needsPermissions`, `setupVisible`)

| Переход | Триггер | Что происходит |
|---|---|---|
| setupVisible = true | запуск, пока `needsPermissions` (или с `--show-setup`); «Set Up…» в карточке; «Finish Setup…» в трее | лист `SetupView` поверх главного окна |
| setupVisible = false | «Later» / «Done» | лист закрыт; подсказка в карточке остаётся, пока разрешений нет |
| microphoneAccess: notAsked → allowed/denied | «Allow…» → системный запрос | ответ — сразу в лист |
| systemAudio: notAsked → (проверка) | «Allow…» в строке System Audio | `SystemAudioCheck` в фоне: неслышный тон через tap на само приложение; на первом запуске tap macOS задаёт свой вопрос. Пока идёт — индикатор и «If macOS asks about recording system audio, allow it.» |
| (проверка) → allowed | тон услышан | галочка; ответ — в настройки (`systemAudio`) |
| (проверка) → denied | тон играл, tap не отдал ничего | «Switched off. Turn on … under “System Audio Recording Only”», «Open Settings…», ссылка «Switched on? Check again» |
| (проверка) → notAsked, `systemAudioUnanswered` | вопрос macOS провисел минуту без ответа | «macOS’s question closed before it was answered…»; в следующий раз macOS спросит снова |
| (проверка) → без изменений, `systemAudioCheckFailed` | проверка не запустилась (не пошёл вывод звука) | «Couldn’t check just now…»; что было известно, остаётся |
| denied → (проверка) | возврат в приложение при открытом листе (`didBecomeActive`); ссылка «Check again»; запуск приложения | вопроса не приносит: ответ у macOS есть |
| allowed → (проверка) | через 5 с после записи через tap, в которой системный звук — ровные нули, или которая не стартовала (`verifySystemAudioSoon`) | тишина это или звук отобрали в System Settings — различит проверка; отобрали → denied, подсказка в карточке и «Finish Setup…» в трее |
| любое → allowed | запись через tap услышала звук Мака (`systemAudioHeard`) | — |
| allowed/denied → notAsked | запуск, а микрофон на этом Маке ещё не спрашивали (новый Мак, сброс разрешений) | запомненный ответ забыт: оба разрешения спрашиваются заново, каждое по своей кнопке |

- **Чтение микрофона и записи экрана** (`refreshPermissions`): запуск, `didBecomeActive`, раз в секунду,
  пока лист открыт. Изменение — строка «permissions now: …» в лог. Системный звук читать неоткуда —
  только проверка; её итог — строка «system audio check: …». `needsPermissions` = микрофон не `allowed`
  или системный звук не `allowed`. Запись экрана в него не входит: она только для видео (§8).

---

## 11. Автозапуск при входе (`AppState.loginItem: LoginItem.State`)

Состояние принадлежит macOS (`SMAppService.mainApp.status`), приложение его только читает.

| Состояние | Что значит | Выключатель |
|---|---|---|
| off | элемента входа нет | выкл.; включить → `register()` |
| on | приложение стартует при входе | вкл.; выключить → `unregister()` |
| needsApproval | элемент есть, но выключен в System Settings → Login Items | выкл. + «Open Login Items…» |
| unavailable | приложение запущено из временной папки macOS (не перенесено из загрузки) | недоступен |

| Переход | Триггер |
|---|---|
| off → on | выключатель в настройках или окне знакомства; первый запуск новой установки из папки Applications (один раз) |
| on → off | выключатель |
| on → needsApproval, needsApproval → on | пользователь в System Settings; приложение узнаёт при следующем чтении |

- **Запуск системой при входе:** `LoginItem.noteLaunch` (в обоих колбэках запуска) → окно не показывается,
  приложение не активируется; при ждущем окне знакомства — показывается как обычно.

---

## 12. Файл диагностики (`AppState.isSavingDiagnostics`)

| Состояние | Что значит | Кнопка «Save…» |
|---|---|---|
| false | файл не пишется | доступна |
| true | файл собирается и пишется (несколько секунд) | недоступна, рядом индикатор |

| Переход | Триггер |
|---|---|
| false → true | в окне сохранения выбрано место (отмена — без перехода) |
| true → false | файл записан → показан в Finder; ошибка → окно с причиной |

Сводка снимается в момент выбора места, на главном потоке; сбор и запись — в фоне.

## 13. Обновления (`Updater.status: Updater.Status`)

| Состояние | Что значит | Строка в Settings → Updates | Кнопка |
|---|---|---|---|
| `.off(.notARelease)` | сборка из исходников | Updates are off · This copy was built from source. | — |
| `.off(.translocated)` | запущено прямо из загрузки, macOS держит временную копию | Updates are off · Move Typed Up to the Applications folder… | — |
| `.off(.folderLocked)` | папку приложения этому пользователю менять нельзя | Updates are off · Typed Up can’t change the folder it is in… | — |
| `.idle` | новее ничего не известно | Not checked yet / Typed Up is up to date · Checked … | Check Now |
| `.checking` | читается список | Checking for updates… | — |
| `.downloading(version)` | качается и проверяется архив | Downloading version … | — |
| `.ready(version, notes)` | скачано и проверено, ждёт установки | Version … is ready · что изменилось · когда поставится | Restart to Update |
| `.installing(version)` | последняя проверка и замена; дальше — выход | Installing version … | — |
| `.failed(.noConnection)` | до сайта не дошло | Couldn’t check for updates | Try Again |
| `.failed(.notOurs)` | список или версия не прошли проверки | The update didn’t pass its checks | Try Again |
| `.failed(.notInstalled)` | не удалось поставить на место | The update couldn’t be installed | Try Again |
| `.failed(.rolledBack(version))` | версия поставлена, не запустилась, прежняя возвращена | Version … didn’t start on this Mac | Check Now |

| Переход | Триггер |
|---|---|
| → `.off(…)` | при создании и при запуске; не меняется до следующего запуска |
| `.idle` / `.failed` → `.checking` | 30 с после запуска и раз в 30 мин (после неудачи — тоже через 30 мин), если «Update automatically» включён; «Check Now» / «Try Again» — всегда |
| `.checking` → `.idle` | в списке нет ничего новее, что идёт на этой macOS и не числится неудавшимся |
| `.ready` → `.idle` | версия ждала установки, а в списке её больше нет (выпуск отозван): не ставится, удаляется |
| `.checking` → `.failed(.rolledBack)` | то же, но последняя вышедшая версия здесь не запустилась: строка остаётся, пока не придёт новее |
| `.checking` → `.downloading` → `.ready` | есть новее: скачана, sha256 сошёлся, распакована, подпись та же, отвечает на `--version` |
| `.checking` / `.downloading` → `.failed(.noConnection)` | список или архив не получены |
| `.checking` / `.downloading` → `.failed(.notOurs)` | подпись списка, sha256, подпись приложения, версия, запуск; сборке +1 неудача (3 — больше не пробуем) |
| запуск → `.ready` | версия ждёт с прошлого раза (`state.json`) и всё ещё новее этой |
| `.ready` → `.installing` | «Update automatically» включён, `AppState.canRestartUnnoticed` и минуту никто не трогал Мак (проверка раз в 30 с); или macOS запустила приложение при входе; или кнопка **Restart to Update** (`canRestartWhenAsked`) |
| `.installing` → выход | подпись проверена ещё раз, папки поменялись местами, помощник запущен |
| `.installing` → `.ready` | за миг проверки начался звонок |
| `.installing` → `.failed(.notOurs)` / `.failed(.notInstalled)` | версия на диске перестала проходить проверку / замена не удалась (или не запустился помощник — тогда замена отменяется) |
| новый запуск → `.idle` | это новая версия: через 5 с (или при обычном выходе, если он раньше) ставит отметку «запустился», помощник заканчивает, прежняя версия удаляется |
| новый запуск → `.failed(.rolledBack)` | это прежняя версия: помощник не дождался отметки и вернул её на место. Если новую версию macOS так и не открыла (шесть отказов `open` подряд), сборка не считается негодной: при следующей проверке её пробуют снова |

`AppState.canRestartUnnoticed`: нет записи, звонка (и «затихшего» звонка), окна знакомства, выбора
экрана, сохранения диагностики, плеера; модель расшифровки готова, модель имён не качается; ни одна
расшифровка не идёт (ждущие в очереди не в счёт — они начнутся заново после перезапуска); ни одного
окна приложения на экране. `canRestartWhenAsked`: нет записи и звонка.

Windows (`updates.rs`, с 0.1.3): `Ready` → `Installing` по кнопке — только когда `waits_for` пуст: нет
звонка и записи, не идёт расшифровка, модель речи не проверяется и не качается. Иначе кнопки
**Restart to Update** нет, а строка говорит, чего ждёт: «It can be installed after the call.» / «…after the
transcription.» / «…once speech recognition is ready.»; `install_now` тоже отказывает (строка
`[update] not now: …` в логе). Сама установка (человек отошёл) ждёт того же, как и прежде.

## 14. Пробный период и лицензия (`Licensing.standing: Standing`)

| Состояние | Что значит | Запись новых звонков | Что видно |
|---|---|---|---|
| `.notSold` | копия не продаётся: сборка из исходников или выпуск без номера товара | да | ничего |
| `.trial(daysLeft)` | идёт пробный период, осталось 14…1 дней | да | «Free trial: N days left» в карточке, Settings и трее |
| `.trialEnded` | пробный период кончился, ключа нет (или запись в настройках не совпала с печатью) | **нет** | «Free trial ended: calls are not recorded», кнопки Buy… и Enter Key…, перечёркнутый значок трея |
| `.licensed` | ключ подтверждён магазином | да | Settings → License: «Licensed» |

| Переход | Триггер |
|---|---|
| → `.notSold` | при запуске: `Licensing.product == nil` |
| (нет записи) → `.trial(14)` | первый запуск продаваемой копии: записывается начало пробного периода |
| `.trial(n)` → `.trial(n−1)` → `.trialEnded` | время; пересчёт при запуске, раз в 10 минут и перед каждым началом записи |
| `.trial` / `.trialEnded` → `.licensed` | ключ введён, магазин ответил «настоящий, покупка в силе» |
| `.trial` → `.trialEnded` | запись в настройках изменена руками или не читается |
| `.trialEnded` → `.trial(14)` | запись в настройках удалена (новый пробный период: помнить некому) |

Ввод ключа (`Licensing.activating`, `problem`): пусто → идёт проверка → `.licensed` и окно закрывается,
либо причина отказа под полем: `unknownKey` / `disabled` / `refunded` / `noConnection` / `unexpected`.

В `.trialEnded`: `AppState.startRecording(byUser: false)` (звонок найден сам) — ничего не делает, пишет в
лог; `startRecording(byUser: true)` и `startScreenRecording()` — открывают окно ключа
(`license.sheetVisible`). `statusText` — «Free trial ended: calls are not recorded» или «Meeting in
progress · <источник> · not recorded».
