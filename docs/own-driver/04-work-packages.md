# 04. План реализации и границы владения

Один исполнитель может пройти всё последовательно. Таблица позволяет делить
работу при отдельном разрешении на агентов; сама по себе не требует делегации.
Перед каждой фазой проверить фактический baseline, не перетирать чужие изменения.
Не давать календарную оценку до P0: главный риск — корректность clock/RT и native QA.

```mermaid
flowchart LR
  P0["P0: контракты и timing spike"] --> P1["P1: core + детерминированные тесты"]
  P0 --> P2["P2: HAL properties + host harness"]
  P1 --> P3["P3: RT integration + stress"]
  P2 --> P3
  P3 --> P4["P4: native QA"]
  P3 --> P5["P5: app + packaging"]
  P4 --> P6["P6: финальная приёмка и уборка"]
  P5 --> P6
```

## P0. Основа, независимость и вертикальный срез

Владелец: ведущий исполнитель. Пути: новый `MetaxyNativeDriver/README.md`,
`PROVENANCE.md`, `compatibility.json`, build skeleton, документы контрактов и
минимальный harness в собственном каталоге реализации.

1. Зафиксировать исходный Git status, hashes затрагиваемых файлов, SDK/Clang/macOS/
   architecture и активные audio/app processes без секретов и содержимого звонков.
2. Прочитать системные headers и официальную документацию. Создать provenance
   ledger до импорта стороннего кода. Не открывать BlackHole C/его tests как шаблон.
3. Подтвердить IDs из HAL-контракта, объекты, fixed 48k ASBD и допустимые scopes.
   Составить таблицу свойств plugin vs HAL-derived.
4. Собрать минимальный bundle, загрузить его factory через независимый fake host,
   получить устройство и streams, Start/Stop, zero timestamp, WriteMix/ReadInput.
5. Создать `TIMING.md`: модель sample mapping, L, ring capacity, timestamp period,
   max frames, seed policy, конкурентные вызовы и memory ownership. До native
   доступа timing-гипотеза явно `UNCONFIRMED`; подтвердить в P4.
6. Подготовить standalone build и команды без установки. Проверить exported
   symbols, plist, архитектуру, отсутствие linkage на Metaxy/сторонние runtime.

Done: минимальный host test действительно вызывает новый бинарник, а не только
самостоятельный core; provenance заполнен; решения P0 перечислены с основаниями;
можно воспроизвести результат из исходников. Возможные native blockers записаны.

## P1. Clock и transport core

Владелец core. Только `include/BetweenNative/{Clock,Transport,Format,Diagnostics}.h`,
`src/{Clock,Transport}.cpp`, `tests/core/`, относящиеся к ним ADR. Не менять app,
factory/property tables или упаковку без координации.

- Реализовать clock oracle, anchor/timebase, stable period/seed и overflow checks.
- Timestamp-indexed ring с защитой epoch/generation, независимыми readers и
  безопасной публикацией payload. Не заменять доказательство TSan одним словом
  «atomic». Исключить read cursor, который один consumer сдвигает для остальных.
- Silence на дырках, перед первом write и после инвалидирования; wrap на любых
  размерах операций, частичные пересечения, поздний reader, future/late timestamps.
- Ограниченные counters и контроль памяти, нулевая аллокация в RT methods.
- TU01–TU08, TU11–TU13 из плана тестов.

Done: deterministic/reference-model comparison и sanitizer suites проходят;
документирована concurrency proof и максимальная стоимость операции; P1 не зависит
от реальной установки или от тестов текущего GPL-драйвера.

## P2. HAL object model и lifecycle

Владелец HAL. Пути `Identity.h`, `src/{PluginFactory,Properties,ClientRegistry}.cpp`,
`resources/Info.plist.in`, `tests/hal/`, `tools/HostHarness/`.

- Реализовать полный interface, lifetime, object ownership и property table.
- Проверить scopes/elements/sizes/errors/CF ownership, unknown UUIDs и objects.
- Разделить registered/started clients, корректно обработать removal/death.
- Host configuration callbacks/notifications, вне RT; fixed-format поведение.
- Синтетический host загружает bundle, запоминает callbacks, проверяет notify и
  обращается ко всем опубликованным объектам. ABI-несовпадение — fail сборки.
- TU09–TU10, TU14–TU16 и тесты client lifecycle.

