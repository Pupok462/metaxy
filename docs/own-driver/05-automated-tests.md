# 05. Автоматические тесты и оракулы

## Уровни доказательств

Core tests проверяют алгоритмы; in-process host проверяет собранный plugin ABI;
native probe проверяет настоящий HAL. Эти уровни не заменяют друг друга.
Все тесты используют самостоятельно созданные синтетические сигналы и модели,
не GPL SmokeTest.c и не записи человека.

Оракул: генератор `frame(epoch, absoluteSample, channel)` с фиксированным seed
создаёт различимые конечные Float32. Отдельная простая reference-модель хранит
абсолютные интервалы и ожидаемую тишину, не повторяя ring modulo/atomic алгоритм
реализации. Проверять каждый кадр/канал, а не только RMS или слышимость синуса.
Для latency — impulse/PRBS cross-correlation и timestamps, для каналов — разные
маркеры L/R, для stale — неповторяющийся marker каждой epoch.

## Unit / host matrix

| Test ID | Сценарии и обязательный оракул | Requirements |
| --- | --- | --- |
| TU01 | Формат: channels=2, float32, 8 bytes/frame; ASBD exact match, 44.1/int16/mono native rejected без изменения состояния | F02, F04, F09, L06 |
| TU02 | Записать/прочитать random, impulse, ramps, ±0 и finite extremes. 2 канала различимы; exact bits для конечного native passthrough, включая signed zero если API не меняет его | F03 |
| TU03 | До write, input-only, дырки, после последнего write, last client stop, epoch reset: input полностью нулевой; canary не тронут | F05, L03, R08 |
| TU04 | Wrap, multiple wraps, interval overlap, ring boundary ±1, random split/merge; sizes 1,31,64,127,128,255,256,511,512,1024 и max±1; payload не стареет в новый generation | F05, F09, L05 |
| TU05 | 4 readers с разными блоками/задержками; каждый получает свой ожидаемый временной интервал, reader не влияет на других | F06, F07 |
| TU06 | Fake clock 0,1 tick, period границы, repeated queries, 8h/24h/30d, timebase ratios; монотонность, slope и seed oracle | L02, L04 |
| TU07 | Negative/fractional/NaN/Inf/слишком большой sample time, invalid flags, time jump, frame/byte overflow, huge request; безопасный ограниченный результат | L05, R08 |
| TU08 | 1000 client start/stop, start reader во время write, Stop одного из многих, Remove active, invalid/reused client generation; no stale/reset чужой epoch | L01, L03, F07 |
| TU09 | Все supported properties: Has/Size/Get/Settable/Set по всем допустимым scopes/elements, unknown selectors, short buffers и CF ownership | F01, F08, F10, L05 |
| TU10 | Factory UUID/interface/refcount, Initialize, список объектов, fixed topology Create/Destroy, host notify/config lifecycle и abort | F01, L06, D01 |
| TU11 | Конкурентные writer/readers/property/control reset/client removal с adversarial scheduling; TSan clean, expected silence только на доказанном отсутствующем interval | R01, R02, L01 |
| TU12 | RT allocation hooks и call-graph audit: 0 allocations/frees/locks/log/IO на каждом RT callback; no unbounded retry; atomics lock-free на target | R01, R02 |
| TU13 | Million operations после warmup и 1000 lifecycle cycles; bounded memory/counters, no wrap accounting bug, crash/deadlock timeout; deterministic seeds | R07, R08, L04 |
| TU14 | ASan+UBSan property/IO fuzz в isolated host: random IDs/sizes/formats/times/operation sequences, corpus cases + canary, reproduce seed | L05, R02 |
| TU15 | Package/build audit: реальные Mach-O/plist/symbols/deps, architectures, provenance и отсутствие app sources/runtime fixtures в payload | S01, D01, D02, D04 |
| TU16 | Ошибки producer/consumer startup, unsupported operations и rate sets оставляют объект рабочим; повторный valid write/read проходит | L05, L06, F07 |
| TU17 | Native process inventory: пустые списки допустимы; malformed/racing/failed queries и неизвестный scope закрывают доступ к synthetic QA | S02, S03 |
| TU18 | Опциональная metadata telemetry: фиксированная память, atomic slots и histogram, без PCM; idle-only enable/reset, CF ownership и RT hooks | R01, R02, R07, S02 |
| TA01 | App discovery/native UID/transport/channels, saved legacy/missing UID, both/none, no active-session switch | I01, I02, I03 |
| TA02 | App SharedLoopbackSafety unknown/other/reused PID и отсутствие source/session/provider leakage после смены selection | S03, I03 |
| TA03 | Combined package actual expanded payload: выбран правильный provider, исходники закрытого app отсутствуют; legacy notices не потеряны | D02, D04 |

