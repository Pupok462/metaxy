# 06. Нативные проверки macOS и звонков

Это процедуры будущей приёмки, а не уже выполненные проверки. Нужен отдельный
Mac/test account без активных пользовательских сессий и возможность восстановить
предыдущий пакет. Перед install/reboot/service restart применить инструкции
подтверждения проекта. Подготовленный bundle не даёт права остановить звонок.

## Подготовка стенда

1. Сохранить OS version/build, hardware/architecture, client versions, source и
   bundle hashes. Проверить процессы Metaxy/звонков/записи и реальные audio clients.
2. Read-only инвентаризация HAL devices: UID, name, transport, channels, rates,
   current default input/output/system output, установленные driver versions.
   Псевдонимы test clients в публичном отчёте, без персональных названий встреч.
3. Сделать резервную копию заменяемого **нашего** bundle и receipt metadata,
   убедиться в rollback package. Не трогать BlackHole/чужие HAL bundles.
4. Проверить signature/payload готового package и запустить установку только
   разрешённым способом. Apple sample указывает установку HAL bundle и reboot:
   [источник](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in).
   Не считать копирование `.driver` доказательством регистрации.
5. После разрешённого reboot/reload повторить discovery и defaults snapshot.
   Найти **точный native UID**, сопоставить фактически загруженную версию с package.
   При несовпадении прекратить тест, не использовать старую копию как новую.

## Матрица native cases

| ID | Процедура | Ожидаемый результат / evidence | Requirements |
| --- | --- | --- | --- |
| N01 | Clean install, reboot, Audio MIDI Setup и explicit-UID probe, ordinary-user запуск | одно native устройство, 2 in/2 out, 48k, virtual, UID/version/icon верны; defaults не изменены, нет запросов отключить защиту | F01, F02, F08, F11, D01, D02 |
| N02 | Input reader без writers 60s; затем marker A, stop writer без stop reader; новый marker B; epoch reset | нули до/после; только A/B в допустимых live intervals; нет A в новой epoch, нет воспроизведения через speakers | F03, F05, F11, L03, R08 |
| N03 | 48k native PRBS/impulse, различные legal buffer sizes; trace output/input sample times | подтверждён TIMING.md, точные каналы/кадры, latency R03; captured stream идентифицирован по native UID | F03, F09, L02, R03 |
| N04 | 1 writer + 4 readers, затем 2 writers с разными тихими L/R-маркерами; один reader input-only с отключённым output usage | readers получают полный одинаковый timeline; HAL mix один раз, reader не перезаписывает output нулями; уход reader не прерывает других | F06, F07, L01 |
| N05 | AVAudioEngine clients mono/stereo Int16/Float32 с 16/24/44.1/48k, native rate остаётся48k | conversion там, где клиент его предоставляет; неприемлемый direct ASBD отклонён честно; нет speed/pitch drift | F04, L06 |
| N06 | 1000 start/stop/reopen cycles; controlled crash producer и consumer, late join; reload host только отдельным разрешённым шагом | нет crash/deadlock/leak/stale, surviving clients продолжают I/O; новый host получает fresh epoch | F07, L01, L03, L04, R07 |
| N07 | Sleep/wake 10 циклов idle и 10 с синтетическим duplex, short/long sleep, lock/unlock, logout/login тестового account | нет stale replay/hang; clock/seed корректны, app revalidates route/consent; непрерывность через сон не обещается | L02, L04, S03, I03 |
| N08 | Release 60min clean performance и отдельный CPU-load run, одновременно native trace | R03/R05/R06 пороги, xrun attribution, baseline legacy по тем же размерам/клиентам; no logs in RT | R01, R03, R05, R06 |
| N09 | 8h release duplex PRBS с sequence tags, 4 readers, периодический client churn; минимум один 1writer/1reader steady прогон | R04: 0 driver-induced skips/duplicates/stale/crashes; memory bounded, clock slope/latency не растут | R02, R04, R07, R08 |
| N10 | Zoom, Meet Chrome/Safari, Teams: выбор native mic, connect/reconnect, mute/unmute клиента, app stop/start; AEC/noise suppression settings записаны | call client реально читает native UID, слышен только назначенный synthetic/consented голос, входящий звук остаётся в headphones, чужой reader не обходится | F04, F08, S02, S03, I02, I03 |
| N11 | native+legacy, legacy-only, native-only, none; saved UID removed/renamed display name; active call и attempt switch | явная idle migration, нет fallback или перенацеливания активного аудио; одинаковые device names не путают provider | I01, I03, S03 |
| N12 | Upgrade N→N+1, reinstall same, downgrade/rollback, uninstall нашего bundle, permission failure, повреждённый package отказ | стабильный UID, нет дублей; app data/legacy drivers/defaults сохранены; rollback проверен; удаление оставляет предсказуемый missing-route state | D02, D03, D04, I01, I03 |

