# Source provenance

Metaxy Driver 0.1.0 is a separately built GPLv3 derivative of
[BlackHole](https://github.com/ExistentialAudio/BlackHole), not an official BlackHole binary.

- Upstream tag: `v0.7.1`.
- Commit: `7e9c4e9375d47abfe4b40515c5c35f0b7559936b`.
- Download: `https://codeload.github.com/ExistentialAudio/BlackHole/tar.gz/7e9c4e9375d47abfe4b40515c5c35f0b7559936b`.
- `upstream/BlackHole.c`: SHA-256 `5194703e8923713d15159b951b8fe9a8be08e7c0fb7c05b17c8e865e4c2effb6`.
- `LICENSE`: SHA-256 `d5134ba41d942612bdf5ab79b32b3ddc2458f55e16437390bd81be8f2e0811e0`.
- `upstream/VERSION`: SHA-256 `902311c7bb38fa1658ff403def6158ee7378fe9d6e2e284fa1c38735c31bd30b`.

Copyright BlackHole © 2019–2026 Existential Audio Inc. Original notices remain
in the source and LICENSE. Metaxy customization, build, installer and tests
were added on 2026-12-04 under GPL-3.0-only. No upstream compiled binary,
installer, logo, package design or icon is redistributed.

The C file is preserved byte-for-byte. `MetaxyConfig.h` supplies branding,
two channels, unique bundle/factory identity and disables system-effects default
eligibility. The build replaces the single hardcoded box label `BlackHole Box`
with `Metaxy Box` in a temporary compile input. No other runtime changes.

The driver name is Metaxy, device UID `Between_UID`, bundle identifier
`audio.between.VirtualMicrophone`, factory UUID
`47CD49D8-97C9-4A24-A91A-4FA57239276E`. These are stable local identities,
independent of the application's legacy bundle identifier.

## Distribution

The application and this derivative now use GPL-3.0-only. Preserve the original
BlackHole notices and provide corresponding source/build inputs for the exact
binaries distributed. GPLv3 permits paid services and commercial distribution
subject to its terms. See the repository LICENSE and THIRD_PARTY_NOTICES.md.

Upstream's [integration FAQ](https://github.com/ExistentialAudio/BlackHole#integrating-blackhole-into-your-app)
asks non-GPL applications to obtain a separate license. Metaxy's public source
release is GPLv3; no proprietary integration license or royalty agreement is
claimed. A different future licensing model would need a new review.