TU05 не доказывает HAL mix двух outputs; это обязательно native N04. TU12 проверяет
test-instrumented build и дополняется статическим review release call graph:
instrumentation не должна исчезать вместе с тестируемой веткой.

## Stress / fuzz

- Core fuzz: не менее 1 000 000 seeded операций на regression run; сохранить seed,
  размер corpus, длительность, hash бинарника и все найденные минимальные cases.
- Host/property fuzz: не менее 100 000 валидируемых API-комбинаций, отдельно
  ASan/UBSan и TSan builds. Arbitrary invalid addresses не подсовывать ABI.
- Scheduler stress: writer/readers/remove/reset в пересекающихся интервалах,
  wrap одновременно с чтением; менять affinity/нагрузку в test host, не в coreaudiod.
- Никакого fuzz в production audio service. Процесс-тестер с timeout и отдельным
  address space; crashes — artifacts и FAIL, не «ожидаемый сбой».
- Для NaN/Inf PCM заранее выбрать политику: базово driver прозрачно передаёт биты,
  не выполняет DSP. Генератор таких данных работает только в изолированном host,
  не направлять их на реальные динамики/звонки. Time NaN/Inf всегда invalid.

## Интерфейс инструментов

Реализация от 2026-12-04: перечисленные build/test/package команды доступны
в `MetaxyNativeDriver/build.py`. NativeProbe реализует discovery, inspect и
базовый duplex; он не заменяет полную multi-client и call-матрицу [06](06-native-qa.md).
Текущие native результаты и точный проверенный artifact сохраняются в отдельном
TEST-REPORT; установленный bundle сам по себе не означает native приёмку.
Отчёт проверяется командой
`python3 MetaxyNativeDriver/tools/report.py validate "$RUN/TEST-REPORT.json"`.

Команды не устанавливают драйвер и не меняют системный маршрут.

```sh
python3 MetaxyNativeDriver/build.py build --configuration release --arch arm64 --output "$RUN/build"
python3 MetaxyNativeDriver/build.py test --suite core,host --output "$RUN/tests"
python3 MetaxyNativeDriver/build.py test --sanitizer address-undefined --output "$RUN/asan"
python3 MetaxyNativeDriver/build.py test --sanitizer thread --output "$RUN/tsan"
python3 MetaxyNativeDriver/build.py test --suite stress,fuzz --seed 20261204 --output "$RUN/stress"
python3 MetaxyNativeDriver/build.py package --profile development --output "$RUN/package"
```

`RUN` — отдельный пустой принадлежащий задаче каталог результатов. Скрипт не
переписывает существующий output без явного безопасного режима. `build.py test`
сам сообщает путь фактического bundle/hash; не подменяет его последней установленной
версией. Отсутствующий tool/suite даёт nonzero/NOT_RUN, а не пустой success.

NativeProbe — отдельный binary из output сборки:

```sh
NativeProbe discover --uid audio.between.virtual-microphone.native.v1 --json "$RUN/discovery.json"
NativeProbe inspect --uid audio.between.virtual-microphone.native.v1 --json "$RUN/properties.json"
NativeProbe loopback --uid audio.between.virtual-microphone.native.v1 --require-idle --authorize-synthetic --duration 60 --json "$RUN/loopback.json"
```

Последняя команда генерирует синтетический PCM в системный bus. Выполнять только
в безопасной тестовой среде с разрешённым native QA; при неизвестной занятости
останавливается, не переходит на default device и не продолжает «best effort».
Для управляемого multi-client теста — отдельный согласованный режим, явный список
test-client identities и повторная проверка consumers до первого write.

## Отчёт каждого прогона

Case ID, requirement IDs, status, expected/observed, duration, machine/toolchain,
source revision/dirty manifest, binary hash, seed, exit code, counters до/после и
артефакты. Не включать сырой PCM/данные звонков. Test runner возвращает nonzero
при FAIL; SKIP/BLOCKED не делает обязательный gate зелёным. Timeout всегда явный.
