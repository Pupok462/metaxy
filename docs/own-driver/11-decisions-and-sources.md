# 11. Решения, происхождение и источники

Обновление для открытого проекта, 2026-12-10: исходники Metaxy и нового native
драйвера подготовлены под GPL-3.0-only; см. [лицензию](../../LICENSE) и
[provenance](../../MetaxyNativeDriver/PROVENANCE.md). Упоминания будущего выбора
лицензии ниже описывают исходную спецификацию от 4 декабря и больше не являются
текущим условием выпуска. Независимость происхождения и runtime-приёмка
проверяются отдельно от лицензирования.

Сверено 2026-12-04. Требования продукта и пороги описаны нами; публичная документация
Apple определяет ABI/платформенный lifecycle, но не подтверждает качество будущего
Metaxy. Ссылки ниже первичные; не заменять SDK-контракт чужим блогом/реализацией.

## Зафиксированные решения

| ADR | Решение | Причина/следствие |
| --- | --- | --- |
| A01 | HAL AudioServerPlugIn, C++20/C ABI | Виртуальное системное устройство, минимальный стек без DriverKit/kernel/helper |
| A02 | Независимый новый code tree | Переименование GPL-форка не достигает цели; свой provenance и license choice |
| A03 | Два input/output канала, native 48k Float32 stereo | Достаточно для голоса и текущего app, ограниченная сложность clock/format |
| A04 | Client conversion, без встроенного resampler | Не дублировать AVAudioEngine/HAL; unsupported native ASBD отклонять |
| A05 | Новый stable UID/factory/bundle/receipt | Без коллизии с существующим Metaxy/BlackHole; explicit migration |
| A06 | Публичный shared input, без обещаний per-app изоляции | Любой разрешённый reader может открыть виртуальный микрофон; app occupancy policy обязательна |
| A07 | Fixed topology, без GUI/network/subscription | Driver transport не зависит от продуктовых сервисов |
| A08 | Native integration opt-in до доказанной приёмки | Существующая работающая сессия/маршрут не должны ломаться из-за прототипа |
| A09 | arm64/macOS15+ первыми | Соответствие текущему customer app; Intel отдельно только с доказательствами |
| A10 | Сохранять final sources/reports, чистить own scratch | Чистый результат не означает стереть provenance, тесты или legacy obligations |

## Решения этапа P0, которые исполнитель принимает по фактам

Это не вопросы, на которых нужно остановить всю работу и ждать пользователя.
Исполнитель исследует их, выбирает вариант в границах требований и сохраняет ADR.

| ID | Что выяснить | Проверка решения |
| --- | --- | --- |
| P0-TIMING | Реальные WriteMix/ReadInput timestamps/order, L, safety offsets и period | Native trace, exact sample mapping, R03/R06 и отсутствие underflow в steady state |
| P0-CONCURRENCY | Host callback concurrency и безопасное payload ownership | Header review, adversarial harness, TSan + bounded RT proof |
| P0-BUFFER | Advertised/legal buffer sizes, max frames и capacity | Property queries + native sizes, max±1 canary, latency/memory limits |
| P0-CLIENTS | Start/Stop/Remove semantics, repeated calls, fixed slot capacity | SDK contract + native trace, 1000 churn tests и surviving clients |
| P0-PROPERTIES | Какие свойства plugin-owned, какие HAL-derived | Exhaustive host tests и AudioObject API probe; app discovery успешен |
| P0-SUPPORT | Доступные Mac/OS/call clients и production certificates | Явная test matrix, непроверенные OS не объявлять поддержанными |
| P0-LICENSE | Политика лицензирования нового собственного кода | Default без импорта стороннего кода; финальный public license выбирает владелец |

Если потребовался другой стек, private IPC, native 44.1k, расширенная топология или
ослабление порогов, это изменение scope: подготовить причины/варианты и применить
правила согласования. Нельзя незаметно вычеркнуть сложный case ради готовности.

## Независимость и provenance

Цель — новый оригинальный код, который владелец может лицензировать по своему
решению. Нельзя автоматически приписывать ему MIT или публиковать его без выбора
владельца. На этапе local development достаточно copyright/proprietary notice и
ledger; отсутствие чужого copyleft само по себе не публикует код.

