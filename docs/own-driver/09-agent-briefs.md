# 09. Готовые задания исполнителям

Эти brief можно выдать одному агенту последовательно. Разделение ролей не
разрешает автоматически создавать агентов или новые чаты: действуют инструкции
host и поручение пользователя. Основной исполнитель отвечает за целый результат.

## Полное поручение ведущему исполнителю

> Создай независимый собственный macOS виртуальный микрофон Metaxy по пакету
> `docs/own-driver/README.md`. Пройди все документы и P0–P6, реализуй настоящий
> standalone HAL AudioServerPlugIn в `MetaxyNativeDriver/`, unit/host/native tools,
> упаковку, безопасную app-интеграцию и проверяемую передачу результата. Работай
> до завершения доступной разработки и тестов; не заканчивай только планом.
>
> Ты не один в checkout: сначала сними baseline и проверь чужие изменения, не
> откатывай их. Новый driver tree принадлежит тебе; общие Swift/build/docs файлы
> меняй узко с учётом текущего состояния. Изолированные сборки и артефакты держи
> вне отслеживаемых исходников. Не запускай установленное приложение и не обрывай
> пользовательский audio session ради теста.
>
> Это новый код, не форк BlackHole. Не копируй `MetaxyDriver/upstream/BlackHole.c`,
> `MetaxyDriver/SmokeTest.c` или другую GPL-реализацию. Не используй переименование
> как доказательство независимости. Заполни provenance, memory-model proof и
> TIMING.md. Правильные часы/тишина/multiclient важнее слышимого синуса.
>
> Проведи реальные core/ABI/fuzz/sanitizer проверки и все доступные native cases;
> системные install/restart, публикация, notarization и расходы проходят действующие
> правила подтверждения. При необходимости сначала подготовь точный пакет/hash/
> действие/rollback, затем запроси требуемое подтверждение. Не останавливай другую
> независимую работу из-за одного недоступного gate. NOT_RUN не объявляй PASS.
>
> Старый UID не занимай, пользователя молча не мигрируй, свой driver не объявляй
> приватным для одного звонка. После разработки повторно собери финальные inputs,
> сохрани RESULT, manifests, checksums, финальный bundle/package и отчёты. Удали
> только принадлежащие задаче временные файлы/процессы по cleanup-документу.
> Передай точный статус LOCAL_IMPLEMENTED/NATIVE_VALIDATED/APP_VALIDATED/
> RELEASE_READY с оставшимися действиями. Маркер чата (+) только если действительно
> нет незавершённых поручений или ожидаемых разрешений.

## B1 — ядро clock/transport

Контекст: README, requirements, architecture, P0 TIMING.md, TU01–TU08/TU11–TU13.
Ownership: Clock/Transport/Format/Diagnostics headers, Clock/Transport source,
core tests и concurrency ADR. Остальные модули не переписывать. Не один в коде;
учитывай интерфейсы HAL-исполнителя и не отменяй его изменения.

Вход: fixed 48k stereo float32, новый native UID, согласованная timing модель.
Выход: clock oracle, bounded timestamp ring, proof payload ownership, отсутствие
stale и data races, sanitizer evidence и source hashes. Межмодульный API согласуй
перед кодом; не добавляй locks в RT. Не называй core тест native acceptance.

## B2 — HAL ABI и properties

Контекст: HAL contract, current SDK headers, architecture, P2.
Ownership: PluginFactory/Properties/ClientRegistry, Identity, Info.plist,
host harness/property tests. Не один в коде; сохрани core API и чужие изменения.

Вход: identities, supported format и object table. Выход: loadable bundle,
exhaustive property tests/negative sizes, CF ownership, lifecycle state machine и
полный actual HAL-CONTRACT.md. Проверяй compiled binary через factory, не mock
класс вместо него. Никакого исходника BlackHole в основе.

## B3 — независимый QA/tooling

Контекст: requirements, automated tests, native QA, acceptance.
Ownership: независимо написанные probes, stress/fuzz harnesses, evidence reports.
Production исправления согласовывать с владельцем. Не один в коде; не меняй
чужую реализацию ради облегчения теста.

Выход: TU/N matrix с exact expected/observed, test commands, seeds, sanitizer
results, release timing/CPU/memory/soak metrics, explicit UID traces. Не ослабляй
оракулы после неудачи. Не принимай silence вместо сигнала за корректный loopback.
Занятый/unknown bus не трогать синтетическим marker. Исключить физический mic и
raw audio из evidence. Недоступные machines/permissions честно фиксировать.

## B4 — app/package integration

Контекст: integration/build-release, текущие owning Swift/scripts files.
Ownership: только согласованные VirtualMicrophone/DeviceSettings/routing tests,
driver profile packager/Makefile/allowlist/docs. Не один в checkout; прочитать
актуальный код перед каждой правкой и сохранить параллельные изменения.

Выход: exact provider choice в idle, сохранённый legacy UID, no fallback,
SharedLoopbackSafety unchanged semantically, отдельный native package profile,
expanded payload audit и app make verify/build/test. Native default не включать
до gates. Не снимать GPL notices с реально поставляемого legacy.

## B5 — финальная проверка

Read-only review до вердикта; не менять реализацию одновременно с её проверкой.
Проверить source manifests, independently rebuild, rerun выбранные negative tests
и реальные probes против exact final binary, а не только пересказать RESULT.
При делегации этот review делать после завершения исполнителей.

Вопросы: есть ли payload data race; можно ли услышать предыдущую epoch; readers
конкурируют за cursor; output повторно смешан; clock зависит от количества queries;
native probe подменён legacy UID; после fix отчёт от старого hash; unsupported
properties притворяются рабочими; cleanup удалил чужие files или provenance.

Выход: PASS/FAIL по каждому gate с собственными observations и blocker list.
Только фактически проверенный результат получает заявленный уровень готовности.
