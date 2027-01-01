# Context map для AI

Краткая ориентировка для AI-ассистента, который будет работать с этим кодом. Прочитай это
перед изменениями — здесь собраны неочевидные вещи, на которых легко споткнуться.

## Что это и чем собрано

macOS-приложение (Swift + SwiftUI + AppKit), собирается **Swift Package Manager без Xcode**.
`@main` — `RecorderApp`. Цель — macOS 15+, **только arm64**. Язык-режим **Swift 5**
(`Package.swift: swiftLanguageModes: [.v5]`) — намеренно, чтобы строгая конкуренция Swift 6 не
мешала realtime-аудио коду.

## Карта файлов

```
Package.swift                      Recorder (.app; имя в коде — продукт называется Typed Up), diag (CLI детекта),
                                   transcribe-lang-test (dev-CLI A/B языка ASR, решение #39),
                                   RecordingDiarization (жизненный цикл спикеров),
                                   diarization-state-test (dev-CLI регрессии этого цикла),
                                   RecorderAudio (CallMixer — микс с подавлением эха),
                                   CWebRTCAPM (C-обёртка WebRTC, линкуется с Vendor/webrtc),
                                   echo-remix (dev-CLI: CallMixer по готовой записи);
                                   зависимости Recorder: WhisperKit (argmax-oss-swift, ASR) +
                                   FluidAudio (диаризация) — обе CoreML/ANE
Sources/Recorder/
  DiagnosticsLog.swift             копия строк лога этого процесса в ~/Library/Logs/Typed Up/typedup.log
                                   (OSLogStore; раз в 10 мин, после записи/расшифровки, при выходе); пишут
                                   два процесса — приложение и процесс расшифровки, — поэтому O_APPEND
  Rename.swift                     Recorder → Typed Up, один раз при первом запуске под новым именем:
                                   настройки, папка данных, папка лога (зовёт RenameMigration)
  Diagnostics.swift                «Save Diagnostics…»: summary.txt (версии, Мак, разрешения, модели,
                                   настройки, счётчики — без имён записей, папок и людей) + файлы лога +
                                   отчёты о падениях за 30 дней → один zip; AppState.saveDiagnostics()
  AppInfo.swift                    какая сборка запущена: версия, номер сборки, коммит → Settings,
                                   меню трея, строка launch в логе
  Log.swift                        каналы системного лога (os.Logger, подсистема = bundle id):
                                   app / detect / record / screen / transcribe / store / update / license
  RecorderApp.swift                @main — `Launch.main`, по порядку: копия с --check-screen-recording
                                   отвечает кодом выхода; --finish-update — помощник обновления
                                   (UpdateHelper); --version — «Typed Up 1.0 (118)» и выход; --store —
                                   продаётся ли копия и как какой товар; отметка
                                   DevFailAtLaunch (только пробный выпуск) — выйти или зависнуть; иначе
                                   RecorderApp; сцены Window(id:"main") +
                                   Settings + MenuBarExtra; AppDelegate: activationPolicy=.regular, НЕ
                                   выходить при закрытии окна
  Relaunch.swift                   закрыть приложение и открыть заново (оболочка ждёт конца процесса и
                                   делает open, до десяти попыток) — для разрешения записи экрана
  Licensing.swift                  пробный период и лицензия для приложения (@MainActor @Observable,
                                   AppState.license): standing, запись в настройках (ключ license),
                                   проверка ключа у магазина, «Buy», dev-ручки (только в сборке из
                                   исходников и в пробном выпуске)
  Updater.swift                    свои обновления (@MainActor @Observable, AppState.updater): список с
                                   сайта → новее? → скачать → проверить → ждать тихого момента →
                                   поменять папки местами → запустить помощника → выйти; состояние для
                                   Settings и трея; подтверждение запуска новой версией; dev-ручки
  UpdateHelper.swift               вторая половина установки, программой СТАРОЙ версии
                                   (--finish-update, из Launch.main до AppKit): дождаться выхода старого
                                   приложения, открыть новое (сначала дождавшись, пока macOS перестанет
                                   числить прежнюю копию; отказ open — повтор, до шести раз), ждать отметки
                                   «запустился»; нет — вернуть прежнюю версию на место и открыть её
  AppState.swift                   @MainActor @Observable — ЕДИНЫЙ источник истины:
                                   детект↔запись↔пауза, автозахват, список записей, выбор мика,
                                   учёт времени без пауз; запись экрана (ScreenCaptureState off/capturing/placeholder)
  MeetingMonitor.swift             опрос детекта каждые 1.5c → CallDebouncer (RecorderLogic) → onChange /
                                   onQuiet (звонок затих / вернулся); порог старта app=2/browser=4,
                                   дёргает AppState.handleCallChange; несёт имя активного источника
  MeetingSources.swift             реестр источников (MeetingSource: id/name/bundlePrefixes/kind);
                                   нативные приложения + браузеры; enabled(apps:browsers:) по тумблерам
  SourceFolders.swift              правила «источник → папка» в UserDefaults (ключ sourceFolderRules,
                                   MeetingSource.id → путь); nil-правило = папка по умолчанию.
                                   Плюс маркер inFlightRecordingPath — путь пишущейся сейчас записи,
                                   единственный способ поднять её после краша вне своей папки
  AudioProcessTap.swift            ТОЛЬКО детект: CoreAudio-перечисление процессов, activeSources() —
                                   isRunningInput/Output по семье процессов источника. Звук НЕ пишет
                                   (историческое имя)
  CallRecorder.swift               запись звонка: буферы двух потоков от захвата (CallCapture) →
                                   ресемпл 48кГц, поток-микшер (ждёт опоздавший мик до micJitterWindow,
                                   сводит через CallMixer), пауза, удержание тихого звонка; + тее сведённого
                                   микса в аудиодорожку видео (setAudioTap); restartCapture() — после
                                   обрыва захвата пересоздаёт ТОЛЬКО захват, файл/writer/микс живут дальше
                                   (митинг не распадается на записи). Engine — откуда звук: Core Audio taps
                                   (по умолчанию) или ScreenCaptureKit — запасной, скрытым ключом
                                   recordingEngine (taps|screenCaptureKit; PRD/plans/tap-recording.md);
                                   systemPeak — самый громкий отсчёт системного звука за запись (у taps)
  CoreAudioCapture.swift           захват через Core Audio: общий tap на звук всех программ, кроме нашей
                                   (стерео), в частном агрегатном устройстве по часам вывода (Clock,
                                   скрытый ключ tapClock) + микрофон через AVCaptureSession (выбранный
                                   или системный, за сменой системного следит); сторож: 3 с без
                                   системного звука → captureFailed → перезапуск в тот же файл
  ScreenCaptureKitCapture.swift    захват через ScreenCaptureKit: SCStream .audio + .microphone
                                   (как писал Typed Up до taps); нужна «запись экрана»; запасной
  SystemAudioCheck.swift           разрешён ли приложению звук Мака: неслышный тон (25 Гц, −50 дБ) в tap
                                   на само приложение, который его же глушит; услышан → allowed, не
                                   услышан → refused, вопрос macOS провисел минуту → unanswered, проверка
                                   не запустилась (нет вывода звука) → failed. Блокирует до минуты
  SystemAudioTrial.swift           dev: `--system-audio-trial ОТЧЁТ` — что делают проверка и захват при
                                   каждом ответе на вопрос macOS; запускается до всего приложения, в копии
                                   под другим системным именем (Scripts/system-audio-check.sh)
  ScreenRecorder.swift             запись экрана: 2-й (video-only) SCStream + AVAssetWriter (H.264+AAC),
                                   fps-таймер, чёрный «No picture», master clock из тее-аудио, back-fill,
                                   плейсхолдер↔захват (выбор экрана/окна — Views/ScreenPickerView)
  AudioRingBuffer.swift            SPSC ring buffer (os_unfair_lock) между realtime-колбэком и
                                   потоком-писателем; writeSilence — вставка тишины
  MicAlignment.swift               место микрофона на шкале системного звука по отметкам времени
                                   (якорь от каждого системного буфера → заполнить пропуск тишиной /
                                   выбросить опоздавший повтор); строка alignment в лог на стопе
  RecordingWriter.swift            3 ring buffer → AVAssetWriter: ТРИ дорожки одного фрагментир. AAC .m4a
                                   (1 микс — включена; 2 микрофон, 3 система — выключены; порядок —
                                   контракт); в конце записи пишет в лог счёт отсчётов по дорожкам.
                                   На Windows (инвариант 11) Media Foundation перечисляет дорожки с конца
                                   и играет первую в списке: там они на диске в обратном порядке, микс —
                                   единственная включённая, а расшифровка ищет микс по звуку
                                   (windows/…/writer.rs, решение 2026-11-30);
                                   + enum PCMEncoding (общий float→CMSampleBuffer для .m4a и видео)
  RecordingsStore.swift            манифест recordings.json + файлы (Recordings/Transcripts/Video) +
                                   export/trash/open/наименование/переименование
  AudioDevices.swift               перечисление устройств входа для пикера в настройках
  LoginItem.swift                  автозапуск при входе: SMAppService.mainApp (состояние читается у macOS,
                                   не хранится), запуск системой при входе — без окна (keepWindowAway);
                                   так же без окна — запуск с --background (после обновления без спроса)
  Permissions.swift                микрофон; системный звук (SystemAudio — что нашла последняя проверка,
                                   хранится в настройках: спросить у macOS нечем); запись экрана — только
                                   для видео: запрос по кнопке, панели System Settings, флаг
                                   screenRecordingAsked; screenRecordingSwitchedOn — включено ли
                                   разрешение, которого работающее приложение не видит (спрашивает
                                   свежий процесс)
  Models.swift                     struct Recording (Codable; + transcribedAt + videoFileName) + enum TranscriptStatus
  PlaybackController.swift         @MainActor @Observable: воспроизведение записей (AVPlayer) для мини-плеера;
                                   enum Phase, перемотка, громкость; живёт в AppState.playback
  TimeFormat.swift                 общий форматтер времени (таймер записи + плеер; дата и длина записи для
                                   строки списка, «Copy text» и Meetings)
  Meetings.swift                   записи для Claude, Cursor и терминала: --mcp (MCP-сервер на stdio) и
                                   --meetings list|text|search (первая проверка в Launch.main); только чтение,
                                   без сети; список — RecordingsStore(readOnly:).load(); встреча называется
                                   только id из списка, путь от клиента не открывается; тексты и схемы те
                                   же, что в windows/core/src/meetings.rs (features §30)
  Transcription/
    TranscriptionQueue.swift       actor: последовательная фоновая очередь + статус-колбэк в AppState;
                                   на каждую запись — процесс расшифровки, ждёт его, пишет .txt
    TranscriptionWorker.swift      процесс расшифровки одной записи: та же программа с --transcribe-worker
                                   (из Launch.main, до AppKit). Сторона приложения — клон записи, запуск,
                                   лимит времени, разбор выхода; сторона процесса — Transcriber, текст во
                                   временный файл, свой журнал в общий файл, уход вместе с приложением
  Views/
    Layout.swift                   сетка вёрстки: enum Layout (отступы, поля, колонки, радиусы) +
                                   LabelWithNote; числа в окнах — только отсюда (инвариант 28)
    ContentView.swift              окно: мини-плеер (in-flow сверху) + заголовок + StatusCard + тумблер + список
    StatusCard.swift               статус + таймер + контролы (Start / Pause+Stop / Resume+Stop) + кнопка записи экрана
    RecordingsListView.swift       список записей (ScrollView+LazyVStack, разделители по дням со
                                   sticky-заголовками DayHeader), кнопка ▶ (play), бейдж 🖥 видео (VideoBadge,
                                   слева от транскрипта), бейдж 💬 (транскрипт)
                                   и меню «⋯» (Save as / Show audio / Show text / Delete-с-undo), иконка
                                   папки; клик по имени → инлайн-переименование (RecordingNameField)
    MiniPlayerView.swift           мини-плеер: Play/Pause, прогресс-полоса (перемотка), громкость, крестик
    ScreenPickerView.swift         пикер экранов/окон (sheet) с превью-миниатюрами (SCScreenshotManager)
                                   + подтверждение кнопкой Record; список из SCShareableContent
    SettingsView.swift             сцена Settings (⌘,): автозапуск, детект, папки, состояние модели речи, имя, микрофон, Help
                                   (Save Diagnostics…), Updates (выключатель и строка состояния —
                                   UpdateStatusRow), версия, Acknowledgements…
    LicenseView.swift              окно ввода ключа (LicenseView: поле, причина отказа, Buy a License…) и
                                   строка для Settings (LicenseRow) — пробный период / конец / лицензия
    LicensesView.swift             «Acknowledgements»: список компонентов и текст лицензии выбранного —
                                   файлы Contents/Resources/Licenses/*.txt (имя файла = имя в списке)
    SetupView.swift                окно знакомства (лист): два разрешения по кнопке + модель расшифровки,
                                   внизу — строка про согласие собеседников на запись; под заголовком,
                                   пока идёт пробный период, — «Free to try for 14 days.»;
                                   SpeechModelStatus — строка модели над списком в главном окне
    MenuBar.swift                  иконки трея (MenuBarIcons) + меню (MenuBarContent)
    VisualEffect.swift             стеклянный фон (VisualEffectView) + WindowConfigurator
                                   (прозрачное окно; стоп плеера при закрытии окна)
Sources/RecorderLogic/
  CallDebouncer.swift              чистый автомат детекта: started / quiet / resumed / ended по опросам с
                                   часами; stopGrace 30 c; другой источник при тишине → ended + started
  TranscriptExport.swift           «Export…»: расшифровка в Markdown, SRT или VTT — чистая функция от имени записи,
                                   строки под именем и текста .txt; те же байты, что у Windows (core/src/export.rs),
                                   образцы общие — Fixtures/export (export-test)
  StoppedCall.swift                запись звонка остановлена вручную — помнится через перезапуск
  OldRecordings.swift              «Delete old recordings»: какие записи старше 7/14/30/90 дней (чистая функция, cleanup-test)
                                   приложения: программа звонка + когда его видели в последний раз, в
                                   настройках (`stoppedCallSource`, `stoppedCallSeen`); тот же ли это
                                   звонок — по времени (reach 15 мин, atLaunch 20 с)
  AppPaths.swift                   имена приложения в системе и на диске — новые и прежние
                                   (`agency.abz.recorder`, папки «Recorder»): системное имя, папка данных,
                                   папка и файлы лога. Dev-утилита до переноса читает старую папку
  RenameMigration.swift            перенос со старого имени: папка переименовывается одним шагом; новая
                                   папка без списка записей отставляется в сторону; обе со списками —
                                   не трогать; настройки — копия без двух ключей
  MemoryUse.swift                  память: сколько держит процесс (как считает macOS — phys_footprint),
                                   Watch — самое большое за отрезок, для строки лога «memory at most»;
                                   сколько памяти у Мака и хватает ли её на имена (roomForNames, от 12 ГБ);
                                   ручка pretendMemoryGB
  License.swift                    продажа без своего сервера: Store (номер товара, адрес проверки, адрес
                                   «Buy», 14 дней), LicenseRecord с печатью, Standing, License (счёт дней,
                                   часы назад, печать), StoreCheck (запрос к Gumroad и разбор ответа)
  UpdateBundle.swift               проверки скачанной версии (Security): это приложение в обещанной версии;
                                   подписано тем же, кем работающая копия (designated requirement);
                                   отвечает на --version; распаковка архива (ditto)
  BundleSwap.swift                 новая версия на место установленной одним шагом (renamex_np SWAP);
                                   через том — сначала копия рядом с приложением; прежняя версия остаётся
                                   как путь назад
  UpdateBook.swift                 записки обновления (Updates/state.json): что ждёт установки, что
                                   ставится, что откатили, сколько раз сборка не удалась (3 — хватит)
  ReleaseFeed.swift                список выпусков для обновлений: текст «ed25519:<подпись>» + JSON; подпись
                                   и её проверка (CryptoKit), ключи из release-keys.txt, выбор выпуска
                                   (новее своего, идёт на этой macOS, не из неудавшихся), sha256 файла
Sources/rename-test/main.swift     dev-CLI: проверки RenameMigration на временных папках; --move / --settings
Sources/release-tool/main.swift    dev-CLI выпуска: keygen / public / list (подписанный список с одним
                                   выпуском) / verify (открыть список так, как его откроет приложение)
Sources/license-test/main.swift    проверки пробного периода и ключа без приложения и магазина: счёт дней,
                                   часы назад, правка записи руками, ответы магазина (51 проверка)
Sources/update-test/main.swift     проверки обновлений без сети и без приложения: ReleaseFeed, UpdateBook,
                                   BundleSwap; с --release АРХИВ ВЕРСИЯ СБОРКА --like ПРИЛОЖЕНИЕ — ещё и
                                   UpdateBundle на настоящем пробном выпуске (чужая подпись, порча)
Sources/call-debounce-test/main.swift  проверки CallDebouncer на тестовых часах и StoppedCall (swift run -c release call-debounce-test)
Sources/cleanup-test/main.swift  проверки OldRecordings: граница возраста, исключения (swift run cleanup-test)
Sources/import-test/main.swift   проверки FileImport («Transcribe a file…») на своих файлах во временной папке;
                                 аргумент — трёхдорожечная запись (windows/tools/test-call/test-call.m4a), дальше
                                 можно дать свои файлы и увидеть, что из них выйдет
Sources/RecorderLogic/AppLanguage.swift   язык приложения и tr(): фраза на экране — только tr("English {}", …),
                                 перевод — в Resources/strings.json; забыл — упадёт language-test. Не для того,
                                 что уходит в файлы, журнал и MCP. Строка в `static let` не сменит язык — var.
Resources/{en,ru,uk}.lproj       вопросы macOS о разрешениях; по ним macOS знает, какие языки есть
Sources/language-test/main.swift все фразы переведены, лишних нет (swift run language-test)
Sources/export-test/main.swift   проверки TranscriptExport по образцам Fixtures/export (swift run export-test)
Fixtures/export/                 образцы «Export…»: <случай>.txt (расшифровка) и что из неё должно выйти — .md, .srt, .vtt.
                                 Их читают обе проверки (export-test и cargo test -p typedup-core); сверка побайтная,
                                 поэтому .gitattributes не даёт Windows менять в них концы строк. Новый случай —
                                 четыре файла и его имя в обоих списках
Sources/RecorderTranscription/     таргет расшифровки (общий для приложения и transcript-test)
  Transcriber.swift                public actor: WhisperKit (ASR) + FluidAudio DiarizerManager. 3 дорожки →
                                   по сторонам (transcribeBySide), иначе декод→ASR→диаризация→склейка по
                                   миксу. + enum TranscriptionConfig (модель, язык) + свой Log.transcribe.
                                   Модели: ensureLoaded → (в процессе расшифровки — до его выхода); перед
                                   моделью имён модели речи отпускаются; строка «memory at most»;
                                   init(whisperFolder:) — папку модели процессу даёт приложение
  CallSides.swift                  стороны по дорожкам: дорожки 2+3 → CallMixer (эхо) → уровни по 10 мс,
                                   порог речи на дорожку, 16 кГц обеих сторон; hasSpeech — фильтр сегментов
  TranscriptCombiner.swift         ЧИСТАЯ склейка whisperX (слово→спикер по перекрытию), lines/interleave
                                   для сторон + рендер .txt (имена вместо Speaker N, номера не сдвигаются)
  SpeakerNames.swift               ЧИСТАЯ логика имён: кандидаты, механические проверки, голоса, выбор;
                                   модель — за протоколом NameOracle (инвариант #25)
  NameModel.swift                  NameOracle на Qwen3-4B через CLlama: три закрытых вопроса, ответ по
                                   JSON-грамматике, жадно, без «рассуждения»; путь к модели в .app
  NameOptions.swift                имя владельца (пусто → «Я»/«Me») + путь к модели для Transcriber.transcribe(… names:)
  ModelSetup.swift                 actor: модели на Мак до первой расшифровки — модели голосов (на диске
                                   и с отметкой — не трогать; нет — скачать без загрузки; без отметки —
                                   загрузить один раз), скачивание Whisper с долей по байтам на диске
                                   (DownloadProgress), первая загрузка; один прогон за раз (запуск, Retry,
                                   очередь), фазы → AppState.speechModel
  ModelStore.swift                 где лежат скачанные модели (папка приложения, не ~/Documents) + разовый
                                   перенос Whisper из ~/Documents/huggingface у тех, кто ставил раньше
  NameModelSetup.swift             actor: модель имён (2.5 ГБ) в папку приложения — закреплённая ревизия,
                                   докачка, место на диске, sha256 и скрытая отметка о проверке; installedURL —
                                   что можно грузить; фазы → AppState.nameModel
Sources/transcript-test/main.swift dev-CLI: тот же Transcriber по записям → .txt в свою папку (--mono, --words;
                                   имена как в приложении, --owner NAME, --model FILE.gguf, --no-names;
                                   --owner-only — как с выключенными именами других людей; --idle N —
                                   после записей отпустить модели и постоять N с: что остаётся в памяти)
Sources/model-setup-test/main.swift dev-CLI: тот же ModelSetup в свою папку (--base): первое скачивание с
                                   процентом и первая загрузка по времени, не трогая копию приложения;
                                   --names — то же для модели имён (NameModelSetup); --move-from — перенос
                                   Whisper из старой папки хаба в новую, на копиях
Sources/names-test/main.swift      dev-CLI: имена по готовым .txt с настоящей моделью (--sides, --owner) и
                                   --check — правила на поддельной модели (21 проверка, без файла модели)
Sources/CLlama/                    C-обёртка llama.cpp (include/recorder_llm.h: load / complete с GBNF /
                                   free; общий префикс промпта не считается заново; токен под грамматику —
                                   как в самом llama.cpp: лучший, и весь словарь — только если он не подошёл)
Sources/RecorderAudio/
  TrackReader.swift                чтение дорожек записи через AVFoundation (streamPair — две в ногу) +
                                   StreamResampler (48→16 кГц для диаризации/ASR сторон)
  FileImport.swift                 «Transcribe a file…» (features §29): звук своего аудио или видео → .m4a с
                                   одной дорожкой (AVAssetExportSession, только звук), во временной папке
                                   системы, на место целым; запись в список делает AppState.importFiles
  CallMixer.swift                  микс звонка: микрофон через WebRTC AEC3 + шумодав (образец — системный
                                   звук) → в микс только очищенный; кадры по 10 мс; задержка обработки
                                   (708 отсчётов) компенсируется — все 3 дорожки на одной шкале; гейны
                                   микса; строка echo cancellation в лог на стопе (инвариант #22)
Sources/CWebRTCAPM/                C-обёртка WebRTC audio processing для Swift (include/recorder_apm.h:
                                   create / render / capture / stats)
Sources/echo-remix/main.swift      dev-CLI: CallMixer по дорожкам 2+3 готовой записи → mix/mic/clean/system.f32
Vendor/webrtc/                     НЕ в git: собранные WebRTC APM + abseil — одна libwebrtc_apm.a,
                                   заголовки, LICENSES, STAMP. Собирает Scripts/build-webrtc.sh
Vendor/llama/                      НЕ в git: llama.cpp (Metal + Accelerate) — одна libllama_all.a, llama.h +
                                   ggml*.h, LICENSES, STAMP. Собирает Scripts/build-llama.sh
.build/models/                     НЕ в git: копия модели имён для разработчика — Qwen3-4B-Q4_K_M.gguf
                                   (2.5 ГБ) + .ok (проверена) + лицензия. Кладёт Scripts/fetch-name-model.sh;
                                   в приложение не входит (оно качает модель само, см. NameModelSetup)
Resources/Licenses/                лицензии моделей, которые приложение скачивает само: Whisper, модели
                                   «кто говорит» (CC-BY-4.0 — с указанием авторов), Qwen3 → в .app. Имя
                                   файла — имя в окне Acknowledgements
Scripts/
  build-app.sh                     build-webrtc.sh → build-llama.sh → swift build → .app → Info.plist (+ штамп
                                   сборки из git) → иконка → лицензии в Contents/Resources/Licenses (8
                                   компонентов: Vendor/*/LICENSES; WhisperKit и FluidAudio с вложенными — из
                                   .build/checkouts; модели — из Resources/Licenses) → копия модели имён
                                   из .build/models в папку
                                   приложения (~/Library/Application Support/Typed Up/models/…, клоном APFS,
                                   если там её ещё нет) → codesign: защищённый режим (--options runtime) и
                                   права из Scripts/TypedUp.entitlements (одно: микрофон), у всех сборок
                                   одинаково; метка времени Apple — только с Developer ID. Модели в .app нет.
                                   Для выпуска (его зовёт release.sh): APP_OUT — собрать в другую папку,
                                   RELEASE_VERSION — версия и отметка ReleaseBuild, BUILD_NUMBER,
                                   SIGN_IDENTITY, EXTRA_RELEASE_KEY; подпись ad-hoc для выпуска — ошибка
  release.sh                       выпуск одной командой: сертификат Developer ID из связки ключей (без
                                   него настоящего выпуска нет) и вопрос сервису проверки Apple о данных
                                   для входа → проверки git → сборка выпуска в dist/<версия> → --version и
                                   подпись (защищённый режим у каждой программы внутри, право на микрофон,
                                   нет get-task-allow) → проверка у Apple и отметка в приложение → zip
                                   (обновление) и dmg (скачивание; подписан, проверен, с отметкой) →
                                   подписанный список → dist/site (то, что отдаёт сайт) → тег. --test —
                                   пробный выпуск в dist-test со своим одноразовым ключом, без Apple.
                                   --self-signed — настоящий выпуск для своих: Recorder Dev, без Apple
  publish.sh                       выкладка: сайт (build-site.py) + dist/site одним развёртыванием на
                                   Cloudflare Pages (wrangler; проект — из AppPaths.releaseList)
  apple-signing.sh                 check: что на этом Маке есть для подписи Apple (сертификат Developer ID,
                                   данные для сервиса проверки, инструменты) и что сделать с недостающим
  meetings-test.py                 проверка --mcp и --meetings Мака против собранной программы на выдуманном
                                   списке (--data): сессия MCP, тексты, tools/list = meetings-tools.json,
                                   в папке ничего не записано (swift build --product Recorder, затем скрипт)
  release-test.sh, release-test/   проверка release.sh по «яблочному» пути без Apple: подставные security,
                                   codesign, xcrun (notarytool, stapler) и spctl; плюс кто может подписать
                                   настоящий выпуск (--self-signed); 38 проверок
  TypedUp.entitlements             права в подписи: com.apple.security.device.audio-input и больше ничего
                                   (без комментариев внутри: файл целиком уходит в подпись)
  site-check.swift                 собранный сайт в WebKit этого Мака (движок Safari), за краем экрана:
                                   ширины 320–1440, светлая и тёмная тема — не уезжает ли вбок, грузятся
                                   ли картинки, тот ли вариант темы; страницы отдаёт сама (site://), выход 1
  build-site.py                    Site/ → dist/www: подставляет факты из site.json, сверяет их с кодом
                                   приложения (пробный период, адрес Buy, файл для скачивания, macOS,
                                   список приложений звонков), проверяет ссылки; --final — для
                                   публикации, отказывается при пустых полях
  release-key.sh                   ключ выпусков: make (закрытая половина — в связку ключей, открытая — в
                                   Resources/release-keys.txt) / check / export / import
  build-llama.sh                   llama.cpp b12110 из закреплённого исходника (коммит проверяется), cmake в
                                   своём venv, без сети/сервера/утилит, GGML_NATIVE off → Vendor/llama.
                                   Лицензию пишет с авторами вложенных частей (tinyBLAS — Mozilla, YaRN) и
                                   останавливает сборку, если в исходниках появилась новая строка copyright
  fetch-name-model.sh              для разработчика: Qwen3-4B Q4_K_M из Qwen/Qwen3-4B-GGUF на закреплённой
                                   ревизии, размер + sha256 → .build/models (--from FILE — взять уже
                                   скачанную копию). Тот же пин — в NameModelSetup.swift, менять вместе
  build-webrtc.sh                  WebRTC audio processing v2.1 из закреплённого исходника (коммит + sha256
                                   abseil из wrap-файла), meson/ninja в своём venv → Vendor/webrtc; повторно —
                                   мгновенно, пока не сменилась версия в скрипте. Лицензия — одним текстом:
                                   своя + все LICENSE/COPYING/PATENTS из дерева webrtc (rnnoise, pffft,
                                   Ooura FFT…), найденные поиском, а не списком
  Info.plist                       app.typedup.mac, имя «Typed Up», исполняемый файл TypedUp, min 15.0,
                                   mic usage, CFBundleIconFile=AppIcon
  make-appicon.swift               вектор иконки (CoreGraphics → .iconset PNG), концепт C
Site/                              сайт: исходник (features §27)
  site.json                        факты, которые повторяются на страницах: цена, дни пробного периода и
                                   возврата, адреса, кто продаёт; selling (переключатель: false —
                                   командная редакция без цен, покупки, триала и страниц buy/terms/refunds;
                                   true — публичный сайт для продажи); пустое = ещё не решено
  pages/                           index (страница), privacy / terms / refunds (три текста), buy (переход в
                                   магазин или «Not on sale yet»), 404
  partials/                        head, top (шапка и полоса черновика), foot, contact
  assets/style.css                 один файл стилей: светлая и тёмная тема, системные шрифты, без скриптов
  assets/shots/                    картинки: window-, welcome- (light / dark) и social.jpg (превью ссылки,
                                   1200 × 630) — делает само приложение: --self-test-site-shots
Resources/
  release-keys.txt                 открытые ключи выпусков, по одному в строке → в .app (только строки с
                                   ключами). Обновление берётся только из списка, подписанного одним из них
  AppIcon.icns                     иконка приложения (пузырь хадла + волна + точка записи)
  AppIcon.iconset/                 промежуточные PNG (генерятся make-appicon.swift)
Sources/diag/main.swift            отладочный CLI (см. ниже)
Sources/transcribe-lang-test/      dev-CLI: A/B языка, скан детекта по окнам, форс-язык, диагностика разбивки по голосам
  main.swift                       для одних и тех же .m4a; печатает детект-язык + diff (решение #39)
Sources/RecordingDiarization/
  RecordingSpeakerSession.swift    сброс базы спикеров до/после одного файла; общий код приложения и теста
Sources/diarization-state-test/
  main.swift                       проверка реального SpeakerManager без моделей/аудио/Xcode; не входит в .app
PRD/                               эта документация
PRD/qa/                            результаты проверок и ограничения доказательств
PRD/plans/                         рабочие планы фич (черновики); после реализации — удалять/помечать superseded
windows/                           Typed Up для Windows (Rust + Tauri 2; план и этапы — PRD/plans/windows.md)
  Cargo.toml                       workspace: core + app/src-tauri; профиль выпуска
  .cargo/config.toml               whisper.cpp на Arm64 — clang-cl под Ninja (ggml не принимает MSVC на ARM);
                                   +crt-static и флаги Release с /MT: рантайм C/C++ внутри программы
                                   (CI проверяет dumpbin: ни msvcp, ни vcruntime)
  core/                            логика без Windows, перенесённая с Мака с теми же проверочными случаями:
    src/debounce.rs                  «затих ≠ кончился» (= CallDebouncer, все случаи call-debounce-test)
    src/cleanup.rs                   «Delete old recordings»: какие записи старше возраста (= OldRecordings),
                                     только с именем приложения (old_recordings → folders::app_named)
    src/export.rs                    «Export…»: расшифровка в Markdown, SRT или VTT (= TranscriptExport, те же
                                     байты; образцы — Fixtures/export), формат — по расширению выбранного файла
    src/sources.rs                   реестр источников (id и порядок Мака, имена exe), семья — по цепочке
                                     родителей, звонок = вход И выход у семьи
    src/transcript.rs                «кто что сказал» и текст .txt (= TranscriptCombiner, формат слово в слово)
    src/sides.rs                     стороны звонка (= CallSides): уровень по 10 мс, порог речи, 48 → 16 кГц;
                                     из Transcriber — окна для языка, голосование, галлюцинации, «Я»/«Me»;
                                     shorten/track_time — Whisper читает речь без долгой тишины, времена
                                     возвращаются на всю дорожку; settled — когда хватит окон для языка;
                                     first_is_mix — какая крайняя дорожка микс (по звуку: у 0.1.0–0.1.1 и у
                                     новых записей Media Foundation перечисляет их в разном порядке)
    src/progress.rs                  ход расшифровки: строка воркера `progress <side> <%> <% всего>` и её
                                     разбор; % всего — стороны весят по длине своего звука (тесты)
    src/mp4.rs                       длина записи из заголовка .m4a (moov → mvhd), без чтения звука; у
                                     пишущейся ещё нет moov — её нет и в списке
    src/graphics.rs                  на какой видеокарте идёт расшифровка: отдельная первой, встроенная в
                                     процессор — только с разрешения из Settings; место в списке ggml
    src/meetings.rs                  записи для Claude, Cursor и терминала (= Meetings.swift): scan — законченные
                                     .m4a в папках записей (из него же список главного окна), тексты
                                     list/transcript/search, MCP-сервер (answer, run), разбор аргументов
                                     (asked); местное время даёт приложение (Local); тесты — целая сессия
    src/meetings-tools.json          схемы и слова трёх инструментов MCP: Windows берёт файл как есть,
                                     копию Мака сверяет Scripts/meetings-test.py
    src/folders.rs                   папки записей (на Windows): каждая один раз (регистр букв и
                                     конечная черта не в счёт), .m4a прямо в них (нет
                                     папки — пропуск), «путь из окна — запись в одной из них»

    src/diagnostics.rs               чистые части файла диагностики: раздел сводки, порядок файлов журнала
                                     (старые → новый), вырезка путей человека, имя записи в журнале
                                     (shown_name: только «Meeting <дата>…», переименованная рукой — без имени)

                                     пишущейся ещё нет moov — её нет и в списке; заголовки дорожек (tkhd)
                                     и mark_last_as_mix (флаг «включена» и id, для writer.rs)
    src/timeline.rs                  поток на часах записи (= MicAlignment, но для обоих потоков: на Windows и
                                     собеседник приходит с перерывами): пакет — по отметке времени, дыра —
                                     тишина, нахлёст — срезается, в пределах 1 мс не трогается
    src/level.rs                     микс (дорожка 1) = микрофон, выровненный по громкости (≈ MicLevel Мака:
                                     к −20 dBFS RMS речи, 0…+18 дБ, +5/−10 дБ/с, только на речи выше шума
                                     комнаты не ниже −70 dBFS, цифровая тишина его не двигает; пока звучит
                                     собеседник — только на 6 дБ громче него: эхо не поднимается),
                                     + собеседник, мягкий предел выше 0,8 шкалы. Инвариант 13:
                                     выравнивание — только в миксе, дорожки 2 и 3 и расшифровка — сырые
    src/stopped.rs                   звонок, остановленный рукой, через перезапуск (= StoppedCall: та же
                                     программа, найден в первые 20 с, видели не дальше 15 мин); строка файла
  app/src-tauri/                   приложение: трей, окно (закрыть = спрятать), журнал, автозапуск, одна копия;
                                   установщик NSIS в профиль пользователя (без прав администратора)
    src/detect.rs                    детект звонка (= MeetingMonitor): раз в 1,5 с активные сеансы звука
                                     (IAudioSessionManager2, все устройства вывода и записи) → процесс →
                                     цепочка exe до родителей → источник → CallDebouncer; статус — в трей
                                     и событием call-changed в главное окно. Звонок (Call): идёт ли запись,
                                     остановлена ли рукой (до конца звонка не перезапускается; и после
                                     перезапуска приложения — stopped-call.txt в %APPDATA%, keep_stopped),
                                     автозахват
                                     (settings.json) — пишет ли новый звонок сам; Stop / Record с карточки
    src/audio.rs                     потоки WASAPI, 48 кГц моно 16 бит (переводит сама Windows): собеседник —
                                     process loopback «всё, кроме нашего дерева процессов» (нет — loopback
                                     устройства вывода), микрофон — выбранный в настройках (нет его —
                                     по умолчанию; «по умолчанию» сверяется раз в 2 с и подхватывается
                                     заново); список микрофонов (IMMDeviceEnumerator); отметки QPC
    src/writer.rs                    .m4a, три дорожки AAC, Media Foundation, 96 кбит/с на дорожку (ниже кодек
                                     не умеет). На диске — в обратном порядке (системный звук, микрофон,
                                     микс): Media Foundation перечисляет дорожки с конца и играет первую в
                                     своём списке, флаги и id не смотрит. После закрытия файла
                                     mp4::mark_last_as_mix: «включена» только у микса, у него наименьший id.
                                     Для Windows порядок — как у Мака, плееры играют микс; тест track_order
                                     пишет файл и проверяет это (решение 2026-11-30)
    src/microphone.rs                «Microphone (your voice)» в настройках: список, выбор (settings.json,
                                     microphone), «Test» — уровень 10 с событиями microphone-level, не во
                                     время записи (recorder::recording)
    src/recorder.rs                  запись звонка по событиям детекта: в папку из настроек (нет её сейчас —
                                     в Recordings в %LOCALAPPDATA%, звонок не теряется), имя как на
                                     Маке; «затих» — звук держится в памяти; упавший поток открывается снова;
                                     микс — level::MicLevel (в журнале — усиление микрофона за запись);
                                     файл закрывается при любом выходе (RunEvent::Exit)
    src/transcription.rs             очередь расшифровки (= TranscriptionQueue): по одной, после записи и при
                                     запуске — записи без .txt во всех папках записей; .txt рядом с .m4a, целиком или никак; что
                                     идёт, что упало, что с моделью — State, о каждой перемене — событие
                                     recordings-changed; «Retry» ставит упавшую снова, «Transcribe» —
                                     оставленную («Transcribe automatically» выключен: add и left_over не
                                     ставят; State.queued — что отправлено и не взято); «Stop
                                     transcribing» — stop: из queued, у идущей running = None
    src/cleanup.rs                   «Delete old recordings»: при запуске и раз в час — .m4a из папок записей
                                     с именем «Meeting YYYY-MM-DD, HH.MM[ (n)]» (folders::recording_name —
                                     им же называет recorder.rs) старше возраста и их .txt в Recycle Bin (IFileOperation + OnlyToBin: удаление не в корзину отменяется; только если
                                     корзина настоящего тома примет все файлы записи — checked, по
                                     GetFinalPathNameByHandleW, не по тексту пути); не во время записи, не
                                     queued/running, не восстановленные (Saved::trashed) (features §28)
    src/recordings.rs                список записей главного окна (= «Recent recordings»): папки записей и
                                     есть список (без recordings.json; recorder::folders — что в ходу, по
                                     умолчанию, выбранная и прежние), новые сверху, длина, статус .txt,
                                     строка модели; открыть .txt / папку (что в ходу) — ShellExecuteW;
                                     пути из окна принимаются только .m4a прямо в одной из этих папок;
                                     «Export…» (export_transcript): окно сохранения Windows со списком
                                     «Save as type» (diagnostics::pick_file), текст — core::export, файл
                                     пишется целиком (.part → переименование)
    src/meetings.rs                  --mcp и --meetings (первая проверка в main, до воркера и Tauri):
                                     папки записей без Tauri (%APPDATA%\<имя>\settings.json через
                                     settings::read_at, %LOCALAPPDATA%\<имя>\Recordings), версия и имя из
                                     tauri.conf.json, местное время (SystemTimeToTzSpecificLocalTime),
                                     консоль терминала для --meetings (AttachConsole); остальное — core
    src/import.rs                    «Transcribe a file…» (features §29): окно выбора файлов (IFileOpenDialog),
                                     файлы с него и брошенные на главное окно (main.rs, WindowEvent::DragDrop)
                                     по одному в своём потоке: первый звук файла → одна дорожка AAC 48 кГц
                                     моно в папку в ходу (….m4a.part → ….m4a), затем transcription::ask;
                                     строка окна — событие import-changed; в логе имён нет
    src/worker.rs                    процесс расшифровки (= TranscriptionWorker, та же программа с
                                     --transcribe-worker): дорожки 2 и 3 через Media Foundation, Whisper на
                                     каждую сторону; у приложения — в Job Object (уходит с ним); приоритет
                                     всегда ниже обычного (обычный не быстрее, а другим программам мешает,
                                     решение 2026-12-18); цикл ожидания раз в 0,5 с спрашивает `stopped` —
                                     нажали «Stop transcribing» — и убивает процесс; сам воркер при старте выходит из power
                                     throttling Windows 11 (EcoQoS: скорость и таймер; строка `power
                                     throttling: off …`), строки журнала через stderr. Ход: колбэк whisper.cpp →
                                     строка `progress <side> <% стороны> <% всего>` (core progress.rs; при
                                     перемене, не чаще раза в секунду, 100 — всегда); приложение её в лог не
                                     пишет, а кладёт в State.progress и шлёт событие transcription-progress
                                     {path, percent} — строка записи в главном окне «… · Transcribing: 45%»;
                                     в лог — раз в 10 %: `[transcribe] 40% (call side 22%) after 512 s`.
                                     Где идёт: сборка x64 — с Vulkan (whisper-rs `vulkan`, только
                                     x86_64 в Cargo.toml): первая отдельная видеокарта ggml → `use_gpu` и
                                     `gpu_device`, строка `device: graphics card <имя>`; встроенная в
                                     процессор — только с «Transcribe on the graphics chip» из Settings
                                     (`--built-in-graphics`, строка `built-in graphics: allowed`; выбор —
                                     core graphics::pick), иначе только называется (`…, not used`), тогда
                                     `device: the processor`. Упал воркер после `device: looking for a graphics card`
                                     и не дошёл до `device: the processor` — та же запись сразу снова с
                                     `--cpu` и VK_LOADER_DRIVERS_DISABLE=* (строка `… on the graphics card;
                                     again on the processor`). vulkan-1.dll едет
                                     в установщике (tauri.vulkan.conf.json, CI кладёт из Vulkan Runtime) и
                                     грузится отложенно (/DELAYLOAD, .cargo/config.toml): без него
                                     приложение открывается, CI это проверяет. Потоков — по ядру, до 8.
                                     `--prompt`: «Vocabulary» из Settings (core sides::prompt — через
                                     запятую, без управляющих символов) → set_initial_prompt; в лог
                                     `vocabulary: N words`, не слова. CI гоняет звонок и с подсказкой.
                                     Почему медленно — в логе каждого прогона: `audio: room … s, call … s`,
                                     `machine: <процессор>; N core(s), M logical; AVX2/FMA/AVX-512; T
                                     thread(s)`, `memory: 16.0 GB total, 2.1 GB available`, `model: <файл>,
                                     … MB`, `whisper.cpp: <system info сборки>`, в конце стороны `<side>
                                     side: A s of audio in B s, 0.64× realtime` и `<side> side: worker peak
                                     1.4 GB, 812k page faults` (GetProcessMemoryInfo; Diagnostics → Memory —
                                     то же «total, available»)
    src/models.rs                    модель речи (= ModelSetup): whisper.cpp large-v3-turbo q5_0, при запуске,
                                     с закреплённой ревизии; сохраняется только при совпадении SHA-256; нет
                                     сети — снова через 10 мин или по «Retry» в строке над списком; `line` —
                                     строка модели в Settings (слова Мака, `SpeechModelRow.line`), с тестом
    src/settings.rs                  окно настроек, его команды, settings.json (пишется только через update —
                                     загрузить, поменять, сохранить под одним замком; файл есть, но не
                                     читается — update отказывает, а не пишет умолчания; что хранится между запусками:
                                     обновлять самому, автозахват, папка записей, past_folders — прежние
                                     выбранные, их записи остаются в списке); папка — IFileOpenDialog

                                     обновлять самому, автозахват, папка записей, микрофон); папка — IFileOpenDialog
                                     Windows, проверяется записью пробного файла
    src/diagnostics.rs               Settings → Help → Diagnostics (= Diagnostics.swift, но один .txt): окно
                                     сохранения Windows (IFileSaveDialog, на Рабочем столе), сводка (версия,
                                     Windows и сборка, процессор и AVX2, память, устройства звука с форматом,
                                     настройки, модель, обновления) + журналы; пути папки записей и профиля
                                     заменяются; «Open Log Folder». Журнал: %LOCALAPPDATA%\app.typedup.windows\
                                     logs\typedup.log + два прежних (по 10 МБ, KeepSome(2)), строка — местное
                                     время со смещением и уровень; уровень своего кода — OWN_LOG_LEVEL в
                                     main.rs (сейчас Debug, библиотеки — Info; shortcut: понизить до Info),
                                     паника — в журнал перед обычной обработкой, ошибки скриптов окон —
                                     ui/errors.js → plugin:log|log. Начало и конец прогона (main.rs):
                                     последняя строка — `[app] quitting: <почему>` (Quit in the tray /
                                     Windows is signing out or shutting down / asked to quit / installing
                                     version …); пока приложение идёт, лежит отметка running в папке
                                     настроек — нашлась при запуске: `[app] the last run ended without its
                                     exit line …; Windows up N min` (сбой, снятие, питание; аптайм отличает
                                     перезагрузку). Второй запуск: `[app] a second launch went to this copy`
    src/updates.rs                   обновления (= Updater.swift): список windows/latest.json, подпись,
                                     установка, когда человек отошёл и окна приложения нет на экране
                                     (тогда возвращается в трей; после «Restart to Update» — с окном:
                                     отметка restart-after-update, аргументы установщика не важны);
                                     выключены в сборке из исходников
    tauri.conf.json                  plugins.updater: открытый ключ обновлений, адрес списка — не менять
  app/ui/                          окна — HTML/CSS/JS без фреймворка в стиле Windows 11 Fluent 2 (index — главное, settings)
                                   язык: ui/language.js — переводит страницу до показа (тело скрыто
                                   до html[data-ready]) и даёт скриптам t('…', значения) и lang;
                                   сменили язык — страница загружается заново. Скрипты окон —
                                   модули (type="module"): для снимков нужен http-сервер, не file://
                                   Описание настройки — не подписью, а «?»: <button class="help"
                                   popovertarget="…-help"> у названия и <div popover class="help-text">
                                   (у карточки-label — после неё, иначе нажатие в подсказке щёлкнет
                                   переключателем). Наведение — в settings.js
  core/src/language.rs, strings.json   язык приложения: таблица фраз «английский → ru, uk», tr() и
                                   fill() для Rust, choose() — выбор человека или язык Windows.
                                   Новая фраза: в коде — tr("…"), fill("… {}", &[…]) или t('…')
                                   литералом, перевод — в strings.json; забыл — упадёт
                                   the_table_has_what_the_app_says. В журнал tr() не писать
  tools/fake-call/                 «поддельный звонок» для стенда: держит микрофон и динамики открытыми N
                                   секунд; копией slack.exe — «Slack в звонке» для детекта
  tools/test-call/                 выдуманный звонок в формате записи (make.sh на Маке: голоса macOS, ffmpeg)
                                   и one-track.m4a — 7 с его дорожки звонка одной дорожкой, как свой файл
                                   после импорта (CI: одна сторона, «Speaker 1»);
                                   для проверки расшифровки в CI; положить в Recordings — расшифруется сам
  vm/                              стенд на этом Маке: make-vm.sh (UTM, Windows 11 Arm64, без вопросов),
                                   vm.sh (ssh, sync, put/get, screen, click, type), install-tools.ps1
                                   (VB-CABLE, MSVC, clang, CMake, Ninja, Rust, Tauri CLI), install.cmd/autounattend.xml/
                                   setup-guest.ps1 (установка образа DISM, учётка, SSH)
.github/workflows/windows.yml      сборка и тесты на GitHub (x64 и Arm64), установщики — артефакты; сборка
                                   выпуска (TYPEDUP_RELEASE=1 — копия обновляется сама); на x64 — проверка
                                   расшифровки tools/test-call (её журнал — время шагов на 1 ядре x64)
Scripts/release-windows.sh         выпуск для Windows: установщики из CI → подпись ключом из связки ключей →
                                   dist/site/windows/ (latest.json + установщики); key make|export|import; --test
```