`PROVENANCE.md`: каждый source/asset/build/test file, авторство, дата, origin URL
или `original implementation for Metaxy`, imported version/hash, license,
notice obligations, модификации. Для compiler/SDK отдельно toolchain dependency,
а не включение их headers в source distribution. Генерацию кода/активов тоже
обозначать, сохранять применимые условия.

Apple sample доступен для изучения, но его код автоматически не становится
нашим. До любого импорта прочитать **конкретную лицензию скачанного архива**, сохранить
version/hash/license/notices и оценить условия. Предпочтительный путь — написать
собственную реализацию по API/этой спецификации без импорта sample. Если источник
кода/лицензия неясны, файл не включать, а переписать независимо. Не утверждать
формальную clean-room разработку, если фактического разделения людей/доступа не было.

Запрещено копирование GPL BlackHole, его производных и тестов, в том числе из
текущего `MetaxyDriver/`. Бинарное сравнение поведения на синтетических сигналах
допустимо как baseline, но не оправдывает копирование исходника. GPL component,
оставшийся в combined package, не теряет своих условий от появления native рядом.
При сомнении об импортированной части решение о выпуске отложить, остальную
независимую разработку продолжать. Это инженерная политика provenance, не обещание
юридической гарантии по одному отчёту агента.

## Проверенные первичные источники

- [Apple: Creating an Audio Server Driver Plug-in](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in):
  путь виртуального HAL device, sample, место установки bundle. Конкретный sample
  не является нашим обязательным базовым кодом.
- [Apple: AudioServerPlugInDriverInterface](https://developer.apple.com/documentation/coreaudio/audioserverplugindriverinterface):
  перечень callback и ABI; точные thread/size semantics читать в SDK headers.
- [Apple: StartIO](https://developer.apple.com/documentation/coreaudio/audioserverplugindriverinterface/startio):
  client lifecycle и start semantics.
- [Apple: Creating an audio device driver](https://developer.apple.com/documentation/audiodriverkit/creating-an-audio-device-driver):
  примечание рекомендует AudioServerPlugIn для virtual device и относит AudioDriverKit
  к physical devices; поэтому не выбираем dext ради одного loopback.
- [Apple: Analyzing audio performance with Instruments](https://developer.apple.com/documentation/audiotoolbox/analyzing-audio-performance-with-instruments):
  audio deadline/timing trace; применять для attribution, а не считать CPU всего
  coreaudiod равным CPU нашего plugin.
- [Apple: Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution):
  production signing/notary requirements и plugins. Не копировать app entitlements
  в plugin без понимания host context.
- [Apple: Customizing the notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow):
  CLI workflow, notarytool/stapler и проверка дистрибутива.

Локальные системные определения получать так (read-only):

```sh
xcrun --show-sdk-path
xcrun --show-sdk-version
xcrun clang --version
```

Внутри возвращённого SDK читать
`System/Library/Frameworks/CoreAudio.framework/Headers/AudioServerPlugIn.h`,
`AudioHardwareBase.h`, `AudioHardware.h`. В проверенном заголовке ReadInput/WriteMix
работают in-place, WriteMix получает уже смешанные данные; timestamps связывают
device sample time с mach_absolute_time; конфигурация I/O меняется через host
request/perform lifecycle. Эти факты легли в архитектуру; возможность копировать
чужую реализацию из них не следует.

## Локальные owning sources

Актуальный route/selection: `VoiceLabSource/Sources/VirtualMicrophone.swift`,
`AudioBackend.swift`, `Session.swift`, `MeetingDetection.swift`, `CloudAudio.swift`,
`BlackHoleRouteProbe.swift`. Package boundary: `scripts/package_installer.py`,
`scripts/public_source.py`, `Makefile`. Текущая продуктовая документация:
`docs/architecture.md`, `docs/virtual-microphone.md`, `docs/backlog.md`.
При расхождении этой спецификации с новым owning code исполнитель выясняет
причину и обновляет документ/тест, а не откатывает чужой код к старому снимку.
