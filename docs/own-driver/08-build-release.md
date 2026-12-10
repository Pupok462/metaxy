# 08. Сборка, упаковка, установка и выпуск

## Standalone build

Source root `MetaxyNativeDriver/` собирается без VoiceLabSource, provider keys,
Python speech runtime, сети и сторонних package managers. После установленного
Xcode/Command Line Tools достаточно штатных compiler/SDK/build utilities.
Python 3 допустим для собственного build orchestration; фиксировать его версию.

`build.py` обязан поддержать build/test/package, configuration, arch, output,
явные signing profiles, nonzero при отсутствии обязательного tool/case. Никакой
установки, sudo, system restart, изменения defaults или отправки файлов по сети
как побочного действия build/test/package. Не тянуть HEAD из интернета при сборке.

Release compiler flags: warnings-as-errors для собственного кода, скрытая symbol
visibility с явным exported factory, no exceptions/RTTI в driver, корректный
deployment target 15.0. Debug/sanitizer builds отдельны от release artifacts.
Проверить фактические `file`, `lipo -info`, `otool -L`, `nm`, `plutil -lint` outputs.
Не использовать `-undefined dynamic_lookup` как способ скрыть ошибку linkage.

Source manifest содержит относительные пути и SHA-256 каждого build input,
generated input hashes и provenance; build report — source revision/dirty state,
toolchain/SDK, flags, target arch, deployment target, artifact hashes. Отсутствие
Git commit при local edits компенсируется полным input manifest, не выдуманным SHA.

Воспроизводимость: две сборки одного source set дают одинаковые unsigned code/
resources с нормализованными build metadata. Подпись/timestamp/notary изменяют
финальные bytes, поэтому проверять source-to-binary traceability, а не обещать
bit-for-bit равенство подписанных пакетов. Сборка из экспортированного standalone
source tree обязательна и не использует build cache основного checkout.

## Артефакты

```text
BetweenNative.driver
BetweenNative-1.0.0-arm64-development.pkg # либо явно production profile
BuildReport.json
SourceManifest.json
PackageReport.json
SHA256SUMS
PROVENANCE.md
TEST-REPORT.json
RESULT.md
```

Версии здесь пример initial release, не разрешение на публикацию 1.0.0.
Не распространять test executables, SDK headers, caches, logs, реальные записи,
developer entitlements, debug dumps или исходники закрытого приложения в package.
Отдельный source archive — решение владельца продукта/лицензии, не обязательный
эффект отсутствия GPL. Исходники driver должны быть доступны владельцу в любом случае.

## Package profiles

`development`: ad-hoc/local signing, честная маркировка и отсутствие claim о
Gatekeeper/customer readiness. `production`: Developer ID и проверенный финальный
дистрибутив. Profiles различаются явно; пропавший signing identity не вызывает
silent fallback production→development.

Driver component: точный payload
`/Library/Audio/Plug-Ins/HAL/BetweenNative.driver`, собственный receipt ID из
HAL-контракта, root:wheel и безопасные permissions без world-writable code.
Не размещать app или user data внутри HAL plugin folder. Installer scripts
минимальны, без downloads, chmod широких каталогов, killall или смены defaults.
Сообщить о требуемом reboot/reload, не выполнять его скрыто.

Combined Metaxy package: app component + **явно выбранный** driver component.
Не выбирать первый `.pkg` из glob. В packager явно выбирать существующий профиль
`native` и проверять ожидаемые bundle ID/UID/receipt/source manifest. Пока legacy поддерживается, его
profile остаётся отдельным, с неизменёнными GPL notices/source. Нельзя вложить
legacy driver под native именем ради прохождения проверки.

После сборки раскрыть **фактический финальный** product/package и проверить
Distribution choices, component payload, scripts, resources, receipts, versions,
architectures, permissions и отсутствие app source. Сопоставить hash driver binary
с тестированным. В отчёте отдельно app/driver versions и compatibility profile.

## Signing и нотариализация

Официальные инструкции: [Notarizing macOS software](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)
и [Customizing the notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow).
Использовать текущие штатные `notarytool`/`stapler`; credentials только в штатном
хранилище, не в repo/commands log. Перед отправкой применить действующие правила
разрешений на external actions.

- Подписывать исполняемый plugin корректным Developer ID Application identity,
  installer — Developer ID Installer. Проверить actual certificate chain, secure
  timestamp и отсутствие debug entitlement `get-task-allow`.
- Не выдавать plugin entitlement assumptions за доказанный способ загрузки:
  plugin наследует контекст host. Не требовать у пользователя отключения SIP,
  Gatekeeper или library validation. Проверка в реальном audio host обязательна.
- Подать финальный distributable штатным workflow, проверить Accepted и log,
  staple там, где поддерживается, validate, `pkgutil --check-signature` и
  Gatekeeper assessment соответствующего типа артефакта. `codesign --verify`
  само по себе не означает успешную нотариализацию или native load.
- Повторить clean Mac install с downloaded/quarantined production artifact,
  offline/online Gatekeeper условиями и точным native UID. Не удалять quarantine
  как «решение» проблем выпуска.

## Update, uninstall, rollback

Update сохраняет device UID и package receipt lineage. Проверить migration
1.0.0→1.0.1, reinstall и version mismatch app/driver. Не заменять загруженный
driver во время пользовательской сессии; подготовить обновление, показать условия
активации и выполнить разрешённый reboot/reload.

Uninstall tool без `--execute` работает в read-only dry-run: показывает exact bundle path, bundle ID,
receipt и отсутствие active clients. Перед удалением проверяет regular directory,
не symlink и совпадение identity. Удаляет только наш native bundle/собственный
receipt в разрешённом режиме; `pkgutil --forget` не удаляет files и не подменяет
проверку payload. Не удаляет app data, legacy driver, BlackHole, preferences других
программ или весь HAL folder. При подозрительном path/ID/active clients — отказ.

Rollback: заранее сохранить предыдущий проверенный native package и manifest,
остановить только разрешённые test clients, переустановить known-good version,
разрешённо активировать, сверить UID/version/defaults и smoke. Отсутствие rollback
package блокирует destructive upgrade test. После uninstall app показывает missing
route; не переключает пользователя скрыто на физический микрофон.

Для native component `pkgbuild --component-plist` явно задаёт фиксированный HAL
path, `BundleIsRelocatable=false`, `BundleHasStrictIdentifier=true`,
`BundleOverwriteAction=upgrade` и `BundleIsVersionChecked=false`. Иначе macOS при
понижении версии может обновить receipt, оставив новый bundle на диске. Проверять
эту политику в раскрытом PackageInfo и фактические installed tree/loaded identity
после rollback; успешного exit code installer и receipt недостаточно.

## CI

На macOS runner: standalone build/core/host/property/fuzz/ASan/UBSan и отдельный
TSan job; package expansion audit; app `make verify/build/test` для integration
diff. Не устанавливать HAL и не перезапускать системный audio service в обычном CI.
Native tests требуют выделенного runner и явного окружения; absence = NOT_RUN,
не PASS. Upload/public release steps отключены до отдельного разрешения.
