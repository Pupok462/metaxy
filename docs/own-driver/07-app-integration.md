# 07. Интеграция с Metaxy и миграция

Ниже карта кода по состоянию на 2026-12-04. Перед правкой читать актуальные
файлы: в проекте работают другие чаты. Новый драйвер не требует менять перевод,
запись или consent model; интеграция должна проходить через узкую границу маршрута.

## Текущие точки расширения

| Файл относительно корня | Что проверить/изменить |
| --- | --- |
| `VoiceLabSource/Sources/VirtualMicrophone.swift` | Текущий `Between_UID` означает GPL-derived provider. Добавить отдельный native identity и provider descriptor, сохранив legacy. |
| `VoiceLabSource/Sources/AudioBackend.swift` | Device capabilities/discovery; native virtual transport + UID, 2 in/2 out. Не полагаться на blacklist слов в name для безопасности. |
| `VoiceLabSource/Sources/DeviceSettings.swift` | Явный provider choice только idle, понятный missing/unsupported/busy state и сохранение выбранного UID. Не сохранять AudioDeviceID между запусками. |
| `VoiceLabSource/Sources/Session.swift` и `CallRoutingDependencies.swift` | Зафиксировать выбранный device/owner на время session, revalidate перед write/recovery, запрет скрытой подмены и переключения посреди звонка. |
| `VoiceLabSource/Sources/MeetingDetection.swift` | Сохранить SharedLoopbackSafety, selected/other/unknown consumers и consent. Native provider не даёт эксклюзивности. |
| `VoiceLabSource/Sources/CloudAudio.swift` | AudioPlayback использует explicit output device и AVAudioEngine conversion; проверить actual bound UID, формат, stop/drain и silence. |
| `VoiceLabSource/Sources/BlackHoleRouteProbe.swift` | Legacy имя класса не означает требование BlackHole. Для native acceptance задавать exact UID и проверять его, исключить preferred fallback. |
| `VoiceLabSource/Sources/VirtualMicrophoneTests.swift`, `MeetingDetectionTests.swift`, `SelfTests.swift` | Discovery/selection/occupancy regression, восстановление маршрута, exact identity. |
| `scripts/package_installer.py`, `Makefile`, `.github/workflows/ci.yml` | Явный driver profile, standalone build и actual payload audit. Packager поддерживает `--driver-profile native` как explicit opt-in; `legacy` остаётся default. Проверять identity/source и фактический payload выбранного профиля. |
| `.gitignore`, `scripts/public_source.py`, release/docs | Узкие allowlists нового source tree; customer package не содержит закрытые app sources. Учитывать уже существующие чужие изменения. |

## Provider descriptor

Минимальная модель: стабильный provider ID (`between-native`, `between-legacy`,
`blackhole`), supported UID rule, display label, required transport/capabilities,
native format, installed version/health и metadata установки. В app сохраняется
provider ID + device UID; runtime AudioDeviceID каждый раз разрешается заново.

Распознавание native: точный UID из HAL-контракта, virtual transport, ожидаемые
input/output capabilities. Одинакового имени `Metaxy` недостаточно. Устройства,
которые копируют UID, не становятся криптографически доверенными: integrity
проверяется пакетом/установкой; UI не обещает secure attestation по одной строке.

## Политика выбора и перехода

| Состояние | Поведение |
| --- | --- |
| Пользователь уже сохранил legacy UID | Оставить его. Показать доступный native как idle option; никаких silent migrations. |
| Сохранён native UID, но driver отсутствует | Missing route с действием установить/выбрать в idle; не fallback на legacy/default mic. |
| Оба установлены | Различать в settings `Metaxy — собственный драйвер` и `Metaxy — прежний драйвер`; идентичность по UID, не по labels. |
| Новая установка, native ещё не прошёл gates | Native остаётся explicit opt-in/test profile; действующий default не менять. |
| Новая установка, native полностью принят | Предпочтение native только по явной release policy, без изменения старых сохранённых маршрутов. |
| Active call / outgoing / recording lifecycle | Provider switch недоступен; попытка через shortcut/state API тоже отвергается, а не только скрыта в UI. |
| Устройство исчезло/restarted | Остановить опасную отправку, revalidate точный UID + selected session/consumers; повторный consent по текущей policy. |
| Other или unknown input consumer | Существующая SharedLoopbackSafety применяется полностью; driver не обходной путь. |

После idle смены снять старый graph/observer resources, построить новый на точном
UID, проверить реальный route и применить его атомарно как новое session state.
При ошибке показать её и остаться idle; не возвращаться молча на другой микрофон.
Входящий capture/headphone playback не перенаправлять в virtual output.

## Тесты интеграции

TA01: fake Device arrays native/legacy/both/none/name collision/wrong transport/
wrong channels, saved old UID, missing UID. Проверять отсутствие auto fallback и
детерминированный выбор. Descriptor tests независимы от OS enumeration order.

TA02: selected consumer, unknown PID, другой bundle, PID reuse/new launch date,
два звонка, browser helper process, disappearance, recovery. Проверить route
revalidation и сохранение consent/session ownership, не только presentation.

Native integration: сначала permission-free read-only discovery, затем exact UID
PCM marker на idle тестовом стенде. Проверить app outputNode реальным device,
а не только значение settings. Тестовый input IOProc выключает output stream usage;
иначе он может вмешаться в mix. Физический микрофон тестом не открывать.

После app changes обязательны `make verify`, `make build`, `make test` на финальном
согласованном snapshot. UI-изменения settings проверить нативно; не перерабатывать
замороженный интерфейс. Реальный звонок и installed app activation — отдельные
проверки, сборка `.app` их не заменяет.

## Условия удаления legacy

Независимость нового bundle не требует стирать историю или прежний GPL-каталог.
Удаление legacy из поставки — отдельный проверяемый diff после native gates,
обновления package/source allowlists/notices и подтверждённой migration policy.
Никогда автоматически не удалять BlackHole или legacy driver с машины пользователя:
они могут использоваться другими программами. Пока package содержит GPL binary,
сохранять соответствующие license/source obligations и не маркировать весь пакет
как свободный от GPL-компонентов.