## Ключевые инварианты и подводные камни

1. **Запись = Core Audio taps** (`CoreAudioCapture`; решение 2026-11-18, разворот #12). Собеседники —
   общий tap на звук всех программ, кроме нашей, под разрешением «только запись системного звука»: один
   вопрос macOS, без System Settings и без перезапуска; «запись экрана» звонку не нужна. В `Info.plist`
   обязана быть строка `NSAudioCaptureUsageDescription`: без неё macOS отказывает tap молча — отсюда
   июньская «тишина» (#12). Вопрос macOS задерживает не создание tap, а его запуск (`AudioDeviceStart`,
   macOS 27.2), поэтому захват поднимается в своей очереди, а запуск записи ждёт его не дольше 3 с.
   ScreenCaptureKit остался для видео экрана и запасным способом записи звука (скрытый ключ
   `recordingEngine screenCaptureKit`; убрать — шаг 4 плана `PRD/plans/tap-recording.md`).
   `AudioProcessTap` — по-прежнему только детект.
2. **Три разрешения, каждое по своей кнопке.** Микрофон и системный звук — в окне знакомства
   (`SetupView`); запись экрана — только для видео, в окне выбора экрана (`ScreenPickerView`). Спросить у
   macOS, разрешён ли системный звук, нечем: приложение узнаёт это делом (`SystemAudioCheck` — неслышный
   тон через tap на само себя) и помнит ответ в настройках (`Permissions.systemAudio`). Ответ
   перепроверяется сам: при запуске, если был отказ; после записи, в которой системный звук — ровные
   нули; после записи, которая не стартовала. Микрофон на этом Маке ещё не спрашивали — значит, не
   спрашивали ничего: запомненный ответ про системный звук забывается (настройки переезжают на новый Мак,
   разрешения — нет). Если «вторая сторона» молчит, а микрофон пишется — смотреть в логе строку
   `capture: system audio … loudest …`: `exact zeros` на звонке = звук Мака приложению не отдают.
3. **Ресемпл обязателен.** Slack в хадле переводит микрофон на 24 кГц. Все потоки приводятся к
   48 кГц моно через `AVAudioConverter`. Без этого голос звучит ускоренно/«робо».
4. **Детект — `input AND output` у семьи процессов источника** (главный + хелперы). Источники —
   реестр `MeetingSources` (нативные приложения + браузеры, отбор по **префиксам** bundle id);
   не только Slack. Аудио звонка часто в helper/utility-процессе (Electron-helper, Chromium «Audio
   Service», WebKit GPU), поэтому вход и выход могут быть в **разных** процессах семьи — формула
   `anyInput(family) && anyOutput(family)`. `AND` отсекает голосовые/музыку/уведомления и даёт
   быструю остановку. Браузеры детектятся дольше (порог старта 4 vs 2) — сигнал слабее. **Ловушка
   Safari:** его медиа-процесс `com.apple.WebKit.GPU` не под `com.apple.Safari` — источник «Safari»
   маппит оба префикса.
5. **Стабильная подпись «Recorder Dev».** TCC-права привязаны к подписи; ad-hoc меняет её каждую
   сборку и сбрасывает права. `build-app.sh` подписывает «Recorder Dev», иначе ad-hoc. Не ломай.
   С 2026-11-11 подпись — с защищённым режимом и правом на микрофон, см. #27.
6. **MenuBarExtra: иконку задавать ИНЛАЙН в `label:`.** Отдельная вью-структура в `label:` молча
   не рисуется. Красный/оранжевый — через не-template `NSImage` (SwiftUI `.foregroundStyle(.red)`
   в меню-баре теряет цвет).
7. **Realtime-код.** В аудио-колбэках/микшере: без аллокаций и блокировок на горячем пути.
   Синхронизация — только короткие критические секции `AudioRingBuffer` и `MicAlignment`.
8. **Имя файла = имя в UI** (`Meeting yyyy-MM-dd, HH.mm.m4a`). Время через **точку**, не двоеточие
   (двоеточие Finder показал бы как `/` — имя файла разошлось бы с UI). Имя **редактируемо** (клик в
   списке → `AppState.rename` переносит и файл, и запись манифеста), поэтому совпадение имя↔файл —
   инвариант: пользовательские имена санитизируются (`RecordingsStore.sanitizeName`), коллизии —
   авто-суффикс ` (2)`.
9. **Учёт времени без пауз:** `accumulatedTime` + текущий сегмент; на паузе `segmentStartedAt=nil`.
10. **AppState — единственный источник истины и @MainActor.** UI и меню трея читают его. Меню-бар
    иконка обновляется, потому что `RecorderApp.body` читает `appState.isRecording/isPaused`.
11. **Стеклянное окно.** Прозрачность держится на `isOpaque=false` + `backgroundColor=.clear`
    (`WindowConfigurator`) и фоне `VisualEffectView(.behindWindow)`. Не ставь непрозрачный фон на
    корневой вью и не убирай `WindowConfigurator` — стекло пропадёт. Титлбар скрыт
    (`.windowStyle(.hiddenTitleBar)`), у контента верхний отступ под плавающие кнопки светофора.
    `WindowConfigurator` также **принудительно задаёт компактную ширину (~396) при открытии**,
    перебивая сохранённый SwiftUI-фрейм (одного `.defaultSize` недостаточно — SwiftUI восстанавливает
    прошлый фрейм). Поэтому окно намеренно не запоминает ширину между запусками. Ширина `396` дублируется
    в трёх местах (`RecorderApp.defaultSize`, `ContentView.frame`, `WindowConfigurator.defaultWidth`) —
    меняешь, меняй везде; она на `scrollerLane` (16) шире контента, чтобы оверлейный скроллбар жил в своей
    полосе справа и не накрывал «⋯» в строке (см. инвариант #18).
12. **Аварийное сохранение + устойчивость к крашам.** Штатное завершение (Cmd-Q / «Quit» /
    AppleScript / shutdown / SIGTERM): `AppDelegate` → `AppState.saveBeforeTerminating()` (синхронно
    финализирует). Не убирай `applicationShouldTerminate`, `applicationWillTerminate` и
    SIGTERM-`DispatchSource`; доступ к состоянию — через синглтон `AppState.shared`. Краш / `kill -9`:
    `RecordingWriter` пишет фрагментами (`AVAssetWriter.movieFragmentInterval = 5 c`), файл остаётся
    валидным; `RecordingsStore.recoverOrphans` подбирает осиротевшие файлы при следующем запуске
    (`AppState.init`). **Не** переводи `RecordingWriter` обратно на `AVAudioFile` — потеряется
    устойчивость к крашам.
13. **Мини-плеер = in-flow под заголовком «Typed Up», НЕ overlay.** Бар — элемент `VStack` в `ContentView`
    сразу после заголовка, выезжает сверху и сдвигает остальной контент вниз (заголовок на месте). Так задумано
    (исходное «не двигать элементы» смягчено пользователем, решение #30). Окно `.windowResizability(.contentSize)`;
    гибкий список снизу поглощает высоту бара, окно не прыгает. Не делай бар overlay’ем. Ползунок громкости —
    вертикальный, всплывает по наведению overlay'ем над иконкой (не в потоке). Клик/драг по таймлайну и ползунку
    **не должны двигать окно** — на них положен `WindowDragBlocker` (фоновая NSView с `mouseDownCanMoveWindow = false`),
    т.к. окно `isMovableByWindowBackground = true`. Остальные области окна перетаскивают его — это норма.
14. **Воспроизведение = `AVPlayer`, НЕ `AVAudioPlayer`.** Причина — плавный прогресс (`addPeriodicTimeObserver`)
    и точная перемотка, не «баги формата». Длительность — из манифеста (`recording.duration`), без async-загрузки.
    Async-границы (status-KVO, completion перемотки, periodic observer) защищены счётчиком `generation` +
    проверкой `notification.object === currentItem`; снятие observer’ов и `replaceCurrentItem(nil)` — в `close()`,
    **не** в `deinit` (@MainActor-deinit не трогает main-state). Колбэки — `[weak self]` + `MainActor.assumeIsolated`.
15. **Play заблокирован во время записи.** Рекордер пишет физический микрофон (gain ×2.5) — при колонках
    воспроизведение попадёт в новый файл (`excludesCurrentProcessAudio` от этого не спасает). При `AppState.isRecording`
    кнопки Play `disabled`; `startRecording` зовёт `playback.pauseForRecording()`. Не снимай этот гейт без причины.
16. **Транскрипция = пост-обработка, 16 кГц, off-realtime.** Транскрипция читает **финализированный
    `.m4a`** с диска — очередь (`TranscriptionQueue`, actor в приложении) отдаёт каждую запись
    отдельному процессу (`TranscriptionWorker` → `Transcriber`); она НЕ на пути
    записи и не должна делить очередь/потоки с микшером (инвариант #7 про запись остаётся). Whisper и
    диаризации нужен **16 кГц моно `[Float]`** — декодим через `FluidAudio.AudioConverter(sampleRate: 16000)`
    один раз и кормим обоим движкам. **Не корми ASR родные 48 кГц** — это «робо»/мусор (ресемпл #13 —
    про запись, не про вход ASR). **Сторона — по дорожке, люди внутри стороны — по голосу (#23).**
    **База спикеров — на один файл, модели — переиспользуемые.** Оборачивай диаризацию в
    `RecordingSpeakerSession.run`: сброс `speakerManager` перед вызовом и через `defer` после него
    (включая ошибку). FluidAudio 0.15.4 сам между вызовами базу не очищает. Не сбрасывай между
    чанками одного файла и не выгружай модели ради очистки голосов. Обёртка синхронная;
    доступ к manager сериализует существующая очередь, отдельного lock в обёртке нет.
    Кэш моделей: Whisper и модель имён → `~/Library/Application Support/Typed Up/models/…` (`ModelStore.base`;
    до 2026-11-10 Whisper лежал в `~/Documents/huggingface` — переносится один раз, `moveOutOfDocumentsOnce`),
    FluidAudio → `~/Library/Application Support/FluidAudio/Models/` (качаются 1 раз, потом офлайн). Тюнинг — `TranscriptionConfig` (модель, язык) в `Transcriber.swift`
    (таргет `RecorderTranscription`).
    **Язык — не жёсткий `ru`, а детект-один-раз-и-форс:** `TranscriptionConfig.language = nil` означает
    «определить язык по началу записи (`whisper.detectLangauge`, первые ~30 c) и залочить на весь декод»,
    а не per-window авто-детект. Так и русские, и английские митинги расшифровываются качественно без
    выбора в UI. При неуверенном детекте (< `detectionConfidenceFloor`) — откат на per-window авто
    (не хуже прежнего). NB: имя метода в API WhisperKit с опечаткой — `detectLangauge`. **Ловушка:**
    `detectLangauge` отдаёт **лог-вероятности** (≤ 0) — перед сравнением с порогом прогоняй через `exp`,
    иначе `>= 0.5` ложно всегда и язык не лочится никогда (решение #39; поймано харнессом `transcribe-lang-test`).
    **Галлюцинации на тишине:** фильтр `Transcriber.isHallucination` (высокий `noSpeechProb` / короткие
    фразы-титры из `hallucinationMarkers`). НЕ включай `chunkingStrategy: .vad` — энергетический VAD
    может срезать тихую реальную речь (потеря контента хуже редкой галлюцинации); таймкоды VAD офсетит
    в абсолютное время, так что дело в сохранности речи, не в диаризации. Пустой результат → `.txt`
    с «(no speech detected)».
    **Подготовка при запуске — `ModelSetup`:** `AppState.init` → `startSpeechModelSetup()`: модели
    диаризации, Whisper **на диск** (`WhisperKit.download(variant:)`, доля — байты на диске), один раз на
    модель — первая загрузка с `prewarm` и **сразу выгрузка** (ключ `speechModelPrepared`). В RAM Whisper
    грузится по-прежнему **лениво** в `ensureLoaded` при первой транскрипции — не путай «скачать / подготовить»
    и «загрузить»: в простое 626 МБ в памяти держать не надо. Очередь перед каждой записью ждёт
    `ModelSetup.shared.run()` — один прогон за раз. **Ловушки:** (1) не качать модель из двух мест сразу —
    обе закачки пишут в одни и те же `*.incomplete` (так было: `ensureLoaded` при записи, законченной во
    время первого скачивания); (2) прогресс WhisperKit считает **файлы** — 625 из 626 МБ в 2 файлах из 17,
    поэтому доля — по байтам (`DownloadProgress`: файлы модели + `*.incomplete` в `.cache` хаба); сменилась
    раскладка хаба — процента нет, полоса без него; (3) **не класть свои файлы в папку модели хаба:** без
    сети `HubApi.snapshot` проверяет у каждого файла там метаданные (так по коду библиотеки) и на чужом
    файле падает — модель перестанет грузиться офлайн; (4) первая загрузка в новой программе (и на новом
    Маке) — 2,4 мин на этом Маке, повторно — 3 с; новые сборки самого приложения кэш не теряют (первая
    расшифровка после сборок 83, 91, 93 — не дольше обычной) — кэш CoreML держится не за сборку; зато
    копия модели в другой папке готовится заново (отсюда «модель@папка» в ключе `speechModelPrepared`);
    смена подписи (Developer ID) не проверялась; (5) **модели — в папке приложения (`ModelStore.base`),
    не в `~/Documents/huggingface`** (умолчание хаб-библиотеки, там Whisper лежал до 2026-11-10): «Документы»
    у macOS под отдельным разрешением — новый человек получал третий системный запрос без объяснения, а
    отказ оставлял приложение без модели; всюду, где создаётся WhisperKit или хаб, передавать
    `downloadBase: ModelStore.base`; (6) `WhisperKit(WhisperKitConfig(model:))` без `load: true` и без
    `modelFolder` модель **не грузит** — только находит, а грузит внутри первой расшифровки; `ensureLoaded`
    теперь грузит сам (`load: true`), из папки, найденной `ModelSetup` (`whisperFolder`), без сети.
    **Переименование во время транскрипции:** `TranscriptionQueue.Job` хранит только `id` — пути
    аудио/`.txt` резолвятся живьём (`AppState.transcriptionPaths(for:)`) в момент использования, а путь
    `.txt` перечитывается **повторно прямо перед записью** (аудио — **после** `ensureLoaded`, т.к. первая
    загрузка модели долгая). Не фиксируй URL в `Job` при постановке в очередь — иначе rename в процессе
    оставит транскрипт под старым именем (решение #35). Нулевой резолв = запись удалили → джоб дропается
    молча (не воскрешать `.txt`). `RecordingsStore.moveTranscript` остаётся для случая «переименовали
    уже готовый транскрипт».
17. **`AppState.transcriptStatus` — полностью прогретый кэш, не «ленивый».** `AppState.init` проходит
    **все** записи один раз и пишет в словарь либо `.done`, либо `.queued` (диск-чек `store.transcriptExists`
    делается там же, единоразово). `stopRecording`/восстановление после краша тоже сразу пишут ключ.
    Поэтому `transcriptStatus(for:)` почти всегда берёт готовое значение из словаря; фолбэк на
    `store.transcriptExists` внутри неё — только страховка, а не штатный путь. Не убирай прогрев из
    `init`: без него `RecordingsListView` (`TranscriptBadge`/`transcriptMenuItem`) на каждое появление
    строки в `LazyVStack` при скролле бьёт по диску синхронно на `@MainActor` — на списках с большим
    числом старых записей это заметно тормозит скролл.
18. **Список записей = `ScrollView` + `LazyVStack` (НЕ `List`, НЕ `pinnedViews`).** Записи
    сгруппированы по дням (`dayGroups`). Заголовок дня закреплён сверху через **`.safeAreaInset(edge:.top)`**
    (`StickyDayHeader`) — он всегда виден (не по порогу скролла: иначе у потолка мигает «исчез/появился»),
    и `safeAreaInset` **сам отодвигает ползунок скролла под бар** (не заезжает на него). Текст бара =
    текущий верхний день (`stickyDay`), определяется по `minY` строк через `DayOffsetKey`/`onPreferenceChange`;
    меняется мгновенно (без анимации). Фон бара — `VisualEffectView(.hudWindow,.behindWindow)` (то же стекло,
    что фон окна в `ContentView`) — читается как текст на окне; не заменяй на `.ultraThinMaterial`/непрозрачный
    цвет («коробка») и не делай per-section вибрантные заголовки (мигали на скролле). **Inline-заголовок
    самого верхнего дня не рисуется** (`groupIndex > 0`) — иначе дубль с баром у потолка и при overscroll;
    у остальных дней inline-разделители (`DayHeaderLabel`) остаются. Не переводи на `List` (у него плавающий
    заголовок получает неубираемую серую «вдавленную» подложку — решение #37) и не возвращай `pinnedViews`
    (заголовки «выталкивали» друг друга + мигали). Осознанный компромисс: `LazyVStack` не переиспользует
    ячейки → скраб ползунка может дёргаться на многих тысячах записей (на реальном объёме — гладко). Ряд
    дёшев при материализации (инвариант #17 + кэш `DateFormatter`/`NSFont`). Контент отступает справа на
    `scrollerLane` (16) через `.contentMargins(.trailing, …, for: .scrollContent)`, а окно на столько же
    шире — чтобы оверлейный скроллбар жил в своей полосе справа и не накрывал «⋯» (см. инвариант #11).
19. **Запись экрана = отдельный `SCStream` (video-only); звук звонка идёт не через него.** Фильтр окна
    урезал бы и системный звук до этого приложения, поэтому звук пишет `CallRecorder` своим путём (tap на
    звук всех программ; у запасного способа — аудио-стрим на весь дисплей), а видео — отдельный
    `ScreenRecorder` с выбранным фильтром. Звук в видео —
    не со стрима экрана, а **тее сведённого микса** из `CallRecorder.mixLoop` (`setAudioTap`) → идентичен
    `.m4a`. Тее читается на mix-потоке под коротким `NSLock` (это не realtime IOProc — допустимо).
20. **Видео пишется на ВСЮ длину записи; синхрон с аудио — через тее-семплы.** Master clock видео =
    `offset + (тее-семплов)/48000`. На паузе `CallRecorder` дропает семплы → тее замирает → видео-clock
    замирает сам (отдельной паузы видео НЕ нужно). Кадры гонит fps-таймер (pull-модель: колбэк стрима
    лишь кладёт «последний кадр»; таймер штампует его или чёрный «No picture» текущим clock). **В режиме
    захвата, пока стрим не отдал первый кадр, «No picture» НЕ пишется** (иначе митинг, начатый с видео,
    мигал бы плейсхолдером доли секунды); первый реальный кадр заякорен на старт (`liveStarted`) → видео-ряд
    с t=0 без чёрного зазора. Экран выключили посреди записи — видеофайл НЕ останавливается, пишет «No picture». Включили посреди —
    `[0, offset)` back-fill'ится чёрным, аудиодорожка видео стартует с `offset` (интро без звука; полный
    звук в `.m4a`). Все видео-аппенды (back-fill + тики) — на одной serial `timerQueue` (→ `lastVideoPTS`
    без лока); `DispatchSourceTimer` создаётся синхронно в `start()`, иначе стоп мог бы словить гонку и
    оставить несцелленный таймер (краш при dealloc).
21. **Микрофон — на шкале системного звука по отметкам времени, не по счёту (`MicAlignment`).**
    Шкала файла = системный поток: n-й отсчёт файла = n-й системный отсчёт, его не трогаем (на нём
    голос собеседника). Каждый системный буфер оставляет якорь «индекс i = время хоста t»; место
    микрофонного буфера = якорь + (его PTS − t) × 48000. Микрофон отстал от своего места — тишина в
    пропуск (отсчёты реально потеряны); ушёл вперёд — выбросить опоздавший повтор. До 1 мс не трогать
    (дрожание меток). Микшер ждёт микрофон до `micJitterWindow` и лишь потом сводит этот кусок с
    тишиной — и сообщает об этом `mixerPadded`, чтобы опоздавшие отсчёты потом выбросились, а не
    сдвинули микрофон. До первого системного буфера микрофон выбрасывается (шкалы ещё нет); пауза и
    перезапуск стрима сбрасывают якорь. **Ловушка, из-за которой это есть:** старое «бери сколько
    пришло, недостачу — тишиной» ставило опоздавший на 10–20 мс буфер ПОСЛЕ тишины, и микрофон
    навсегда уезжал назад — ступеньками, до 250 мс за час (37 звонков, 2026-11-05). Обе метки
    времени — часы хоста: в самопроверке все буферы легли с расхождением 0 отсчётов. Если когда-нибудь
    окажутся на разных часах (расхождение > 10 с), выравнивание выключается само, в логе «OFF».
22. **В микс идёт очищенный микрофон (`CallMixer`), дорожки 2 и 3 — сырые.** Микрофон проходит
    WebRTC AEC3 + шумодав (сильный) + фильтр низа, образец — системный звук того же момента; для
    микса ещё и выравнивание громкости (AGC2 в том же экземпляре, `CallMixer.MicLevel`; не добавляет
    задержки — проверено, сдвиг 0), для расшифровки (`CallSides`) — без него. **На Windows** (пока без
    WebRTC) правило то же: в миксе — микрофон, выровненный `typedup_core::level::MicLevel` (своё простое
    AGC, без задержки), дорожки 2 и 3 и расшифровка — сырые. Задержку эха AEC3 находит сам — не подсказывать. WebRTC работает
    кадрами по 10 мс, и её выход **отстаёт от входа на 708 отсчётов** (48 кГц: разделение на полосы 36 +
    AEC3 384 + шумодав 288; AEC отдельно 420, шумодав отдельно 324) — это свойство алгоритма, не звука.
    `CallMixer` держит сырые сигналы на столько же, так что n-й отсчёт выхода = n-й входа на всех трёх
    дорожках; первые 708 очищенных отсчётов выбрасываются, а `finish()` в конце прогоняет тишину, пока
    не выйдет последний настоящий отсчёт — длина файла не меняется. **Сменились библиотека, частота или
    настройки — перемерить:** `echo-remix` по звонку, затем корреляция `clean.f32` с `mic.f32` там, где
    говорит владелец, — пик должен быть на 0 (2026-11-05: 0–1 отсчёт; `clean` побитово = эталонная
    программа со сдвигом 708). Всё на потоке-микшере, не в колбэках; ~2% одного ядра (час звонка —
    84 с в `echo-remix`). Выключатель для диагностики: `defaults write app.typedup.mac
    echoCancellation -bool NO` (со следующей записи; в логе «off by setting»).
24. **Звонок «затих» ≠ «кончился» (`CallDebouncer`, `CallRecorder.hold`).** Источник звонка
    неактивен → `quiet`: запись идёт, но микшер отдаёт звук не в файл, а в удержание (три кольца по
    45 c, на всех дорожках одинаково). Источник вернулся за `stopGrace` (30 c) → `releaseHold`:
    удержанное сливается в писатель порциями, пока у него есть место, новые куски встают за ним —
    порядок и шкала сохраняются. Не вернулся → `ended` → `stopRecording`: `stop()` выбрасывает
    удержанное (`discardedSeconds`), длительность в манифесте — без него. Видео: его часы идут по
    звуку, поэтому во время удержания картинка стоит, как на паузе, а при возврате звук догоняет
    разом (кольцо видео 16 c). **Ловушка:** не писать удержанное из главного потока — у колец писателя
    один производитель (поток-микшер); `stop()` доливает остаток сам, только когда поток-микшер уже
    закончил (`mixFinished`). Проверка без звонка: `--self-test-hold A:B` / `A:` (ниже).
23. **Запись в три дорожки расшифровывается по сторонам (`CallSides`, `Transcriber.transcribeBySide`).**
    Дорожка 3 — звонок, дорожка 2 после `CallMixer` — комната; каждая сторона: свой язык (по
    `speechOnly` — только кускам речи этой стороны; не решилось — язык другой стороны), свой Whisper,
    своя диаризация — **офлайновая** (`OfflineDiarizerManager`, PLDA + VBx, порог
    `TranscriptionConfig.sideClusteringThreshold = 0.7`; потоковая `DiarizerManager` осталась для
    микса) + `mergeFragments` (голос < 15 с или < 5% стороны — к соседнему; главный голос стороны —
    никогда: в коротком звонке мелкие все) и то же по словам (`mergeSmallVoices`, < 25 слов); id спикера
    `room:<голос>` / `call:<голос>`. Диаризатор чувствителен к уровню: на дорожке ×2.5 он нашёл на
    стороне владельца два голоса, на ×1 — один; подавать как есть.
    Порог речи на дорожку — середина (в дБ) между полом (10-й перцентиль кадров по 10 мс, без
    цифровой тишины < −110 дБ) и громким краем (99.5-й); разница < 20 дБ или край < −65 дБ — на
    дорожке речи нет. Сегмент Whisper выбрасывается, если в ±1 с вокруг него у его стороны меньше
    0.2 с речи (галлюцинации на тишине). Реплика стороны рвётся на паузе > 1.5 с (`lineGap`), потом
    реплики обеих сторон сортируются по началу и соседние одного спикера склеиваются
    (`TranscriptCombiner.lines/interleave`). Нет речи ни на одной дорожке или чтение упало — по миксу,
    как раньше. **Ловушки:** (1) Whisper на миксе пропускал собеседника целыми фразами и сдвигал
    таймкоды слов на 1–2 с — поэтому не «распознать микс и разложить слова по дорожкам», а
    распознавать каждую сторону; (2) старое выравнивание по предложениям (`realign`, окно до 50 слов)
    на длинной фразе без знаков препинания отдавало реплику собеседника владельцу — между сторонами
    оно не применяется, только внутри стороны (голоса диаризации). Память: обе стороны в 16 кГц
    держатся одновременно, ~460 МБ на час звонка (раньше ~230 МБ — один микс).
25. **Имена вместо «Speaker N» (`SpeakerNames`, `NameModel`); владельцу имя от модели не даётся.**
    Владелец — главный голос комнаты (больше всего слов среди `room:*`): имя — из настроек, не задано —
    «Me» на языке его стороны (`ownerLabel`: «Я», «Ich»…). Чужое имя даётся,
    только когда к человеку **обращаются**; модель отвечает лишь на закрытые вопросы про одно слово
    и 5 реплик вокруг (имя ли; обращение / самопредставление / о ком-то; второй вопрос — «говорят
    ли ему»), **кому** — решает очередь реплик (следующий говорящий), не модель. Проверки, без
    которых на 38 звонках было больше неверных имён, чем верных: кандидат не встречается строчным;
    не один на реплике; отделён знаками и запятой (иначе «Сирус.» в перечислении); по-русски —
    именительный или усечённая форма (не «Андрея»); обращение с не-его именем не достаётся владельцу
    (люди рядом с собеседником, песня, «Леш» в звонке на двоих); одно имя — одному. Без имени
    владельца его ответы на обращения — голоса, которые не показываются: они только не дают отдать это
    имя другому без двойного перевеса — иначе его имя досталось бы тому, кто ответил вместо него (до
    2026-11-09 без имени владельца чужих имён не давали вовсе). **Ловушки:** (1) подсказки в
    промптах — выдуманные, не из проверочных звонков: с фразами из них результат был подогнан;
    (2) «рассуждение» Qwen3 не помогло — те же 12 звонков, три верных имени потеряны, в 10 раз
    медленнее; (3) грамматику ко всему словарю на каждом токене не применять — вопрос шёл минуты;
    (4) правишь промпт или правило — `names-test --check`, потом `names-test` по 38 звонкам с
    `--sides` и сравнить. Только латиница и кириллица (кандидат — слово с заглавной).
26. **Модели в памяти — только пока идёт расшифровка; имена — где памяти хватает (`MemoryUse`).**
    Замер 2026-11-11 (M1 Pro, 32 ГБ): приложение, которое ничего не делает, держало 456 МБ — при
    запуске `ModelSetup` загружал модели голосов «для проверки» и выбрасывал, а ~420 МБ графической
    памяти оставались до выхода; после первой расшифровки Whisper и модели голосов оставались
    загруженными (ещё сотни МБ); модель имён (файл 2.5 ГБ и ~0.9 ГБ сверх него) грузилась поверх них.
    Теперь: при запуске ничего не загружается (проверка файлов и отметка `speakerModelsChecked`);
    с 2026-11-12 модели живут только в процессе расшифровки одной записи (`TranscriptionWorker`) и
    уходят с ним — приложение держит ~25 МБ всегда; перед моделью имён модели речи отпускаются;
    имена других людей сами включены только от 12 ГБ памяти. Цифры — `01-decisions.md`,
    запись 2026-11-11 «Память». **Ловушки:** (1) «77 МБ в простое» из старого плана — это resident
    size; macOS считает за приложением `phys_footprint` (Мониторинг системы, `footprint`), а в нём
    графическая память есть, отображённых с диска файлов моделей нет — мерить им, файл модели имён
    прибавлять отдельно; (2) `Transcriber` — actor, а у actor-а на каждом `await` входит следующий:
    `letModelsGo` сначала убирает модели из своего состояния и только потом ждёт их выгрузки, иначе
    вошедшая расшифровка взяла бы модель, которую выгружают (в процессе расшифровки одной записи это
    шаг имён; `unload` для очереди остался для dev-CLI); (3) расшифровку побайтно сравнивать
    осторожно: WhisperKit на трудном отрезке повторяет попытку с температурой и выбирает слова
    случайно (`TokenSampler`, `temperatureFallbackCount` по умолчанию 5) — три прогона одного
    47-минутного звонка дали 3648, 3640 и 3622 слова, а у двухминутного 2026-11-12 два прогона одним и
    тем же кодом разошлись в одной строке; 9-минутный пока совпадает всегда — сверять на нём, а где
    разошлось, смотреть, одна ли и та же это строка у старого и нового кода; (4) на Маке с 8 ГБ не
    проверено ничего — все замеры с 32 ГБ; (5) процесс расшифровки — та же программа, запущенная
    приложением: разрешения macOS он получает от приложения как «ответственного», поэтому проверять
    его — запуском приложения через `open`, не программой из терминала (иначе ответственным будет
    терминал).
27. **Подпись: защищённый режим и одно право — на микрофон (`Scripts/TypedUp.entitlements`).**
    Защищённый режим нужен для проверки у Apple (шаг 10) и включён у всех сборок, чтобы каждый день
    работала та же подпись, что уйдёт людям. Под ним macOS **молча** отказывает в микрофоне приложению
    без права `com.apple.security.device.audio-input` — ни запроса, ни ошибки, просто тишина на дорожке.
    Звуку звонка (Core Audio tap) и видео экрана (ScreenCaptureKit) права не нужны — только разрешение
    пользователя. «Отпечаток» подписи (`codesign -d -r-`: имя +
    сертификат) от режима и прав не зависит — разрешения macOS и «своя ли это версия» у обновления
    остаются прежними. В приложении одна программа; появится вторая (фреймворк, помощник отдельным
    файлом) — подписывать её саму, до бандла, без `--deep`: `release.sh` не пропустит выпуск, где у
    любой программы внутри нет защищённого режима. **Ловушки:** (1) проверять запись под новой подписью
    — запуском через `open` (`open -n -g -j "Typed Up.app" --args --self-test-recording 8 --background`),
    не программой из терминала: иначе разрешение на микрофон спрашивается у терминала, а не у
    приложения, и проверка ничего не говорит; потом уровень дорожки 2 во временном файле
    (`ffmpeg -i … -map 0:1 -af volumedetect`): живой микрофон в тишине — около −53 дБ, отказ — −91 дБ;
    (2) при каждом запуске в логе `tccd` строка «Prompting policy for hardened runtime; service:
    kTCCServiceAppleEvents requires entitlement com.apple.security.automation.apple-events but it is
    missing» — это система при регистрации приложения спрашивает о нём (`appleeventsd`,
    `kAECheckinApp`); приложение событий Apple не шлёт, право не добавлять; (3) `get-task-allow` не
    нужен и повседневной сборке: `footprint`, `vmmap`, `heap`, `sample` работают без него (проверено
    2026-11-11), а Apple сборку с ним не примет; (4) на память в покое режим не влияет: 24–26 МБ в
    четырёх запусках итоговой сборки (два замера по 36–37 МБ в день включения не повторились — не
    записывать на счёт режима то, что видел дважды); (5) включён ли режим на деле, показывает
    `DYLD_INSERT_LIBRARIES=/нет/такой.dylib "Typed Up.app/Contents/MacOS/TypedUp" --version`: под
    защищённым режимом переменная не действует и программа отвечает, без него — падает на загрузке.
    **Смена подписи на Developer ID (шаг 10) — это смена «отпечатка»:** macOS спросит оба разрешения
    заново, а копии с подписью «Recorder Dev» новую версию сами не поставят (обновление берёт только
    подписанное тем же, кем подписана работающая копия). Решено 2026-11-11: до шага 10 приложение
    никому не раздаётся, так что это коснётся двух Маков — Влада и Севы: первую версию с подписью
    Apple там ставят руками и один раз заново выдают разрешения.
28. **Вёрстка — по одной сетке, числа — из одного места** (решение 2026-11-30). Мак: `enum Layout`
    (`Sources/Recorder/Views/Layout.swift`: шкала отступов 4 · 8 · 12 · 16 · 24 · 32, поле окна 24,
    карточка 16, раздел 24, заголовок → карточка 8, название → подпись 4, колонка иконок 32, радиусы) и
    `LabelWithNote` — строка с подписью. Windows: CSS-переменные в `:root` файла `windows/app/ui/style.css`
    (`--space-1…6`, `--margin`, `--card-pad`, `--section-gap`, `--title-gap`, `--note-gap`,
    `--row-height`, `--icon-column`, `--control-height`, `--trailing-width`, радиусы, шкала шрифтов).
    Новый отступ, размер или радиус в окне — из них, не числом; нужного значения нет — добавить его туда,
    в обоих приложениях. Линии: текст строк записей, заголовки дней и разделители — на одной левой линии
    (Мак: колонка ▶ 32 + 8); бейджи и «⋯» — колонки по 32; переключатели, кнопки и полосы — к одному
    правому краю; подписи — в колонке названия. Settings на Маке — сгруппированная форма: её поля задаёт
    macOS, `contentMargins` их удваивает. Правил вёрстку — снимки (`--self-test-snapshots`; главное окно и
    окно знакомства — `--self-test-site-shots`), Windows — headless Chrome с заглушкой `window.__TAURI__`
    вне `windows/app/ui` (как в решении).

**Свой файл — запись с одной дорожкой** (features §29). Мак расшифровывает такую старым путём (голоса
на одной дорожке, `Transcriber.transcribe` при числе дорожек меньше трёх); Windows — одной стороной
`file` (`worker::read_sides`), реплики «Speaker 1». Число дорожек и есть признак: импорт обязан
выдавать ровно одну (Мак — `import-test` сверяет это на трёхдорожечном файле), иначе запись пойдёт
«по сторонам» и первый голос станет «Me». В папку записей по умолчанию на Маке нельзя писать
недописанный `.m4a`: при запуске он подбирается как осиротевшая запись (`recoverOrphans`).

## Где что лежит (быстрый поиск)

- Состояние/логика записи и автозахвата → `AppState`.
- «Как понять, что идёт митинг» → `AudioProcessTap.activeSources()` + `MeetingMonitor` + реестр
  `MeetingSources`. Тумблеры источников (apps/browsers) → `Views/SettingsView.swift` +
  `AppState.detectMeetingApps`/`detectBrowserMeetings`.
- «Как пишется звук / микс / ресемпл» → `CallRecorder`.
- «Куда сохраняются файлы / имена / экспорт / корзина / переименование» → `RecordingsStore`
  (`~/Library/Application Support/Typed Up/Recordings/`); переименование из UI — `AppState.rename`.
- Разрешения → `Permissions` (состояния и запросы), `SystemAudioCheck` (разрешён ли звук Мака),
  `Views/SetupView.swift` и `Views/ScreenPickerView.swift` (где спрашиваются), `AppState`
  (`checkSystemAudio`, `systemAudioChecked`, `verifySystemAudioSoon`).
- Меню-бар / иконки трея → `Views/MenuBar.swift` + сцена в `RecorderApp`.
- Иконка приложения (Dock/Finder) → `Scripts/make-appicon.swift` (вектор, концепт C) →
  `Resources/AppIcon.icns`. Не путать с иконками трея.
- Настройки/выбор мика → `Views/SettingsView.swift` + `AudioDevices` + `AppState.selectedMicrophoneUID`.
- Имена приложения (системное имя, папки данных и лога, имена файлов лога) → `AppPaths`
  (`Sources/RecorderLogic`); имя в окнах → `AppInfo.name`; имя бандла и процесса → `Scripts/build-app.sh`.
  Перенос со старого имени → `RenameMigration` (`RecorderLogic`) + `Rename.swift`.
- Файл диагностики для поддержки → `Diagnostics.swift` (сводка, сбор, zip; `AppState.saveDiagnostics`) +
  `DiagnosticsLog` (файлы лога). Кнопка — `Views/SettingsView.swift` (секция «Help») и меню Help
  (`RecorderApp`).
- Лицензии компонентов → `Views/LicensesView.swift` (окно) + `Scripts/build-app.sh` (что кладётся в
  `Contents/Resources/Licenses`) + `Resources/Licenses/` (модели) + скрипты сборки библиотек в `Vendor/`.
- Воспроизведение записей / мини-плеер → `PlaybackController` (`AppState.playback`) + `Views/MiniPlayerView.swift`
  + кнопка ▶ в `Views/RecordingsListView.swift` + in-flow-подключение в `Views/ContentView.swift`.
- Транскрипция / распознавание спикеров → `Sources/RecorderTranscription/` (`Transcriber`, `CallSides`,
  `TranscriptCombiner`) + `Sources/Recorder/Transcription/TranscriptionQueue` + `AppState.transcriptStatus`/`applyTranscriptStatus`/`retryTranscript`/`revealTranscript`
  + `RecordingsStore.transcriptURL/revealTranscript/moveTranscript` + `Views/RecordingsListView.swift`
  (`TranscriptBadge` — кнопка 💬: клик → `AppState.openTranscript` открывает `.txt`; «Show transcription»
  в `contextMenu` — reveal в Finder). Папка `Transcripts/` рядом с `Recordings/`.
- Запись экрана / видео → `ScreenRecorder` (2-й SCStream + AVAssetWriter H.264+AAC) +
  `Views/ScreenPickerView.swift` (in-app sheet-пикер экранов/окон с превью + Record) + `AppState` (`screenCaptureState`,
  `startScreenRecording`/`pickAndEnableScreen`/`disableScreenCapture`/`beginScreenEngine`/`handleScreenError`)
  + `CallRecorder.setAudioTap` (тее аудио) + `RecordingsStore` (`videoDirectory`, `videoURL`, `revealVideo`,
  `moveVideo`; папка `Video/` рядом с `Recordings/`) + `Models.Recording.videoFileName` +
  `Views/StatusCard.swift` (кнопка) + `Views/RecordingsListView.swift` (`VideoBadge` → reveal `.mp4`).

## Сборка / запуск / отладка

**Windows** (`windows/`, план — `PRD/plans/windows.md`): собирается и проверяется в виртуалке на этом Маке.

```bash
bash windows/vm/make-vm.sh ~/Downloads/Windows11_Client_arm64_*.iso   # один раз: машина в UTM, ~25 мин
bash windows/vm/vm.sh put windows/vm/install-tools.ps1 && \
  bash windows/vm/vm.sh ssh 'powershell -ExecutionPolicy Bypass -File install-tools.ps1'   # один раз, ~40 мин
bash windows/vm/vm.sh sync                                    # windows/ из репозитория → C:\Users\tester\typedup
bash windows/vm/vm.sh ssh 'cd typedup\windows; cargo test --workspace'              # тесты
bash windows/vm/vm.sh ssh 'cd typedup\windows\app\src-tauri; cmd /c "cargo tauri build 2>&1"'   # установщик
bash windows/vm/vm.sh screen && open /tmp/typedup-vm.png      # что на экране; click X Y / type "…" — ввод
# детект и запись: «звонок в Slack» на 40 с с тоном 440 Гц (cargo build --release -p fake-call; копия slack.exe)
bash windows/vm/vm.sh run 'C:\Users\tester\trial\slack.exe' 40   # журнал: [detect] …, [record] … (итог потоков)
# запись: %LOCALAPPDATA%\app.typedup.windows\Recordings\Meeting ….m4a; разобрать на Маке — ffprobe / ffmpeg -map 0:a:N
```

Звук в виртуалке для проверки качества не годится: VB-CABLE отстаёт/спешит часами на ~6 %, а process
loopback теряет до половины периодов (проверено по фазе тона 2026-11-27: дыры — настоящие потери, не
ошибки отметок времени; запись правильно ставит на их место тишину). Виртуалка проверяет путь — детект,
файл, дорожки, удержание, — а разборчивость и потери — только живой звонок на настоящей Windows.

**Выпуск для Windows.** Версия — в `windows/app/src-tauri/tauri.conf.json`; поднять её, слить в `main`,
дождаться зелёной сборки `windows` на этом коммите (или на прошлом коммите `main` с тем же кодом Windows,
что перечисляют `paths` в `windows.yml`: после правки одних документов новая сборка не нужна), затем:

```bash
bash Scripts/release-windows.sh --notes "Что изменилось."   # → dist/site/windows/, тег windows-v<версия>
bash Scripts/publish.sh                                     # сайт + выпуски Мака + windows/, одной выкладкой
git push origin windows-v<версия>
```

Ключ обновлений — в связке ключей («Typed Up for Windows update key», `app.typedup.windows-update-key`);
открытая половина — `plugins.updater.pubkey`. Подпись привязана к версии (`requireSignedVersion`): список
с другим номером рядом с этим файлом копия не примет. Адрес списка
(`https://typedup.pages.dev/windows/latest.json`) после первой раздачи не менять. `publish.sh` не выложит
сайт без `dist/site/windows/`, если Windows-список уже на сайте, и не выложит версию старше выложенной.
Копия, собранная не в CI (без `TYPEDUP_RELEASE`), не обновляется: в настройках — «Updates are off».

**Проверка обновления вживую** (Windows) — пробным выпуском, своим одноразовым ключом, с Мака:

```bash
bash Scripts/release-windows.sh --test --notes x       # пробный ключ → dist-test/windows-test-key(.pub)
# пробные сборки в виртуалке: --config с версией, пробным ключом и адресом на Маке (192.168.65.1 — Мак
# для машины UTM в сети «shared»; http разрешён только пробной сборке):
#   {"version":"0.1.1","plugins":{"updater":{"pubkey":"<.pub>","endpoints":["http://192.168.65.1:8765/windows/latest.json"],
#    "dangerousInsecureTransportProtocol":true}}}
#   $env:TYPEDUP_RELEASE = "1"; cargo tauri build --config trial-0.1.1.json   (и так же 0.1.0)
bash Scripts/release-windows.sh --test --version 0.1.1 --from <папка с установщиком 0.1.1> \
    --url http://192.168.65.1:8765/windows --notes "…"   # → dist-test/site/windows/
python3 -m http.server 8765 -d dist-test/site            # раздать
```

Поставить в виртуалке пробную 0.1.0 (`/S`), запустить с `--background` (`vm.sh run`) и не трогать мышь:
через ~30 с проверка, скачивание, через минуту без ввода — установка (окошко установщика) и запуск 0.1.1 в
трее, без окна. Пока окно приложения открыто (не свёрнуто), само оно не ставится — только «Restart to
Update» в настройках, после которого окно возвращается. Видно в журнале `%LOCALAPPDATA%\app.typedup.windows\logs\typedup.log`
(`[update] …`, `[app] started 0.1.1 in the background`).

**Мак:**

```bash
bash Scripts/build-app.sh      # собрать Typed Up.app (подпись Recorder Dev или ad-hoc; защищённый режим, право на микрофон)
codesign -dvvv "Typed Up.app" 2>&1 | grep flags                 # flags=0x10000(runtime) — защищённый режим
codesign -d --entitlements - --xml "Typed Up.app" | plutil -convert xml1 -o - -   # права в подписи
                               # штамп сборки до подписи: CFBundleVersion = 200 + число коммитов,
                               # GitCommit = короткий хэш (+ «+», если в коде есть
                               # незакоммиченные правки). Версию для людей ставит выпуск (release.sh)
open "Typed Up.app"

# Иконка генерится автоматически, если Resources/AppIcon.icns отсутствует.
# Перерисовать после правки вектора (Scripts/make-appicon.swift):
swift Scripts/make-appicon.swift Resources/AppIcon.iconset && \
  iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
# Если Dock/Finder показывает старую иконку (кэш) — пересобрать и сбросить кэш:
#   .../LaunchServices.framework/Support/lsregister -f "Typed Up.app" && killall Dock

# Диагностический CLI (не входит в .app):
# Регрессия жизненного цикла спикеров (без моделей/аудио, работает с Command Line Tools):
swift run -c release diarization-state-test

# Детект:
swift build --product diag
BIN="$(swift build --product diag --show-bin-path)/diag"
"$BIN"            # снимок: все аудио-процессы + их состояния входа/выхода
"$BIN" --inputs   # список устройств входа (микрофоны, включая виртуальные)
"$BIN" --watch    # наблюдение ~25с; строка detect= = источники, которые приложение сочтёт
                  # активными (input AND output) — для проверки детекта всех приложений/браузеров
"$BIN" --taptest global   # тест CoreAudio tap (наследие; CLI без TCC-прав даёт тишину)

# Что делает Typed Up при каждом ответе на вопрос macOS о системном звуке (сам Typed Up не трогает):
bash Scripts/system-audio-check.sh   # кладёт программу приложения в «Typed Up Check» (app.typedup.check) в
                                     # .build/ и открывает с --system-audio-trial (`SystemAudioTrial`): каждые
                                     # несколько секунд — проверка окна знакомства и захват записи; afplay
                                     # играет неслышный тон. У Мака ответить на вопрос; после «Не разрешать» —
                                     # включить копию в System Settings. RESULT: allowed / refused, then
                                     # allowed … / refused; в конце ответ забывается (tccutil), бандл удаляется

# A/B транскрипции по языку (решение #39; не входит в .app):
swift build --product transcribe-lang-test
TB="$(swift build --product transcribe-lang-test --show-bin-path)/transcribe-lang-test"
"$TB" --out /tmp/lang-ab "путь/к/Meeting ….m4a" …   # печатает детект-язык + old(ru) vs new(детект)
"$TB" --detect-scan "путь/к/….m4a"                    # вердикт детектора языка и громкость по окнам всей записи
"$TB" --force uk --out /tmp/x "путь/к/….m4a"          # один проход с прибитым языком (спасти испорченную запись)
"$TB" --diarize 0.7 --diarize 0.5 "путь/к/….m4a"      # только разбивка по голосам с заданным порогом: кто сколько говорил
"$TB" --clusters 2 "путь/к/….m4a"                     # то же с «ровно N спикеров» (в FluidAudio 0.15.4 на деле не подействовал)
```

**Расшифровка записей тем же кодом, что в приложении** (`transcript-test`, не входит в .app) —
пишет `.txt` в свою папку, файлы приложения не трогает; `--mono` — по-старому (по голосу на миксе),
`--words` — ещё `<имя>.words.tsv`: каждое слово, его время и id спикера:

```bash
swift build -c release --product transcript-test
.build/release/transcript-test --words --out /tmp/tt "путь/к/записи.m4a" …
log show --last 30m --info --predicate 'subsystem == "app.typedup.mac" AND category == "transcribe"'
```

**Сколько памяти стоит расшифровка** — в логе после каждой расшифровки, и в приложении, и здесь:
`memory at most: speech 1319 MB, names 1125 MB plus the model's own file (2.5 GB, mapped); this Mac has
32 GB`. Это самое большое за шаг речи и за шаг имён, как считает macOS («Память» в Мониторинге системы):
графическая память входит, файл модели имён, отображённый с диска, — нет, поэтому он назван отдельно.
С чужого Мака эта строка приходит в файле диагностики. Что остаётся после работы:

```bash
.build/release/transcript-test --idle 20 --out /tmp/tt "запись.m4a" &   # --owner-only — как на Маке с 8 ГБ
footprint -p $!            # системная утилита: сколько держит процесс сейчас и из чего это состоит
```

**Очередь расшифровки самого приложения без звонка** (`--self-test-transcribe`; основной экземпляр
закрыть): записи идут через настоящую `TranscriptionQueue` — каждая в своём процессе расшифровки,
следующая отдаётся сразу после предыдущей; расшифровки ложатся в названную папку, не рядом с записями;
в конце — строка, сколько приложение держит через 10 с после опустевшей очереди. Запускать через
`open`, как запускается приложение (см. #26, ловушка 5):

```bash
open -n -g -j "Typed Up.app" --args --self-test-transcribe /tmp/queue "запись.m4a" "запись.m4a" --background
pgrep -f -- --transcribe-worker                              # идёт ли процесс расшифровки, его номер
# --stop-after 12 в конце команды: первая запись останавливается через 12 с, как по «Stop transcribing»
kill -SEGV $(pgrep -f -- --transcribe-worker)                # падение: запись — failed, очередь — дальше
defaults write app.typedup.mac transcribeWorkerLimitSeconds -float 15   # лимит времени (dev); потом delete
```

Ещё так же, с бинарником из терминала (для `pretendMemoryGB` и т. п. этого хватает):

```bash
"Typed Up.app/Contents/MacOS/TypedUp" --self-test-transcribe /tmp/queue "запись.m4a" "запись.m4a" --background
defaults write app.typedup.mac pretendMemoryGB -float 8     # то же «на Маке с 8 ГБ»: имена выключены сами
"Typed Up.app/Contents/MacOS/TypedUp" --self-test-transcribe /tmp/queue-8 "запись.m4a" --background
defaults delete app.typedup.mac pretendMemoryGB
log show --last 10m --info --predicate 'subsystem == "app.typedup.mac"' | grep -E "self-test|memory at most|let go"
```

`pretendMemoryGB` меняет только то, что включено по умолчанию, и тексты в окнах (со снимками окон —
`--self-test-snapshots` — так видно, что получает Мак с 8 ГБ); в логе при ней написано «pretended».

**Проверка языков без звонка** — `Scripts/make-test-calls.py` собирает синтетические звонки в три
дорожки из `say` (русский↔английский, русский↔немецкий — стороны на разных языках, украинский,
английский, немецкий; эхо собеседника в микрофоне), рядом — сценарий (кто, что, когда); потом
`transcript-test` по ним. 2026-11-05: каждая сторона залочила свой язык, слова сценария вернулись на
своей стороне на 100%.

**Имена по готовым расшифровкам** (`names-test`, не входит в .app) — тот же `SpeakerNames` +
`NameModel`, что в приложении; модель — та, что скачало приложение (без `--model`), или своя копия:
`bash Scripts/fetch-name-model.sh` (один раз, 2.5 ГБ) и `--model`:

```bash
swift build -c release --product names-test
.build/release/names-test --check                                   # правила на поддельной модели
.build/release/names-test --model .build/models/Qwen3-4B-Q4_K_M.gguf --sides sides.json -v *.txt  # [--owner Влад]
# sides.json: {"<имя файла без .txt>": {"Speaker 1": {"id": "room:S1", "words": 812}, …}} — какой номер
# на какой стороне (нужны .txt с номерами: до имён или transcript-test --no-names); его даёт
# transcript-test --words (.words.tsv) по записи. Владелец — «Я», с --owner — по имени.
# Целиком, с распознаванием: transcript-test --model … --out /tmp/tt запись.m4a  # [--owner Влад]
```

**Подавление эха по готовой записи** (`echo-remix`, не входит в .app) — тот же `CallMixer`, что в
записи, по дорожкам 2 и 3 существующего `.m4a`; так проверяется смена настроек без звонка:

```bash
swift build -c release --product echo-remix
.build/release/echo-remix "путь/к/записи.m4a" /tmp/out          # + --no-aec — сырой микс, как до 2026-11-05
                                                                 # + --no-level — микрофон как у расшифровки;
                                                                 # --initial-gain/--rate/--mix-gain… — подбор выравнивания
# → /tmp/out/{mix,mic,clean,system}.f32 (моно float32, 48 кГц, одна шкала) + строка echo cancellation
```

**Первый запуск моделей без нового Мака** (`model-setup-test`, не входит в .app) — тот же `ModelSetup`,
что в приложении, в свою папку; печатает фазы со временем. Первая загрузка здесь — каждый раз:

```bash
swift build -c release --product model-setup-test
.build/release/model-setup-test --base /путь/к/пустой/папке   # скачивание 626 МБ с процентом + первая загрузка
.build/release/model-setup-test                               # папка приложения: только проверка + загрузка
```

**Модели голосов на «чистом» Маке** — они всегда в папке FluidAudio в домашней папке, `--base` на них не
действует. Чужая домашняя папка — через `CFFIXED_USER_HOME` (настройки при этом остаются в настоящей, но
отметка `speakerModelsChecked` несёт путь к папке, так что не мешает):

```bash
CFFIXED_USER_HOME=/путь/к/пустой/папке .build/release/model-setup-test --base "$HOME/Library/Application Support/Typed Up"
```

По логу видно, каким путём пошло: `speaker models downloaded` (не было — скачаны без загрузки), ничего
(на диске, с отметкой), `speaker models: on disk, loaded once to see that they are whole` (на диске без
отметки). Проверено 2026-11-11 все три, и оборванное скачивание — убран `coremldata.bin` из
`Embedding.mlmodelc` и отметка: библиотека заметила, скачала заново, загрузила. **Обновил FluidAudio —
прогони это:** если библиотека сменит папку или имена файлов, приложение их «не найдёт» и вернётся к
загрузке при каждом запуске (строка `downloaded, but not found in …`).

**Модель имён без нового Мака:** `model-setup-test --names --base /путь/к/папке` — скачивание 2.5 ГБ с
процентом, проверка sha256, отметка. Варианты, проверенные 2026-11-10: готовая копия в папке (положить
файл в `<папка>/models/Qwen/Qwen3-4B-GGUF/`) → проверка 2 с и готово; файл нужного размера с другим
содержимым (`mkfile -n 2497280256 …`) → удаляется и качается заново; оборвать (`perl -e 'alarm 12; exec
@ARGV' …`) и запустить снова → докачка с того же места.

**Автозапуск без перезагрузки:** `open -n "Typed Up.app" --args --self-test-login-item` (основной экземпляр
закрыть) — включает и выключает элемент входа через настоящую службу, пишет состояния в лог, возвращает
как было, выходит. Как выглядит сам запуск при входе (без окна), показывает только настоящий вход в
систему: в логе должна быть строка «started by macOS at login».

**Разрешение записи экрана и перезапуск:** `"Typed Up.app/Contents/MacOS/TypedUp" --check-screen-recording;
echo $?` — что macOS отвечает свежему процессу (0 — разрешено); так приложение узнаёт, что разрешение
включили, пока оно работало. `"Typed Up.app/Contents/MacOS/TypedUp" --self-test-relaunch` (основной
экземпляр закрыть) — через 3 с перезапускается так же, как по кнопке «Restart»; в логе «restarting:
self-test» и новый запуск с другим номером процесса. Сами состояния строки в окне знакомства — в снимках
(`welcome-*-screen-asked.png`, `welcome-*-screen-restart.png`).

**Окно знакомства при выданных разрешениях:** `open "Typed Up.app" --args --show-setup` (основной экземпляр
закрыть) — лист откроется и так; посмотреть на вёрстку и состояние модели.

**Выпуск** (features §24). Настоящий — только из чистого `main`, совпадающего с GitHub:

```bash
bash Scripts/apple-signing.sh check   # есть ли сертификат Developer ID и данные для проверки у Apple; чего нет — что сделать
bash Scripts/release.sh 1.0.1 --notes "Что изменилось, словами для людей."   # → dist/site/ и тег v1.0.1
bash Scripts/release.sh 1.0.1 --self-signed --notes "…"   # для своих команд: подпись Recorder Dev, без Apple
bash Scripts/publish.sh               # сайт + dist/site → https://typedup.pages.dev (одним развёртыванием)
bash Scripts/release-key.sh check     # ключ в связке ключей — из тех, которым верит приложение?
bash Scripts/release-test.sh          # сама команда выпуска по пути с Apple — на подставных командах, 38 проверок

# Первая отправка в Apple — пробным выпуском (без тега; настоящих версий не тратит):
SIGN_IDENTITY="Developer ID Application: ИМЯ (TEAM)" bash Scripts/release.sh 9.0.1 --test --build 9001

# Пробный выпуск: из дерева как есть, свой одноразовый ключ, без тега — для проверки обновлений
bash Scripts/release.sh 9.0.1 --test --build 9001        # → dist-test/site/

swift build -c release --product update-test && .build/release/update-test    # правила списка выпусков
.build/release/release-tool verify dist-test/site/releases.txt --keys <файл ключей>   # что в списке
"Typed Up.app/Contents/MacOS/TypedUp" --version             # «Typed Up 1.0 (118)» — и выход
```

**Ключ обновлений Windows** — отдельным архивом, тем же паролем и так же: KV `typedup-backups`, ключ
`windows-update-key-2026-11-26.tgz.enc`, и файл `~/ClaudeManager-backups/2026-11-26/typedup-windows-update-key-2026-11-26.tgz.enc`.
Внутри — `windows-update-key.txt` и `RESTORE.txt` (`bash Scripts/release-windows.sh key import < windows-update-key.txt`).

**Резервная копия подписи** (2026-11-26): сертификат «Recorder Dev» с закрытым ключом и ключ выпусков —
одним архивом, зашифрованным паролем Влада (AES-256, PBKDF2 600 000; пароль — у Влада в Bitwarden,
нигде больше). Лежит в личном Cloudflare (Workers KV, пространство `typedup-backups`, ключ
`signing-backup-2026-11-26.tgz.enc`) и вторым экземпляром — файл
`~/ClaudeManager-backups/2026-11-26/typedup-signing-backup-2026-11-26.tgz.enc` (на этом же Маке: от его
потери не спасает). Восстановить на другом Маке (внутри архива — `RESTORE.txt` с остальным; после
импорта распакованные `Recorder Dev.p12` и `release-key.txt` удалить):

```bash
npx wrangler login                                   # личный аккаунт Cloudflare
npx wrangler kv key get --namespace-id 818d2c73621c4781b6077daf82621c4b signing-backup-2026-11-26.tgz.enc --remote > backup.enc
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in backup.enc | tar xzf -   # спросит пароль
```

Распакованную сборку выпуска команда за собой удаляет и снимает с учёта у macOS (`lsregister -u`):
вторая копия приложения на диске, да ещё новее рабочей, — это то, что macOS может открыть вместо неё.
С 2026-11-12 — и при неудаче, вместе с недоделанными zip и образом диска этого выпуска.

**Проверка у Apple в выпуске** (features §24). Отметка вкладывается в приложение до упаковки: zip и
образ диска, сделанные раньше, держали бы приложение без неё, а вложить её в готовый zip нельзя. Ответ
сервиса читается из JSON (`notarytool submit --wait --output-format json`: поля `id` и `status`); всё,
кроме `Accepted`, останавливает выпуск и печатает `notarytool log`. **Настоящим сервисом этот путь не
пройден ни разу** — сертификата нет; проверены порядок шагов, разбор ответа в том виде, в каком его
описывает `notarytool --help`, и все остановки (`release-test.sh`). Если первый настоящий прогон
споткнётся о формат ответа — он остановится громко, на шаге «Apple's check», с самим ответом на экране.
Правишь `release.sh` — прогони `release-test.sh`; добавил шаг с новым инструментом Apple — добавь ему
подставную команду в `Scripts/release-test/`. При первой подписи сертификатом Developer ID macOS может
спросить доступ `codesign` к ключу в связке ключей — ответить «Всегда разрешать».

**Обновления** (features §25). Правила — без приложения:

```bash
swift build -c release --product update-test && .build/release/update-test
# то же + проверки скачанной версии на настоящем пробном выпуске (подпись рабочей сборки — образец):
.build/release/update-test --release dist-test/site/TypedUp-9.0.1.zip 9.0.1 9001 --like "Typed Up.app"
```

Вживую — только пробными выпусками (§24, `--test`): рабочая сборка из репозитория не обновляется, а
пробный выпуск верит своему одноразовому ключу. Порядок: собрать два выпуска подряд (`9.1.0`, потом
`9.1.1` — список предложит второй); остановить приложение; распаковать первый на место рабочей сборки;
выставить ручки; запустить без окна: `open -g -j "Typed Up.app" --args --background`. Дальше смотреть
лог: `log show --last 10m --info --predicate 'subsystem == "app.typedup.mac" AND category == "update"'`.

```bash
defaults write app.typedup.mac updateListOverride "file://$PWD/dist-test/site/releases.txt"   # или http://127.0.0.1:…
defaults write app.typedup.mac updateFirstCheckSeconds -float 3      # первый взгляд на список (обычно 30 с)
defaults write app.typedup.mac updateCheckEverySeconds -float 20     # как часто (обычно 30 мин)
defaults write app.typedup.mac updateRetrySeconds -float 20          # повтор после неудачи (обычно 30 мин)
defaults write app.typedup.mac updateIdleSeconds -float 0            # сколько никто не трогал Мак (обычно 60 с)
defaults write app.typedup.mac updateConfirmSeconds -float 30        # сколько ждать запуска новой версии (обычно 90 с)
```

Откат: выпуск с `--fail-at-launch exit` (выходит при запуске — возврат через ~12 с) или `hang` (зависает —
возврат по `updateConfirmSeconds`). Адрес из `updateListOverride` меняет только место, откуда читается
список: подпись ключом, который есть в копии, нужна всё равно. **После проверки:** остановить приложение,
`bash Scripts/build-app.sh` (вернёт рабочую сборку на место), удалить ручки (`defaults delete
app.typedup.mac <ключ>`) и папку `~/Library/Application Support/Typed Up/Updates`.

**Сайт** (features §27):

```bash
python3 Scripts/build-site.py                      # черновик → dist/www (нерешённое помечено на страницах)
python3 -m http.server 8777 --bind 127.0.0.1 --directory dist/www    # посмотреть: http://127.0.0.1:8777/
python3 Scripts/build-site.py --final              # для публикации; откажется, пока в Site/site.json пусто
swift Scripts/site-check.swift dist/www            # в движке Safari: 58 проверок, около минуты; --shots ПАПКА — снимки
```

Как проверено 2026-11-12, кроме `site-check`: в Safari на iPhone — симулятор iPhone 17 с iOS 27,
запущенный без окна (`xcrun simctl boot`, `simctl openurl` — страница, разделы по якорям и по
фрагментам текста `#:~:text=…`, `simctl io … screenshot`, `simctl ui … appearance dark`); страница с Мака
отдаётся симулятору по `127.0.0.1` (у него сеть Мака). Первый снимок после загрузки симулятора бывает
чёрным — открыть адрес ещё раз. После — `xcrun simctl shutdown`.

Смотреть через сервер, а не открывая файл: адреса страниц — папки (`/privacy/`). Менял цену, срок или
адрес — только в `Site/site.json`; менял то, что приложение шлёт в сеть, — в тот же день поправь
`Site/pages/privacy.html` и таблицу на `index.html`.

**Картинки для сайта** — само приложение, на выдуманных записях (features §27):

```bash
pkill -x TypedUp                                        # основной экземпляр — закрыть (проверь, что нет записи)
"Typed Up.app/Contents/MacOS/TypedUp" --self-test-site-shots Site/assets/shots --background
open -g -j "Typed Up.app" --args --background           # вернуть основной
```

Что держится на время прогона (`AppState.holdForSnapshot`, `holdModelsForSnapshot`,
`holdPermissionsForSnapshot(microphone:…)`, `license.holdForSnapshot`): выдуманные записи и их статусы,
звонок на 12:41, первая минута окна знакомства. **Список записей в этом прогоне на диск не попадает:**
все пять мест, которые его сохраняли, идут через `AppState.saveList`, а он при удержании молчит;
`delete` и `rename` при удержании ничего не делают; детектор звонков отключается. Проверено: `shasum`
настоящего `recordings.json` до и после прогона совпадает. Плоский серый фон «стекла» за краем экрана
(`VisualEffectView.leftOutOfPictures`) заменён обычным цветом окна — см. features §27. Даты на
картинках — от дня прогона («Today», «Yesterday» верны в день съёмки).

**Пробный период и ключ** (features §26). Правила — без приложения:
`swift build -c release --product license-test && .build/release/license-test`.

Вживую — на рабочей сборке: сборка из исходников не продаётся, но слушается ручек (настоящий выпуск их
не видит — одна из них называет адрес, который говорит «ключ хороший»):

```bash
defaults write app.typedup.mac licenseTestProduct test-product          # копия ведёт себя как продаваемая
defaults write app.typedup.mac licenseTrialSeconds -float 2             # пробный период другой длины
defaults write app.typedup.mac licenseVerifyOverride http://127.0.0.1:8766/v2/licenses/verify   # подставной магазин
"Typed Up.app/Contents/MacOS/TypedUp" --store                            # продаётся ли копия и как что
# основной экземпляр закрыть; --background — без окна:
"Typed Up.app/Contents/MacOS/TypedUp" --self-test-license-gate --background   # после пробного периода запись не начинается
"Typed Up.app/Contents/MacOS/TypedUp" --self-test-activate КЛЮЧ --background   # ввести ключ, как кнопкой Activate
log show --last 5m --info --predicate 'subsystem == "app.typedup.mac" AND category == "license"'
```

Без `licenseVerifyOverride` ключ уходит настоящему Gumroad (выдуманный ключ — «the store does not know
that key»). После проверки — удалить ручки и запись: `defaults delete app.typedup.mac license` (и три
ключа `license…`). Состояния окон — в снимках (`status-*`, `license-*`, `settings-*-end-license-*`,
`welcome-*-license-trial`).

**Перенос со старого имени:** `swift build -c release --product rename-test`, затем
`.build/release/rename-test` — правила `RenameMigration` на своих временных папках; `--move СТАРАЯ НОВАЯ` —
перенос папки данных на копиях (клон настоящей: `cp -c -R`); `--settings` — какие настройки старого
приложения перейдут (только имена). Настоящих папок приложения не трогает, пока их не дали в `--move`.

**Файл диагностики без окна сохранения:** `"Typed Up.app/Contents/MacOS/TypedUp" --self-test-diagnostics
/tmp/d.zip [ПАПКА]` (основной экземпляр закрыть) — через 6 с пишет тот же zip, что «Save Diagnostics…», и
выходит. ПАПКА подменяет `~/Library/Logs/DiagnosticReports`: проверить отбор отчётов о падениях на
выдуманных файлах (имя с исполняемого файла, bundle id в первых 4 КБ, 30 дней, 10 новейших, до 5 МБ).

**Снимки окон без экрана:** `"Typed Up.app/Contents/MacOS/TypedUp" --self-test-snapshots ПАПКА` (основной
экземпляр закрыть) — Settings (верх, середина — секция Transcripts — и низ), `transcript-options-*`
(«Transcribe automatically» выключен, «Delete old recordings» включён на 7 днях, 3 записи), Acknowledgements, окно
знакомства (в том числе `welcome-*-audio-denied` — системный звук выключен — и `-audio-asking` — вопрос
macOS на экране) и окно выбора экрана без разрешения на запись экрана (`screen-permission-*`: не
спрашивали, отправили в System Settings, включено — нужен перезапуск; с разрешением это окно не
рисуется: в нём были бы настоящие окна этого Мака) в PNG, в светлом и тёмном виде, и выход. Окна стоят за краем экрана — на экране ничего не появляется, приложение не выходит на
передний план. **Единственный способ посмотреть на вёрстку из терминала:** права записи экрана у
терминала нет. Материалы (размытие под строками окна знакомства) выходят плоскими. Новое окно — добавить
в список `views` в `SelfTest.runSnapshots`.

**Самопроверка записи без звонка** (`SelfTest.swift`) — настоящий путь `CallRecorder` →
`RecordingWriter`, во временный файл, без записи в список и без расшифровки, потом выход:

```bash
pkill -x TypedUp          # основной экземпляр — закрыть
open -n "Typed Up.app" --args --self-test-recording 8      # 8 с записи → $TMPDIR/typedup-self-test.m4a
open -n "Typed Up.app" --args --self-test-recording 20 --self-test-hold 5:12   # звонок «затих» 5–12 с и вернулся
open -n "Typed Up.app" --args --self-test-recording 20 --self-test-hold 12:    # затих на 12 с и не вернулся
open -n -g "Typed Up.app" --args --background --self-test-recording 8 --self-test-engine taps   # через Core Audio tap
log show --last 5m --info --predicate 'subsystem == "app.typedup.mac"' | grep -E "self-test|capture:|tracks:|alignment|echo"
open "Typed Up.app"                                         # вернуть основной
```

Чтобы проверить содержимое дорожек, во время записи проиграть что-нибудь (`afplay`, для эха — речь:
`say -v Milena "…"`). Для замера задержек брать начало звука, а не корреляцию по чистому тону: она
находит совпадение «через период» (для 523 Гц — 1.9 мс) вместо настоящей задержки — так 2026-10-22 и
ошиблись.

**Дорожки для анализа читать через AVFoundation (`AVAssetReader`), не ffmpeg.** В файле одна общая
метка `iTunSMPB` о 2112 отсчётах «разгона» кодера AAC, а ffmpeg применяет её только к последней
дорожке: у него дорожки 1 и 2 на **44 мс позже** третьей (у каждой дорожки свой разгон, AVFoundation
срезает его у всех). Из-за этого 2026-11-05 вся задержка эха в разборе 37 записей вышла на 44 мс
больше настоящей; рост ступеньками от этого не зависит — там разности. С ffmpeg — срезать первые 2112
отсчётов у дорожек 1 и 2.

**Логи приложения** — в системном логе, подсистема `app.typedup.mac` (`Log.swift`):

```bash
log show --last 1h --info --predicate 'subsystem == "app.typedup.mac"'
log show --last 1d --info --predicate 'subsystem == "app.typedup.mac" AND category == "transcribe"'
log stream --info --predicate 'subsystem == "app.typedup.mac"'      # вживую, во время звонка
```

Уровни: всё, что может понадобиться потом, — `.notice` (сохраняется на диск). `.info` живёт только
в памяти и пропадает за часы: 2026-10-23 строка `asr:` ночного звонка к утру исчезла.

**Своя копия лога — `~/Library/Logs/Typed Up/typedup.log`** (`DiagnosticsLog`, с 2026-11-05; оба его
файла уходят в файл диагностики, `Diagnostics`): системный
лог держит строки приложения ~сутки. Раз в 10 мин, после каждой записи и расшифровки и при выходе
строки этого процесса с нашей подсистемой переписываются из `OSLogStore(scope: .currentProcessIdentifier)`
в файл (локальное время, уровень, категория, текст); приватное остаётся `<private>`. 5 МБ → `typedup.1.log`.
Хранилище может отдать свежую запись дважды (2026-11-11: пять строк конца записи, скопированные в ту же
секунду, легли в файл парами, а в системном логе каждая была одна) — поэтому одинаковая строка за один
проход пишется один раз. Строка несёт время до миллисекунды: совпасть может только такой повтор.
Чтение системного лога медленное (первая копия ~6 с, дальше ~2 с) — поэтому очередь `.utility` и не чаще
10 мин, первая копия через минуту после запуска (тогда выход ждёт ~2–3 с, а не 5–7), при выходе — с
приоритетом `.userInitiated`, ждём до 8 с. **Не `.background`:** такую очередь macOS душит, ожидание на
семафоре её не поднимает — копия при выходе не успевала и за 8 с. Строки последних минут перед падением в файл не попадают (следующий
процесс не видит записей предыдущего) — они есть в системном логе ~сутки.

```bash
tail -50 ~/Library/Logs/"Typed Up"/typedup.log
```

Что там видно: запуск и версия; начало и конец звонка и что сделал автозахват; старт и стоп записи
(источник, папка: по правилу или по умолчанию, микрофон, длительность); перезапуски стрима; язык
расшифровки и почему; число слов; **итог разбивки по голосам** (сколько спикеров); ошибки.
Правила: только `Log.<канал>`, **не `NSLog`** — в этом приложении он до системного лога не доходил
вовсе; пользовательское (имена файлов, пути) — приватным, `.public` — только наше (id источника,
язык, числа); у ошибок файловых операций открыто только `error.logCode` (домен#код), а текст —
приватно: в нём путь, то есть название встречи. **Ничего не логировать из realtime-колбэков**
(инвариант #7).

Отладка звука встроенная в `CallRecorder` была временной (peak-логи в /tmp) и удалена. Если нужно
снова для разовой отладки — FileHandle-лог в колбэке `stream(_:didOutputSampleBuffer:of:)`, и убрать
после; в постоянный код — только через `Log.*` и не из колбэков.

## Параметры (константы), которые стоит знать

- Память: имена других людей сами включены от 12 ГБ (`MemoryUse.roomForNames`); выбор человека —
  `namesInTranscripts` в `UserDefaults` (ключа нет — решает Мак); отметка «модели голосов видели
  целыми» — `speakerModelsChecked` («папка|файлы»); `MemoryUse.Watch` смотрит 5 раз в секунду.
- Детект: `MeetingMonitor.pollInterval=1.5`; в `CallDebouncer`: `appStartStreak=2`, `browserStartStreak=4`,
  `stopGrace=30` (было 1.5 — резало звонки, см. #24). Остановка вручную через перезапуск
  (`StoppedCall`): `reach` = 15 мин, `atLaunch` = 20 с, отметка обновляется раз в 30 с. Удержание в `CallRecorder`: до 45 c на дорожку
  (`heldCapacity`), сливается порциями по 8192, пока у `RecordingWriter` есть место (`freeSpace`);
  аудио-кольцо видео — 16 c.
- Источники митинга и bundle-префиксы — `MeetingSources.all` (Slack `com.tinyspeck.slackmacgap`,
  Zoom `us.zoom.xos`, Teams `com.microsoft.teams`, Webex `Cisco-Systems.Spark`, Discord `com.hnc.Discord`,
  Telegram `com.tdesktop.Telegram` (подтверждён) + `ru.keepcoder.Telegram` (App-Store-клиент,
  ожидаемый) — два разных macOS-клиента;
  браузеры Chrome/Edge/Brave/Arc/Opera/Vivaldi/Yandex/Firefox/Safari — Safari также `com.apple.WebKit`).
  Диаг-таблица дублируется в `Sources/diag/main.swift` (таргет не импортирует модуль) — держать в синхроне.
- Звук: 48 кГц моно, AAC-LC 32 кбит/с **на дорожку**, три дорожки в `.m4a` → ~30 МБ / 40 мин (было ~10 МБ
  на одной); гейн `CallMixer.systemGain=0.8`; микрофон (уже очищенный) — через выравнивание
  `MicLevel.standard` (AGC2: запас 5 дБ, до 30 дБ, старт 15 дБ, 3 дБ/с, шум ≤ −50 dBFS) и ×`mixGain`
  0.63, без выравнивания — ×`micGain` 2.5. Только в миксе, дорожки 2 и 3 сырые.
- Задержка «системный звук → тот же звук в микрофоне через динамики»: **~45–60 мс** на этом Маке в
  самопроверке (2026-11-05, AVFoundation: 57.5 мс; тон 2026-10-22: 59–64 мс), в живых звонках
  **50–115 мс** (медиана AEC3 по 4 звонкам: 52, 60, 68, 108 мс). Цифры ~90–160 мс в записях от
  2026-11-05 мерились через ffmpeg и завышены на 44 мс (см. «Дорожки для анализа…»). До 2026-11-05
  она ещё и росла внутри звонка ступеньками — это был наш сдвиг микрофона при сведении (инвариант
  #21), а не свойство звука. Константой не зашивать — AEC3 находит её сам.
- Подавление эха (`CallMixer`, инвариант #22): 48 кГц, кадр 10 мс, шумодав `kHigh`, фильтр низа вкл.,
  AGC1 выкл., AGC2 (адаптивный цифровой) — только для микса; `webrtcDelay48k = 708` отсчётов; статистика WebRTC — раз в ~10 с при звуке собеседника
  (медиана задержки по первым 720 замерам). WebRTC — `webrtc-audio-processing` v2.1 (коммит
  `846fe90`), версия — в `Scripts/build-webrtc.sh`.
- Выравнивание микрофона: `MicAlignment.tolerance` = 1 мс (меньше — не править), отключение при
  расхождении > 10 с; `CallRecorder.micJitterWindow` = 0.5 с (сколько микшер ждёт опоздавший микрофон).
- Видео: H.264 High `.mp4` + AAC (звук как в `.m4a`), fps 10, **нативное разрешение** (логич. точки ×
  backing scale — читаемый Retina-текст), cap длинной стороны 2560 px, битрейт по разрешению
  (~0.2 бит/пиксель, клэмп 3–16 Мбит/с), GOP ~5 c; back-fill плейсхолдера ≤120 кадров. Ориентир
  ~1–3 ГБ/час (статика меньше). Ключевые ручки — `maxLongSidePixels` и bpp в `ScreenRecorder.swift`.
- Папки под приложения: `UserDefaults` ключ `sourceFolderRules` (`MeetingSource.id` → абсолютный путь);
  выбранная папка пиннится в `Recording.folderPath` на старте записи, потом не меняется. Аудио,
  транскрипт и видео одной записи всегда в одной папке; общие `Transcripts/` и `Video/` — только для
  записей без правила. `recoverOrphans` перебирает целиком ТОЛЬКО папку по умолчанию (она наша);
  для записи в пользовательской папке восстанавливается один путь из маркера `inFlightRecordingPath`
  (`UserDefaults`: ставится на старте, снимается на стопе) — сканировать чужой каталог нельзя, там
  лежит личное аудио. `load()` не выбрасывает запись, чья папка недостижима целиком.
- Bundle id приложения: `app.typedup.mac` (до 2026-11-11 — `agency.abz.recorder`); min macOS 15.0.
  Бандл — `Typed Up.app`, исполняемый файл и имя процесса — `TypedUp`.
- Автозапуск: `UserDefaults` ключ `openAtLoginOffered` — новой установке автозапуск уже предложен (включён
  один раз, если записей нет и приложение в `/Applications` или `~/Applications`). Само состояние
  автозапуска в `UserDefaults` не хранится — его держит macOS.
- Первый запуск (`ModelSetup`, `AppState`): размер Whisper `TranscriptionConfig.whisperModelBytes` =
  626 718 238 (17 файлов, замер 2026-11-10; сменил модель — перемерь); доля читается раз в 0,5 с; повтор
  неудачной подготовки — 60 с; разрешения в открытом листе — раз в 1 с. `UserDefaults`: `speechModelPrepared`
  (модель, у которой уже была первая загрузка), `screenRecordingAsked` (системное окно уже было),
  `systemAudio` (что нашла последняя проверка системного звука: `allowed`/`denied`; ключа нет — не
  спрашивали). Проверка системного звука: тон 25 Гц, −50 дБ; слышен — выше −86 дБ; слушает до 3 с; ждала
  запуска tap 55 с и больше — вопрос macOS закрылся без ответа. После записи с нулями — через 5 с.
- Плеер: periodic observer ~0.2 c; громкость в `UserDefaults` ключ `playbackVolume` (default 1.0).
- Имена: модель Qwen3-4B Q4_K_M (2.5 ГБ, Apache-2.0; ревизия, размер и sha256 — в `NameModelSetup.swift` и
  `Scripts/fetch-name-model.sh`, менять вместе). Лежит в `~/Library/Application Support/Typed Up/models/Qwen/
  Qwen3-4B-GGUF/` (раскладка хаб-библиотеки), рядом скрытая отметка `.Qwen3-4B-Q4_K_M.gguf.sha256` — файл
  грузится только с ней; запас места при скачивании — 0,5 ГБ; повтор после неудачи — 60 с;
  llama.cpp b12110 (MIT); контекст 4096 токенов, все слои на GPU, жадный выбор; вопросов 0–20 на
  звонок, ~1 с каждый, загрузка модели ~2 с; пять реплик в окне; самопредставление — только в
  первых 3 репликах говорящего и первых 120 с. Имя владельца — `UserDefaults` ключ `ownerName`; пусто →
  `SpeakerNames.ownerLabel` по коду языка Whisper («ru» → «Я», «de» → «Ich»…; нет в списке → «Me»).
- Транскрипция: `TranscriptionConfig.whisperModel = "large-v3-v20240930_626MB"` (~626 МБ),
  `TranscriptionConfig.language = nil` → **детект языка один раз по речевым окнам всей записи, затем
  форс на весь файл** (`Transcriber.resolveLanguage`). Константы: `languageProbeWindowSeconds = 30`,
  `languageProbeOffsets = [0.05, 0.2, 0.35, 0.5, 0.65, 0.8]`, `languageProbeSpeechShare = 0.4`
  (порог громкости окна как доля RMS файла), `languageAgreementShare = 0.6` (сколько окон должны
  сойтись), `detectionConfidenceFloor = 0.5` (на голос окна). Не сошлись — откат на per-window
  авто-детект. Не-nil код (`"ru"`/`"en"`) — жёсткий оверрайд. Служебные токены Whisper снимает
  `stripControlTokens`. Папка `Transcripts/`, файл `<basename>.txt`.
- Файл диагностики (`Diagnostics`): отчёты о падениях — за 30 дней, 10 новейших, каждый до 5 МБ; в сводке
  числа пишутся с точкой при любом регионе Мака (читает другой человек).
- Продажа (`Store`, `Licensing`): пробный период 14 дней; номер товара `Store.productID` — пока `nil`,
  то есть ни одна копия не продаётся; проверка ключа — `https://api.gumroad.com/v2/licenses/verify`
  (`product_id`, `license_key`, `increment_uses_count=true`), ждём ответа до 20 с; «Buy» —
  `https://typedup.pages.dev/buy`; пересчёт состояния — раз в 10 минут; запись — `UserDefaults` ключ `license`.
- Обновления (`Updater`, `UpdateHelper`): адрес списка `https://typedup.pages.dev/releases.txt`
  (`AppPaths.releaseList`); первый взгляд — через 30 с после запуска, дальше раз в 30 мин, после неудачи —
  через 30 мин; список — не больше 1 МБ; скачивание не идёт в Low Data Mode; тихий момент — проверка раз
  в 30 с, Мак не трогали 60 с; новая версия подтверждает запуск через 5 с; помощник ждёт выхода старого
  приложения 30 с, отметки — 90 с, а без единой копии приложения 10 с подряд считает запуск
  несостоявшимся; сборке — 3 попытки (`UpdateBook.giveUpAfter`). Выключатель — `UserDefaults` ключ
  `updateAutomatically` (по умолчанию включён). Папка — `~/Library/Application Support/Typed Up/Updates`.

### Записи для Claude, Cursor и терминала (`--mcp`, `--meetings`)

- **Только чтение.** Режим не пишет ни список записей, ни настройки и не создаёт папок
  (`RecordingsStore(readOnly: true)`; на Windows — `settings::read_at`, не `update`). В сеть не ходит.
- **Встреча — только по id из списка.** Ничего из присланного клиентом не открывается как путь; новая
  возможность, которой нужен файл, берёт его из списка по id. Расшифровка — только обычный файл, не ссылка.
- **В stdout режима `--mcp` — только сообщения протокола**, по одному в строке; всё прочее — в stderr.
  `Log.*` и `print` там не звать.
- **Тексты и схемы одни на Маке и Windows.** Меняешь — меняй оба (`Meetings.swift`,
  `core/src/meetings.rs`, `meetings-tools.json`) и прогони обе проверки: `cargo test -p typedup-core
  meetings` и `python3 Scripts/meetings-test.py`.
- **Проверять только на выдуманных данных** (`--data <папка>`): без неё режим читает настоящие записи.
- **Проверка режима стоит первой** (`Launch.main`, `main.rs`): режим узнаётся по первому аргументу,
  остальные режимы ищут свой аргумент среди всех. Новый режим ставить после неё.
- **Аргумент не того вида — ошибка инструмента, не пропуск** (тексты в features §30, одни на обеих
  системах). «No transcript yet.» только когда файла нет; нечитаемый файл и ссылка — «The transcript
  could not be read.».
- **Стало можно читать что-то новое подключённой программе — поправь сайт** (инвариант 21: ответ
  «Is anything uploaded?» и Privacy).

## Чего НЕ делать без необходимости

- Не переводить запись на Core Audio taps без отдельного решения: оно отменит #12 (что показала
  проверка 2026-11-13 — там же; что нужно для перевода — `PRD/plans/launch.md`).
- Не убирать ресемпл в 48 кГц.
- Не менять подпись на ad-hoc как основную (потеряются TCC-права между сборками).
- Не заменять инлайн-`label:` у `MenuBarExtra` на отдельную вью-структуру.
- Не делать аллокации/локи на realtime-пути аудио.
- Не сводить в микс сырой микрофон и не писать очищенный во 2-ю дорожку: 2 и 3 — сырые, чтобы
  подавление эха можно было переделать по старым записям (#22).
- Не менять настройки WebRTC (шумодав, AEC, частоту) и версию библиотеки без перемера задержки
  обработки `webrtcDelay48k` (#22) — иначе микрофон в миксе уедет от собеседника.
- Не класть собранную WebRTC в git (`Vendor/` в `.gitignore`) — её собирает `build-webrtc.sh` из
  закреплённого исходника.
- Не делать мини-плеер overlay’ем (должен быть in-flow, см. инвариант #13) и не переводить плеер на `AVAudioPlayer` (#14).
- Не возвращать правый контрол строки списка к прямому `if/else` без общего фиксированного слота
  (`trailingSlot`) и не делать «⋯» лейблом меню вместо центрирующего overlay (`moreActionsMenu`) —
  иначе кольцо удаления снова сдвинет соседние бейджи и/или разъедется с «⋯» (features #8).
- Не снимать блокировку Play во время записи (#15) без явной причины.
- Не хранить состояние автозапуска у себя и не включать его существующим установкам при обновлении:
  правда — у macOS (`SMAppService.mainApp.status`), включать без спроса можно только новой установке, один
  раз, с выключателем на виду (features §20).
- Не показывать окно и не активировать приложение, когда его запустила macOS при входе
  (`LoginItem.launchedAtLogin`), — кроме случая, когда ждёт окно знакомства.
- Не менять системное имя (`AppPaths.bundleID`, `CFBundleIdentifier`): macOS привязывает к нему
  разрешения, настройки и автозапуск. Смена 2026-11-11 стоила переноса данных и повторной выдачи
  разрешений у каждого, кто уже пользовался.
- Не писать имя приложения строкой в окнах и меню — `AppInfo.name`; пути к папкам — только через
  `AppPaths`.
- Не ставить длинное тире «—» в текст, который видит человек (оба приложения: окна, меню, подсказки,
  статус, ошибки, диагностика): переписать фразу точкой, двоеточием, запятой или скобками, не «–» и не
  « - ». И не оставлять одно слово на последней строке: на Windows это делает CSS (`text-wrap: pretty`
  на `body`, `balance` на заголовках), на Маке проверить снимками (`--self-test-snapshots`) и
  починить на месте неразрывным пробелом `\u{00A0}` или другой фразой (решение 2026-11-30). В
  комментариях, логе и документации тире можно.
- Не приводить список выпусков к «каноническому» виду перед подписью или проверкой: подпись стоит над
  байтами как они есть (`ReleaseFeed`). Новые поля в список добавлять можно — старые копии их пропустят;
  менять смысл старых полей нельзя: розданные копии читают список своим кодом.
- Не подписывать список ключом, которого нет в розданных копиях, и не класть закрытый ключ в файл,
  в репозиторий или в аргументы команды: он живёт в связке ключей (`release-key.sh`), в команду идёт
  через окружение.
- Не выпускать сборку с подписью ad-hoc и не оставлять распакованную сборку выпуска на диске (features §24).
- Не ставить на сайт кнопку скачивания без класса `.computer-only` (раньше `.mac-only`) и не показывать телефону того, что ему
  не нужно: на телефоне вместо «Download» — `.phone-only` (письмо себе со ссылкой). Скриптов для этого
  не добавлять: CSS `(hover: none) and (pointer: coarse)` хватает.
- Не писать на сайте о Windows того, чего нет в `windows/` (инвариант 21): сейчас звонки — только Slack,
  имён и голосов внутри стороны нет, пауза/видео/эхо/откат — только Мак. Не писать «—» на сайте: ни
  в `Site/`, ни в сборке (проверка: `grep -rn -E '—|&mdash;' Site dist/www`).
- Не выпускать украшения (свечения, тени) за поле страницы: с отрицательным отступом элемент
  выталкивает страницу вбок на узких экранах, а размытие этого не прячет. Правил вёрстку —
  `swift Scripts/site-check.swift dist/www`.
- Не класть на сайт снимки с настоящими записями, именами и путями: картинки — только из
  `--self-test-site-shots`, на выдуманных записях. И не вносить выдуманные записи в приложение иначе
  как через удержание (`AppState.holdForSnapshot`): оно не даёт им попасть в `recordings.json`.
- Не писать на сайте факт, которого нет в `Site/site.json` или в коде: цена, сроки, адреса, список
  приложений подставляются сборщиком и сверяются с кодом. Не публиковать черновик (`--final`
  обязателен) и не добавлять на сайт счётчики, чужие шрифты и скрипты: в тексте о конфиденциальности
  сказано, что их нет.
- Не менять то, что приложение отправляет в сеть, не поправив текст о конфиденциальности: там обещано,
  что обращений три и что новое будет сначала написано на этой странице.
- Не удалять записи насовсем и не расширять «Delete old recordings» за свои записи (features §28): только
  Корзина / Recycle Bin (на Windows — только когда корзина настоящего тома файла его примет,
  `cleanup::checked`; диск не брать из текста пути (junction, `subst`); не открывать файл сквозь ссылку и
  не отправлять в корзину найденный по ссылке путь: только путь из списка, совпавший с путём от Windows
  (`folders::same_place`), без reparse point и с одним именем; не
  возвращать `FOF_WANTNUKEWARNING`: из фонового потока это вопрос каждый час или удаление насовсем), только записи из `recordings.json` /
  `.m4a` в папках записей с именем приложения (`folders::app_named`) и их `.txt`; имя новой записи на
  Windows — только через `folders::recording_name`, иначе очистка перестанет её узнавать; не трогать идущую, удержанную, расшифровываемую и ждущую в очереди.
  Не запускать очистку в пробном запуске (`SelfTest.isRunning`): он работает с настоящим списком.
- Не загружать модели при запуске «на всякий случай», не держать их, когда расшифровывать нечего, и не
  грузить модель имён рядом с моделями речи (#26). Меняешь, когда модели живут, — перемерь и сверь
  расшифровки на коротких звонках.
- Не включать имена других людей по умолчанию на Маке с памятью меньше 12 ГБ, пока это не проверено
  на таком Маке.
- Не включать ограничение пробного периода там, где купить негде: без `Store.productID` копия не
  продаётся и ничего не ограничивает; сборка из исходников не продаётся никогда.
- Не останавливать после пробного периода ничего, кроме начала новой записи: идущую запись не обрывать,
  записанное не прятать, расшифровку не выключать (решение 6 плана запуска).
- Не писать ключ в лог, в сводку диагностики и не показывать целиком; не спрашивать магазин повторно
  и не слать ему ничего, кроме номера товара и ключа.
- Не давать настоящему выпуску слушаться ручек `license…` (`Licensing.knobs`) и не менять значение, с
  которым считается печать записи (`License.salt`): у всех, кто купил, запись перестанет совпадать.
- Не менять адрес «Buy» (`Store.buyPage`) после первой раздачи; куда он ведёт — менять можно.
- Не менять адрес списка выпусков (`AppPaths.releaseList`) после первой раздачи: розданные копии
  спрашивают его, пока живы. Что стоит за адресом — менять можно.
- Не ставить обновление иначе как обменом папок и под присмотром помощника; не ставить при выходе и не
  ставить версию, подписанную не тем, кем подписана работающая копия (она потеряла бы разрешения).
- Не называть папку, где ждёт новая или прежняя версия, с `.app`: macOS зарегистрирует вторую копию
  приложения и может открыть её вместо установленной.
- Не открывать приложение (`open`) сразу после выхода его прежней копии без ожидания и повтора: macOS
  ещё долю секунды числит её запущенной и отказывает. 2026-11-11 так было откачено хорошее обновление
  (`open: exit 1` через 0,1 с после выхода старой версии; в следующих пяти прогонах помощник один раз
  ждал 211 мс). `UpdateHelper.open` и `Relaunch` — образец.
- Не выпускать открыто людям сборку без подписи Apple и проверки у Apple (решение 2026-11-11): `release.sh`
  без сертификата Developer ID отказывается, и обходить это не надо. Своим командам — только
  `--self-signed` (решение 2026-11-26) и всегда одним сертификатом «Recorder Dev».
- Не выкладывать сайт отдельно от `dist/site/` (`Scripts/publish.sh` делает их вместе): развёртывание
  Pages заменяет всё, и копии потеряли бы список выпусков. Не упаковывать раньше, чем
  отметка о проверке вложена в приложение.
- Не добавлять в подпись прав «на всякий случай» (события Apple, отключение проверки библиотек, JIT,
  `get-task-allow`): каждое — вопрос на проверке у Apple, а нужно приложению одно, на микрофон (#27).
- Не давать помощнику (`--finish-update`) параметров с именами других режимов запуска и не ставить его
  разбор после них в `Launch.main`: 2026-11-11 параметр `--version` у помощника сработал как «назови
  версию и выйди» — приложение заменилось, а открыть новую версию было некому.
- Не звать `NSApp.terminate` из задачи Swift (`Task`) — только через `RunLoop.main.perform`: у
  Скриншотера автоматическая установка так зависала на выходе.
- Не проверять подпись (`UpdateBundle.check`) на главном потоке: проверка может ждать систему.
- Не создавать папку `~/Library/Application Support/Typed Up` чем-либо, кроме самого приложения, на Маке,
  где ещё лежит старая «Recorder»: приложение переносит старую папку только на свободное место. Поэтому
  dev-утилиты до переноса читают старую папку (`AppPaths.support`), а `build-app.sh` не кладёт туда
  модель имён.
- Не класть в сводку файла диагностики (`Diagnostics.summary`) то, что принадлежит пользователю: имена
  записей, пути папок, имя владельца, названия устройств, тексты ошибок (в них бывают пути) — только
  состояния и счётчики. Файл уходит чужим людям (features §21).
- Не добавлять библиотеку или модель без её лицензии в окне Acknowledgements: библиотека из `Vendor/` —
  в её скрипте сборки, пакет SwiftPM — в `build-app.sh`, скачиваемая модель — файлом в
  `Resources/Licenses` (features §22).
- Не ждать, что работающее приложение увидит выданное разрешение на запись экрана, и не полагаться на
  «Quit & Reopen» от macOS: `CGPreflightScreenCaptureAccess` отвечает «нет» до перезапуска. Включено ли
  оно, знает только свежий процесс (`Permissions.screenRecordingSwitchedOn`), а вступает в силу — после
  `Relaunch` (features §18).
- Не возвращать запросы разрешений в `AppState.init`: системные окна — только по кнопке, с объяснением
  рядом (микрофон и системный звук — в окне знакомства, запись экрана — в окне выбора экрана; план 1.5,
  решение 2026-11-10). Проверка системного звука при запуске идёт только там, где ответ у macOS уже есть
  (в прошлый раз был отказ): вопроса она не приносит.
- Не убирать `NSAudioCaptureUsageDescription` из `Scripts/Info.plist`: без неё macOS не спрашивает, а tap
  молча даёт тишину (июнь, решение #12).
- Не мерить «спросила ли macOS» по времени создания tap: вопрос задерживает запуск (`AudioDeviceStart`).
  Мерить от создания tap до запуска его звука (`SystemAudioCheck.Result.waited`).
- Не закрывать и не перезапускать приложение, пока идёт звонок, — даже если запись не идёт. 2026-11-18
  так было записано 98 секунд звонка, запись которого владелец остановил сам: остановка вручную жила
  только в памяти. Теперь она переживает перезапуск (`StoppedCall`), но только 15 минут и только если
  звонок находится сразу; а звонок, который писался, после перезапуска пишется вторым файлом. Перед
  `pkill` проверять три вещи: нет записи (`lsof` — открытый `.m4a`), нет расшифровки
  (`--transcribe-worker`), нет звонка (`diag`: строка с `in=Y out=Y`).
- Не снимать и не обходить `userStoppedCurrentCall` и `StoppedCall` ради «чтобы запись не пропала»:
  записать то, что владелец записывать не хотел, хуже, чем пропустить звонок.
- Пробный запуск (`--self-test-…`) видит звонок, но сам его не пишет (`AppState.handleCallChange`). Он
  всё равно работает с настоящими папками и настоящим списком записей — не запускать его во время звонка.
- Не запускать программу приложения из терминала без `--self-test-…`: разрешения macOS тогда смотрит у
  терминала, микрофон читается как «не спрашивали», и приложение сочтёт, что оно на новом Маке (забудет
  ответ про системный звук). Обычный запуск — только через `open`.
- Не класть файлы в папку модели хаба (`~/Library/Application Support/Typed Up/models/…`): ломает загрузку
  без сети (#16).
- Не возвращать модели в `~/Documents` и не создавать WhisperKit / хаб без `downloadBase: ModelStore.base`:
  «Документы» — отдельное разрешение macOS, лишний системный запрос у нового человека (#16).
  Отметка модели имён поэтому скрытая (имя с точки) — скрытые файлы хаб-библиотека пропускает.
- Не возвращать модель имён в `.app` и не грузить её без отметки о проверке sha256: приложение и каждое
  обновление снова весили бы 2,3 ГБ (решение 2026-11-10); `NameModelSetup.installedURL` — единственный вход.
- Не запускать транскрипцию на пути записи / в realtime-потоках и не кормить ASR 48 кГц (#16).
- Не считать сторону одним человеком (микрофон ≠ один человек): дорожка даёт только сторону
  (комната / звонок), людей внутри стороны различает диаризация по голосу на дорожке этой стороны (#23).
- Не возвращать расшифровку трёхдорожечных записей на общий микс: Whisper на миксе терял собеседника
  (2026-11-04 13.00 — 4 фразы из 5), а голосовая модель не разводила стороны (#23).
- Не расшифровывать сырой микрофон (дорожку 2) как сторону «комната» — в нём эхо собеседника;
  только после `CallMixer`.
- Не вешать видео-захват на аудио-стрим `CallRecorder` (фильтр окна урежет звук митинга) — только 2-й стрим.
- Не паузить видео отдельно и не вести его по wall-clock — синхрон держится на тее-семплах (инвариант #20).
- Не выносить видео-аппенды с `timerQueue` и не создавать `DispatchSourceTimer` асинхронно (гонка/краш).
- Не возвращаться на системный `SCContentSharingPicker` — он показывался скрытно/ненадёжно (кнопка
  «ничего не делала»); используем свой `ScreenPickerView` (sheet со списком экранов/окон).
