# 10. Приёмка, traceability и формат результата

## Уровни готовности

| Уровень | Что обязано быть доказано |
| --- | --- |
| SPECIFIED | Этот комплект требований и тестов подготовлен. Рабочего нового driver из этого не следует. |
| LOCAL_IMPLEMENTED | Независимые исходники, standalone bundle, core+host+fuzz+sanitizer suites, build/package audit, воспроизводимость из manifest. Native checks могут оставаться непроверенными. |
| NATIVE_VALIDATED | Все обязательные N01–N09 на заявленных OS/arch: реальная регистрация/PCM/time/clients/recovery/performance/8h soak. Local gates тоже зелёные для того же source set. |
| APP_VALIDATED | Native + TA01–TA03, app verify/build/test, selected-call safety, N10–N11 и реальные Zoom/Meet/Teams calls на заявленной матрице. |
| RELEASE_READY | Предыдущие уровни + N12, clean-Mac production install, signing/notary, provenance/license decision, final payload/hash audit, rollback и cleanup. Публикация отдельно. |

Если часть требований обязательного уровня не пройдена, писать самый высокий
полностью доказанный уровень и недостающие gates. «Ready, except real testing»
не является уровнем. `RELEASE_READY` не означает «уже опубликовано/установлено».

## Gates

| Gate | Минимальное evidence / критерий |
| --- | --- |
| G0 Scope/provenance | P0 decisions, PROVENANCE.md для каждого input, новый UID/factory, нет GPL imports; нет изменения требований без решения |
| G1 Algorithm/ABI | TU01–TU10/TU16/TU17 PASS на actual bundle, exact PCM/zero/timestamp/client/property oracles |
| G2 RT/concurrency | TU11–TU14/TU18 PASS, memory ownership proof, ASan/UBSan/TSan clean, 0 RT allocations/blocking и bounded retries |
| G3 Build/package | TU15/TA03, standalone export rebuild, machine-readable manifest + actual expanded package audit, dependencies/architectures correct |
| G4 Native correctness | N01–N07/N09 PASS, native exact UID/version, 8h soak, no stale и client interference |
| G5 Performance | N03/N08, R03/R05/R06/R07 thresholds и честный legacy comparison, raw synthetic metrics summaries |
| G6 App/calls | TA01/TA02, app verify/build/test, N10/N11, actual route + consumer policy evidence |
| G7 Production lifecycle | N12, signed/notarized final package, quarantined clean install, tested rollback/uninstall, exact artifact hashes |
| G8 Handoff/cleanup | RESULT + machine report + source/package manifests, retained artifacts, no owned running tasks/temp debris, cleanup ledger |

G0–G3 + локальная часть G8 нужны для LOCAL_IMPLEMENTED. G4/G5 нужны для
NATIVE_VALIDATED, G6 для APP_VALIDATED, G7 и полный G8 для RELEASE_READY.
Не объединять sanitizer/fake-host metrics с release native thresholds.

## Coverage требований

Автоматическая matrix в [05](05-automated-tests.md) и native matrix в
[06](06-native-qa.md) — основная traceability. Дополнительно:

| Requirement group | Доказательства |
| --- | --- |
| F01–F12 | TU01–TU05/TU09/TU10/TU15, N01–N05, source/dependency/physical-device access review для F11/F12 |
| L01–L06 | TU06–TU11/TU13/TU14/TU16, N03/N06/N07 |
| R01–R08 | TU03/TU04/TU11–TU14, N03/N06/N08/N09 |
| S01 | PROVENANCE + import/license/dependency review + TU15, не один grep |
| S02 | fixtures/report source audit, N10 consent/evidence sanitation |
| S03 | TA02, N10/N11, отсутствие обещаний per-call privacy |
| I01–I03 | TA01/TA02, N10/N11/N12, actual app graph UID |
| D01–D05 | TU15/TA03, standalone rebuild, N01/N12, G7/G8 и cleanup ledger |

Исполнитель заполняет **каждый** requirement ID отдельным статусом/ссылкой в
финальном TEST-REPORT, а не только строку «всё покрыто». Изменение кода требует
проверки затронутых IDs; clock/RT изменения требуют повторного native soak.

## Статусы cases

`PASS` — выполнен против указанного artifact и ожидаемый результат совпал.
`FAIL` — выполнен, есть расхождение/crash/timeout. `NOT_RUN` — не выполнялся.
`BLOCKED` — конкретное препятствие/необходимое разрешение. `SKIP` — case
неприменим к **заявленному** профилю с объяснением. Не использовать SKIP для
обязательного, но неудобного теста; G-gate не PASS, пока обязательные cases открыты.

## Формат TEST-REPORT.json

Минимальная схема задаётся ниже; исполнитель создаёт валидируемую JSON Schema и
report validator в своих tools, без dependency runtime в driver. Значения status
в этом примере намеренно NOT_RUN: это не отчёт о существующем драйвере.

```json
{
  "schemaVersion": 1,
  "runId": "native-driver-final-YYYYMMDD-HHMMSS",
  "readiness": "SPECIFIED",
  "source": {"revision": null, "manifest": "SourceManifest.json", "sha256": "<actual>"},
  "environment": {"macOS": "<actual>", "build": "<actual>", "arch": "arm64", "sdk": "<actual>", "clang": "<actual>"},
  "artifacts": [{"path": "BetweenNative.driver", "sha256": "<actual>", "profile": "development"}],
  "cases": [{
    "id": "TU03",
    "requirements": ["F05", "L03", "R08"],
    "status": "NOT_RUN",
    "command": null,
    "exitCode": null,
    "expected": "zero before write and after epoch reset",
    "observed": null,
    "durationSeconds": 0,
    "artifactSha256": null,
    "seed": null,
    "evidence": [],
    "blocker": "not executed yet"
  }],
  "requirements": [{"id": "F05", "status": "NOT_RUN", "caseIds": ["TU03", "N02"]}],
  "gates": [{"id": "G1", "status": "NOT_RUN", "caseIds": ["TU03"]}],
  "cleanup": {"ledger": "CLEANUP.md", "status": "NOT_RUN"}
}
```

Validator: обязательные IDs присутствуют ровно один раз; ID/evidence paths
существуют и относительны report root; path traversal/secret paths не допускаются;
PASS имеет command/expected/observed/artifact hash/evidence; gate PASS нельзя
получить при FAIL/NOT_RUN/BLOCKED обязательных cases. Report не зависит от наличия
интернета. Конкретные измерения latency/CPU/xrun сохраняются отдельным metrics JSON
с unit/window/percentile/sample count, а не свободным словом «быстро».

Для directory artifact `.driver` SHA-256 означает digest канонического tree
manifest: отсортированные относительные пути, file size и SHA-256 файлов, с
явно описанным форматом сериализации и учётом symlinks/permissions. Отдельно
сохранять hash executable. Для `.pkg` — обычный SHA-256 файла. Не писать
«hash bundle» без определения, которое позволяет пересчитать его независимо.

## RESULT.md для владельца

1. Достигнутый уровень готовности и конкретный результат.
2. Что реализовано и что входит в final bundle/package, версии/UID/hash.
3. Что и где проверено, главные метрики и failed/not-run gates.
4. Что требуется дальше: точная системная операция/доступ/подпись, если нужно.
5. Путь исходников, manifest, отчёты, артефакты и cleanup ledger.

Финальные артефакты неизменны после приёмки; изменение bundle требует нового hash
и соответствующего повторного теста. Отчёт сохраняется вне переписки. Никогда не
подписывать RESULT утверждением «нативно работает», если проверялся только fake host.