## Как измерять корректность и задержку

Писать синтетический сигнал с абсолютными sequence tags и независимым каналом
на каждый stream. Capture сравнивать по sample timestamps и cross-correlation.
Не измерять по UI-индикатору громкости, времени network call или на слух.
Отдельно вывести транспортную задержку драйвера, задержку client conversion и
end-to-end Metaxy; не приписывать ASR/TTS/network время HAL transport.

Записать quantum, actual max frames, nominal/native/client rates, safety offsets,
latency properties, zero timestamp period, seed transitions, callback durations
p50/p95/p99/max и xrun events. Размер окна и warmup фиксировать. Не прятать
первые сбои в «warmup» без объяснения. Для multi-client case reader callbacks
не должны запускать свой output contribution: проверить IOProcStreamUsage.

Legacy baseline проводить с разрешённым тестовым драйвером и тем же signal/client,
квантованием, машиной и нагрузкой. Если baseline недоступен, абсолютные метрики
сохранить, сравнение пометить NOT_RUN и не объявлять критерий регрессии пройденным.

## Zoom / Meet / Teams — минимальный сценарий на каждый клиент

1. Тестовая встреча с отдельным получателем; не использовать чужой рабочий звонок.
   Записать app/browser version, macOS, microphone permissions и audio processing.
2. В настройках клиента выбрать `Metaxy` и подтвердить через HAL process/device
   introspection точный native UID, особенно если видны два устройства Metaxy.
3. В Metaxy idle выбрать native provider; запустить outgoing translation на
   фиксированном synthetic/consented сценарии. Проверить AudioPlayback output UID.
4. Получатель проверяет разборчивость/скорость/каналы; локальный независимый
   probe подтверждает PCM/timestamps. AEC/AGC программы звонка может менять сигнал,
   поэтому exact-bit oracle применяется до client processing, не после сети.
5. Остановить outgoing, mute/unmute, закрыть/открыть mic settings клиента,
   reconnect; повторить 10 раз. Убедиться в нуле после stop и отсутствии feedback.
6. Добавить другой input consumer: app должна применить текущий occupancy policy,
   а не продолжать под утверждением «свой драйвер приватный».
7. Завершить сессию, проверить возврат в idle, удаление test clients и defaults.

Успех браузерного local audio preview не доказывает удалённое получение голоса.
Обязателен хотя бы один подтверждённый реальный end-to-end тест на каждый
заявленный клиент; содержание разговора по умолчанию не сохраняется.

## Evidence и восстановление

Для N01/N10/N12 — screenshots UI + machine-readable device/package metadata.
Для N03/N08/N09 — CSV/JSON synthetic metrics и агрегированная timing trace.
Логи аварии просмотреть на персональные данные перед сохранением. Не подмешивать
результаты разных binary hashes в один зелёный gate. После проверки закрыть
test clients, восстановить только явно изменённые defaults и сверить snapshot.
Вынужденный service restart без подтверждения не является допустимым teardown.
