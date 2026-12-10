# 12. Уборка после разработки и чистая передача

Запрос пользователя: после разработки должен остаться чистый настоящий драйвер,
а не россыпь прототипов и мусора. Уборка входит в done. Она не означает удаление
неудобных тестов, evidence, исходников, лицензий или чужих рабочих результатов.

## Сразу в начале

Снять baseline Git status и список/назначение уже существующих файлов в тех
каталогах, которые предстоит менять. Все новые временные файлы класть под один
task-owned scratch root, конечные результаты — в отдельно обозначенный artifact
root. Не разбрасывать тестовые `.driver` по `/Library`, Downloads и рабочему столу.
Сохранять ledger созданных файлов и запущенных процессов: path/PID, назначение,
создан в этой задаче, keep/delete, причина и состояние после cleanup.

## Что остаётся

- Одна каноническая реализация `MetaxyNativeDriver/`, её build/test tools,
  требуемые resources, provenance, compatibility manifest и usage documentation.
- Узкие принятые изменения app/package integration и регрессионные тесты.
- Финальный tested bundle, package, checksums, source manifest, TEST-REPORT,
  RESULT, необходимые synthetic metrics/traces и cleanup ledger в одном
  обозначенном каталоге результатов. Binaries/reports не коммитить в source tree.
- Документы этого пакета, актуализированные по фактическому API/командам/решениям.
  Обязательные not-run gates не вычёркивать из них ради зелёного статуса.

## Что убрать после просмотра содержимого

- Собственные intermediate/debug/sanitizer builds, распакованные duplicate packages,
  temporary source exports и экспериментальные implementation copies, если
  необходимые доказательства уже сохранены и проверены.
- Сгенерированные fixtures/длинные raw traces/dumps, не нужные для воспроизведения
  failure. Перед удалением понять содержание, сохранить минимальный regression case.
- Собственные cache, temporary servers/test clients и процессы soak после фиксации
  результата. Завершать по сохранённому конкретному PID/identity, не `killall`.
- Временные test settings/default changes вернуть к snapshot, если их изменение
  было разрешено; не перезаписывать настройки, которые пользователь уже изменил.

Не использовать `git clean`, `git reset --hard`, broad `rm -rf`, удаление всего
`.runs`, `output`, `dist` или чужих worktrees. Непонятный файл исследовать через
содержимое/mtime/создавшую команду, не считать ничейным. Согласованный destructive
cleanup пользовательских данных требует действующих правил подтверждения.

## Legacy и установленный driver

Текущий `MetaxyDriver/` и установленный BlackHole не относятся к временному
мусору этой разработки. Удаление legacy из source/package — отдельная migration
операция с gates из app integration. Не удалять его source/notices, пока package
или users продолжают его использовать. Независимость native доказывается его
inputs/provenance, а не стиранием следов старого драйвера.

Установленный тестовый native bundle удаляется/откатывается только разрешённой
системной процедурой; не стирать его из-под работающего audio host. Если его
оставили на стенде, это записанное installed state, а не «всё чисто». Если для
системного teardown требуется подтверждение, подготовить точное действие и честно
оставить cleanup gate открытым; не ломать пользовательскую сессию ради отчёта.

## Финальная проверка чистоты

1. Прочитать actual diff и Git status относительно baseline. Перечислить собственные
   изменения, новые файлы и уже существовавшие чужие dirty paths. Не обещать
   «git status пуст», если checkout был dirty до задачи.
2. Проверить allowlist: никакие binaries/cache/keys/audio/logs не unignored или
   staged. Добавлять новые source paths узко; не включать каталог build целиком.
3. Из canonical sources собрать в свежий scratch standalone bundle, проверить
   manifest и tests; сравнить финальный report с его binary hash. Сохранить final
   artifact, удалить уже ненужный scratch после проверки содержимого.
4. `make verify`, `make build`, `make test` для app diff. При чисто driver изменениях
   всё равно выполнить обязательные project checks перед integration handoff либо
   назвать конкретный блокирующий фактор без приписывания чужих failures себе.
5. Проверить отсутствие принадлежащих задаче живых probes/soak/server processes,
   не завершать существующий Metaxy/звонки. Native defaults/device inventory
   сравнить, если системные тесты проводились.
6. Заполнить `CLEANUP.md`: kept paths, inspected+deleted paths/содержание, stopped
   process identities, installed state, untouched prior paths и leftovers с причиной.
7. Финальный RESULT с абсолютными путями для владельца и относительными paths
   внутри экспортируемых документов. Все готовые артефакты существуют; ссылки
   не ведут в уже удалённый scratch.

«Чистый драйвер» означает один поддерживаемый оригинальный code path и проверяемую
поставку. Минимальный production payload — не повод удалять test suites из репозитория.
