# 03. Контракт AudioServerPlugIn и identity

Этот документ задаёт поведение. Точные сигнатуры/типы/селекторы сверять с
`AudioServerPlugIn.h`, `AudioHardwareBase.h`, `AudioHardware.h` активного SDK.
Официальный [interface](https://developer.apple.com/documentation/coreaudio/audioserverplugindriverinterface)
— источник ABI. Не переносить частный ABI текущего MetaxyDriver.

## Идентификаторы новой реализации

| Сущность | Фиксированное значение v1 |
| --- | --- |
| Driver source directory | `MetaxyNativeDriver/` |
| Bundle / executable | `BetweenNative.driver` / `BetweenNative` |
| CFBundleIdentifier | `audio.between.VirtualMicrophone.Native` |
| Component package identifier | `audio.between.VirtualMicrophone.Native.pkg` |
| Device UID | `audio.between.virtual-microphone.native.v1` |
| Model UID | `audio.between.virtual-microphone.native.model.v1` |
| Device name / manufacturer | `Metaxy` / `Metaxy` |
| Initial independent version | `1.0.0`, build integer independently versioned |
| Factory UUID | `A3D4C121-BC5E-4E0F-92AD-968BF709C6A1` |

Проверить уникальность factory UUID в исходниках/установленных manifests до первой
сборки. Имена не меняют UID. После публикации UID и factory не генерируются заново
на каждом build. Тип CFPlugIn и UUID интерфейса берутся из системных constants,
не заменяются UUID нашего factory.

Legacy UID `Between_UID`, bundle `Between.driver` и его factory остаются legacy.
Новая реализация не занимает их и не удаляет старую установку. Внутренние
AudioObjectID выделить фиксированными constants: plugin=`kAudioObjectPlugInObject`,
device/input stream/output stream — отдельные непересекающиеся значения.
Это локальные IDs plugin namespace; внешние AudioDeviceID определяет HAL и они
не являются долговременными идентификаторами устройства.

## Объекты и свойства

В P0 превратить таблицу в `HAL-CONTRACT.md` рядом с реализацией: точный selector,
scope, element, тип, размер, settable, notification и негативный тест. Не все
свойства, видимые клиенту AudioObject API, напрямую реализуются callback плагина:
часть HAL синтезирует из streams/objects. Проверять оба слоя разными тестами.

| Объект | Обязательное поведение |
| --- | --- |
| Plug-in | BaseClass/Class/Owner, Manufacturer, OwnedObjects, DeviceList, TranslateUIDToDevice. Только наш device, неизвестный UID не сопоставляется с ним. ResourceBundle по нужному SDK-контракту. |
| Device | Name/Manufacturer/DeviceUID/ModelUID, Class/Owner, virtual TransportType, DeviceIsAlive, streams по input/output scope, related/owned objects, clock domain, rates, latency/safety offset, zero timestamp period, visibility/default eligibility, ControlList. |
| Input stream | Direction=input, terminal type virtual/line согласно SDK, starting channel=1, isActive, virtual/physical ASBD и available formats. |
| Output stream | Direction=output, отдельный ID, тот же native ASBD и согласованные available formats. |
| Controls | В v1 список пуст. Не публиковать object IDs для несуществующих volume/mute/data source controls. |

Device может быть выбран человеком как default input/output, но не меняет эти
настройки сам. `CanBeDefaultSystemDevice` для системных звуков = false, если
публикуется соответствующее свойство. `IsHidden` = false. Plugin не обещает
hog/exclusive/per-app безопасность, которую не реализует.

Публичный клиентский probe обязан успешно прочитать свойства, которые использует
приложение: `kAudioHardwarePropertyDevices`, UID/name, DeviceIsAlive, TransportType,
StreamConfiguration input/output (по 2 channels), Streams, VirtualFormat, nominal
rate, running state и IOProcStreamUsage. Если HAL генерирует свойство, тестировать
результат через AudioObject API, не добавлять ошибочную имитацию в plugin.

Read-only identity/topology setters возвращают правильную ошибку. Точная запись
текущего ASBD/rate может быть idempotent success по SDK; неподдержанный формат
возвращает unsupported format и не затрагивает clock/данные. В v1 available
nominal rates = только 48000; не рекламировать 44100 до полноценной реализации.

## Property callbacks и ошибки

Для каждого публичного свойства проверить HasProperty → IsPropertySettable →
GetPropertyDataSize → GetPropertyData согласованы. Проверить global/input/output
scope, main/master element согласно SDK, wildcard queries и channel elements.
Размеры массивов кратны размеру элементов. Применять правила SDK для частичного
чтения массивов; недостаточный fixed-size buffer отклонять без записи за границы.
`outDataSize` отражает фактически записанные байты. CF ownership — по API-контракту,
не утекать retained объектами при тысячах queries.

| Ошибка | Требуемое поведение |
| --- | --- |
| Неизвестный object ID | `kAudioHardwareBadObjectError`, состояние не меняется |
| Неизвестный selector/scope/element | HasProperty=false; property call — соответствующая unknown-property ошибка |
| Неподдержанный ASBD | `kAudioDeviceUnsupportedFormatError` или точный SDK-аналог; тест проверяет выбранный код |
| Короткий fixed-size property buffer | `kAudioHardwareBadPropertySizeError`, canary цел |
| Нельзя изменять property | штатная not-settable/illegal-operation ошибка по SDK |
| Неподдержанная I/O operation | WillDo=false; если всё же вызвана, безопасная документированная ошибка |
| Create/DestroyDevice | Fixed topology: unsupported operation, без создания объектов |
| Переполнение client slots/ресурсов | явная ограниченная ошибка вне RT, никакой частичной регистрации |

Не обещать защиту от произвольного недоступного адреса памяти, который host
передал как указатель. Тестировать null там, где он допустим/возможен по ABI,
корректные размеры, canary и все валидируемые комбинации.

## IO callbacks

| Callback | Контракт |
| --- | --- |
| Factory/QueryInterface/AddRef/Release | Точный C ABI, корректные UUID, output pointers и lifetime singleton; нет выгрузки активного состояния из-под RT |
| Initialize | Сохранить host interface, подготовить память/объекты, идемпотентность/ошибка описана |
| Add/RemoveDeviceClient | Контроль client identity/lifetime, таблица вне RT; PID не является механизмом авторизации |
| StartIO/StopIO | Учёт активных клиентов и epoch; не обрывать чужой I/O |
| GetZeroTimeStamp | Согласованные sample/host/seed; RT-safe; clock oracle из архитектуры |
| WillDoIOOperation | ReadInput и WriteMix = true, in-place; остальные false, кроме явно нужных lifecycle markers согласно SDK |
| Begin/EndIOOperation | RT-safe bookkeeping при необходимости; Thread/Cycle не передаются в DoIO как audio operations |
| DoIOOperation(ReadInput) | Проверить device/input stream, временной интервал, frames, заполнить весь main buffer данными/тишиной |
| DoIOOperation(WriteMix) | Проверить device/output stream, получить уже смешанный native PCM и опубликовать live interval |
| Perform/AbortConfigurationChange | Fixed v1 topology/48k: корректная обработка собственных запросов либо безопасный отказ незнакомым; не зависать на невозможном action |

По SDK ReadInput и WriteMix обязательны при соответствующих streams и работают
в main buffer in-place. Host уже предоставляет стадии смешивания. Эти два факта
сверены с заголовком SDK; не реализовывать второй mixer «на всякий случай».

## Bundle

Info.plist: корректные CFBundleExecutable/Identifier/Name/Version/PackageType,
CFPlugInFactories и CFPlugInTypes с одним exported factory. Отсутствуют разрешения
network/resource access, если они не используются; не запрашивать микрофон,
DriverKit entitlements или отключение SIP. Icon генерировать независимо либо
использовать разрешённый брендовый asset с provenance. Проверить resource URL
через HAL и отображение в Audio MIDI Setup. У bundle нет embedded app sources.