Done: fake host проходит exhaustive supported-property matrix + negative/fuzz
tests; состояние после ошибок неизменно; нет CF leaks/счётчиков < 0.

## P3. Сквозной RT-путь и developer tooling

Владелец driver integration. Пути `src/DriverIO.cpp`, согласованные core/HAL
интерфейсы, `tests/stress/`, `tests/fuzz/`, `tools/NativeProbe/`, build targets.

- Подключить ReadInput/WriteMix к core, корректные sample times и stream IDs.
- Проверить конкурентность control/RT, lifetime при удалении клиента, counters.
- Написать отдельный native probe с explicit UID и защитой idle/other-consumers.
  Default — read-only discovery; генерация PCM только через отдельный флаг и
  подтверждённый безопасный маршрут. Нет fallback на устройство с похожим именем.
- Реализовать commands/interface из тест-плана, JSON-отчёты с PASS/FAIL/SKIP.
- 1000 start/stop/client churn, replay-guard, clock discontinuity, long fake soak,
  performance profile release build, bounded-memory evidence.

Done: один воспроизводимый command прогоняет локальные suites на фактическом
bundle. ASan/UBSan/TSan выполняются отдельными процессами, 0 unresolved findings.
Нет заявления о native/звонках до P4.

## P4. Системная валидация

Владелец QA. Тестовые tools/reports; production-код исправляет его владелец.
Сначала подготовить reviewable пакет/план установки. Применить правила разрешений
для системных изменений и остановки процессов. Не трогать текущий звонок.

- Выполнить N01–N12; exact UID, hardware/OS/app versions, baseline и hashes.
- Подтвердить TIMING.md реальной HAL-трассой; пересмотреть L/safety offset при
  расхождении, повторить core и latency tests после изменения.
- Выполнить 60 минут performance и 8 часов native soak. Это разные прогоны.
- Проверить четырёх consumers/двух producers, consumer without output stream,
  client crash, sleep/wake, restart, coexistence и calls matrix.

Done: доказательства каждого native requirement. Нет доступа/разрешения/машины —
BLOCKED/NOT_RUN с конкретным условием продолжения; все локальные задачи закончены.
Долгий soak агент проверяет в текущей задаче, без самовольной фоновой автоматизации.

## P5. Приложение и установщик

Владелец app/package integration. Только согласованный diff по файлам из
[интеграции](07-app-integration.md), standalone build/package и allowlists.
Может готовиться после P3, но новая реализация не становится default до P4.

- Adapter capabilities, explicit native provider, сохранение legacy selection,
  отсутствие fallback и provider switch в active session.
- App unit tests всех комбинаций устройств/занятости; UI только нужных settings,
  без переработки замороженного интерфейса.
- Package profile native vs legacy явный, source/licensing metadata корректны,
  uninstall path безопасен, compatibility manifest проверяется.
- `make verify`, `make build`, `make test` на согласованном snapshot приложения.
  Не запускать/restart установленный Metaxy ради проверки сборки.

Done: native feature доступна через explicit idle selection; release default
зависит от gates. Дистрибутив проверен по фактическому payload, а не названию файла.

## P6. Review, регрессии и чистая передача

Владелец ведущий + отдельная проверка, если она разрешена. Прочитать actual diff,
проверить свежую standalone сборку из финального source manifest и gates. Любое
исправление после soak проверять повторно в затронутом сценарии; изменение RT/clock
инвалидирует прежние timing/soak результаты.

Сохранить RESULT, evidence manifest, итоговые binaries/packages/checksums,
source manifest, known blockers. Выполнить [уборку](12-cleanup-and-handoff.md).
Публичный release только после всех production gates и отдельного разрешения.

## Риски и критерии остановки конкретного решения

| Риск | Действие |
| --- | --- |
| Приемлемый звук, но TSan/data race | исправить memory model; не маскировать suppression без доказательства |
| Часть callbacks нулевая из-за порядка HAL | исследовать timing, bounded L, honest latency; не прикручивать sleep/spin |
| Драйвер исчезает в call app | сверить HAL-derived properties, stream formats и native trace |
| Нужен native 44.1 kHz | отдельный ADR с client evidence и clock/config tests, не fake support |
| Системные тесты недоступны | завершить локальную работу/пакет и назвать точный blocker; не ставить RELEASE_READY |
| Чужой diff в shared Swift | перечитать текущий файл, согласовать владение/изолировать snapshot; не revert |
