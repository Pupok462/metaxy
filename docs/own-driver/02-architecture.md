# 02. Архитектура и модель времени

## Стек и модули

Выбран native Core Audio HAL AudioServerPlugIn (`.driver` CFPlugIn bundle).
Apple рекомендует этот путь для виртуального устройства; AudioDriverKit здесь
не нужен: [официальное пояснение](https://developer.apple.com/documentation/audiodriverkit/creating-an-audio-device-driver).
Нет kext, dext, helper server, IPC с Metaxy или изменения системной защиты.

Базовый стек: C++20 с C ABI для AudioServerPlugInDriverInterface, Apple Clang,
CoreAudio/CoreFoundation/mach. Без внешних runtime-зависимостей, исключений и RTTI
в RT пути. Swift допустим только для отдельной app-интеграции, не внутри driver.

Планируемое дерево (это будущие пути, не утверждение о существующих файлах):

```text
MetaxyNativeDriver/
  include/BetweenNative/{Identity,Format,Clock,Transport,Diagnostics}.h
  src/{PluginFactory,Properties,ClientRegistry,Clock,Transport,DriverIO}.cpp
  resources/{Info.plist.in,Metaxy.icns}
  tests/{core,hal,stress,fuzz}/
  tools/{HostHarness,NativeProbe}/
  packaging/{component.plist,Distribution.xml.in,uninstall.py}
  build.py
  README.md
  PROVENANCE.md
  compatibility.json
```

Driver не зависит от приложения; тесты не входят в install bundle. Factory,
property/control plane и RT plane разделены. Общее ядро clock/transport без
CoreAudio объектов тестируется fake clock и deterministic scheduler.

```mermaid
flowchart LR
  A[Metaxy AudioPlayback] -->|явный output UID| H[HAL mixer / conversion]
  H -->|WriteMix native PCM| W[Driver RT transport]
  C[Host clock / epoch] --> W
  W -->|ReadInput native PCM| R[HAL input fanout]
  R --> Z[Выбранный звонок]
  R --> X[Другой системный reader]
  P[Properties / ClientRegistry] -->|immutable snapshots| W
```

Последняя ветка реальна: публичный виртуальный микрофон сам по себе не является
приватным каналом между Metaxy и Zoom. Ограничения выбора звонка остаются в app.

## Control plane и RT plane

Control plane владеет таблицей клиентов, постоянными CF-объектами, notifications,
валидацией configuration changes. Блокировки допускаются только там, где SDK
разрешает, и никогда не захватываются RT callback. Составить карту потоков всех
callback и обосновать публикацию состояния между ними.

RT plane читает согласованный snapshot epoch/clock/format и заранее выделенный
transport. Не хранит невалидируемые указатели на mutable client structures.
Удаление клиента не освобождает память, которую callback ещё может использовать.
Выбранная lifetime-схема (например, fixed slots с generation и quiescence вне RT)
описана до начала конкурентных тестов. Проверить lock-free свойства выбранных
атомиков на arm64; не предполагать, что произвольный atomic struct lock-free.

## Clock: контракт до алгоритма

Один shared clock для input/output, sample time в frames, host time в mach ticks.
`mach_timebase_info` вычисляется до I/O. Нельзя считать ticks наносекундами.

В epoch E сохранить anchor host H0, anchor sample S0 и частоту R = 48000.
Математический оракул: `sample(H) = S0 + (H-H0) * ticksToSeconds * R`.
Возвращаемый zero timestamp лежит на сетке заявленного timestamp period:
`S = S0 + floor(elapsedFrames / period) * period`; H соответствует тому же S.
Реализация должна контролировать переполнение и погрешность длительного хода.
Одинаковый H даёт одинаковый результат независимо от количества запросов.

Period и reported latency не одно и то же. Не прибавлять ring capacity к времени,
не двигать clock на один callback при каждом вызове, не иметь отдельных таймеров
для чтения и записи. После reset новая seed сообщает HAL о discontinuity.
Sleep/wake с непрерывными mach часами и сброс host процесса — разные сценарии:
тестировать оба, а не увеличивать seed на каждый StartIO.

## Передача кадров и задержка

Индексировать по абсолютному sample time из `inIOCycleInfo`, а не по порядку
вызовов или глобальному read cursor. Для WriteMix использовать output time,
для ReadInput — input time, с проверкой flags, конечности и диапазона времени.
Допустимое округление дробной границы фиксировать и тестировать.

Контракт transport: для подтверждённого live кадра выходной frame S становится
входным frame S+L в той же epoch; L — выбранная и измеренная транспортная задержка.
Для каждого slot хранится принадлежность конкретному абсолютному интервалу и
epoch. По одному modulo индексу нельзя отличить новый кадр от звука прошлого круга.
Отсутствующий, устаревший, не полностью опубликованный или конкурентно заменяемый
кадр означает ноль, а не ожидание и не чтение наполовину записанного PCM.

**Обязательная задача P0-TIMING:** снять последовательность Begin/WriteMix/ReadInput/
End с timestamp и frame count сначала в fake host, затем на native HAL. Установить
диапазон callback sizes и допустимое опережение writer. Выбрать L и safety offsets
из этой трассы; записать `TIMING.md` с формулой sample mapping и таблицей примеров.
До этого не фиксировать наугад L=0, один callback или latency=ring capacity.
Если реальный HAL-read приходит раньше нужной публикации, выбрать ограниченный
запас/схему, сообщить latency честно и повторить измерения R03. Бесконечный рост
буфера не исправляет clock. Это инженерное решение P0 в рамках утверждённого
стека; смена стека или ухудшение требований требует отдельного согласования.

На старте целевой ring capacity 16 384 frames stereo, заранее выделенный;
точный размер и max I/O frames подтверждает P0. Ёмкость — предел хранения, не
задержка. Oversize requests не пишут за границы: безопасная ошибка/ноль согласно
контракту, counter и тест. Старый хвост не выдаётся после исчезновения producer.

## Конкурентность payload

Не предполагать, что все callbacks одного устройства автоматически serial.
Описание SDK и проверенная native трасса задают допустимую модель. HAL уже
смешивает клиентов для WriteMix; driver не смешивает тот же mix повторно.
Input не уменьшает общий счётчик доступных кадров и не обновляет общий cursor.

Публикация аудио должна быть корректна по C++ memory model. Одна atomic sequence
до/после обычных float-данных не устраняет data race, если writer может менять
их одновременно с reader. Выбрать доказуемую схему: например, immutable bounded
blocks с безопасной lifetime, либо lock-free atomic representation payload с
generation validation и ограниченным числом попыток. Рассчитать стоимость.
Запретить неограниченные retry/spin loops; collision даёт ноль и диагностику.
Сохранить короткое доказательство happens-before/ownership вместе с кодом.

## Lifecycle

```text
Uninitialized -> Ready (objects + storage prepared)
Ready -> Running(epoch) (первый активный I/O client)
Running -> Running (ещё client start/stop; существующий звук продолжается)
Running -> Ready (последний client stopped; live audio invalidated)
Ready -> Running(new epoch) (данные старой epoch недоступны)
Running/Ready -> Reinitialized (host reload / recovery; fresh state)
```

Различать зарегистрированного и стартовавшего клиента. Start/Stop accounting
следует реальному контракту SDK; повторные вызовы проверять отдельно. Клиент,
закрытый без штатного Stop, должен корректно удаляться без утечки активности.
Нельзя объявлять отсутствие producer по `runningClients == 0`: input-only
reader тоже может поддерживать I/O активным. Валидность конкретных write intervals
и выход producer учитываются отдельно; нормальная input-only тишина не xrun.

Сброс epoch инвалидирует storage логически, без многомегабайтного memset на RT.
После quiescence вне callback память можно очищать физически. Сначала безопасность
публикации нового состояния, затем notifications; не вызывать host notification
на каждом аудиофрейме. Производственный лог — только агрегированные ошибки вне RT.

## Что доказать перед интеграцией

Clock formula, reset/seed policy, TIMING.md, схема memory ownership, max buffer
size, список supported IO operations, state machine клиентов и независимая
проверка stale/silence. Если один из этих контрактов отсутствует, вертикальный
срез ещё не считается завершённым, даже если синус слышен.
