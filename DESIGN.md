# Metaxy — design contract

**Canonical visual design:** the current application in `VoiceLabSource/`. Earlier visual explorations are not alternative production branches.

## Identity and material

- Metaxy. The settings home opens directly with controls; it has no branding banner. Two independent contours represent people who retain their own voices. The S-shaped negative space is room for listening and an answer; the technology makes this meeting possible. `OrbitMark.swift` owns the exact shared geometry for the app icon, menu bar and Orbiz; `Resources/Orbit.svg` carries its static vector.
- The identity has two approved color versions: blue and black. `make icon` generates both native ICNS files and both 1024-pixel previews from the same contours. Blue is the default app icon; the black variant is bundled as `Metaxy-Black.icns`. The SVG pair is `Orbit-Blue.svg` and the monochrome `Orbit.svg`.
- Native neutral Liquid Glass (`.regular` where available), with restrained blue for the identity and enabled own-voice translation. Maintain the alternate material on macOS 15 and respect accessibility transparency/motion settings.
- A single glass silhouette owns the hub and connected panel backgrounds. Never draw an independent hover disc/shadow over the central mark; this creates a second circle outside folded glass.
- Off: static neutral sign. Own translation enabled in silence: the same static sign in blue. Own speech: one contour bends toward the gap and the other follows the same gesture after 380 ms. Gesture strength and speed do not follow loudness. Brief VAD gaps are bridged for 180 ms; after the phrase both contours settle, with no idle animation timer. This motif does not assert recognition, delivery or understanding. Reduce Motion keeps static geometry and the active color. Pause, failure and recording remain readable. Fit maximum ink, including recording dot, inside the visible contour and display.

## Orbiz and panels

- Five sectors use one radial control geometry. Free Orbiz stays inside the screen; docking folds seamlessly into left/right side and corner shapes while retaining accessible controls. No sudden jumps or separate surfaces.
- Hover previews transform from the shared glass; native text size stays constant while its viewport animates. Clicking pins a section; neighboring hover must not replace a pinned section.
- The five wheel sectors show icons without permanent text. After 150 ms over a sector, a small glass caption describes its next action. It shares the popup's attachment face: inward at a side wall, below when the full panel fits there, otherwise the available face. A thin neck joins it to the wheel; caption and neck pass clicks through. Leaving, dragging, collapsing or opening a section dismisses it. A real panel replaces it on the same face.
- Own voice uses a speaking person, captions a subtitle screen without a chat tail, languages the translation glyph, dictation a microphone, settings the familiar gear. A small dot identifies enabled voice, captions and dictation independently of hover.
- Use the shared `OrbPanelStyle`: 18-point panel radius, 13-point semibold titles, 30-point command rows, consistent aligned glyphs, chevrons and check marks. Model rows have an intentional compact variant. Settings use `SettingsPanelStyle`: 14-point semibold headings with 5 extra points above, 13-point regular labels, 11.5-point secondary text, 32-point navigation rows and 36-point controls. Preserve settings separators, existing glyphs, outer contour and orb connection.
- Captions retain the independent movable stack and may attach anywhere around Orbiz. Clicking recorded captions opens scrollable full-text history in that same stack, with glass on individual cards and no separate background or window. «К эфиру» returns to live captions; incoming speech does not move the history scroll position. Attached and detached states must remain usable.
- Session language selection belongs to session launch, not a duplicate always-visible control. Interface localization is independent of conversation languages.

- Soft body (owner, 02.12): the docked and free Orbiz react like jelly to hover, pointer motion and dragging. Never change size instantly. One `OrbJelly` pose drives glass, mark and click contour. Docked deformation is a shear linear in depth, so native input columns stay single segments; a free drop stretches only toward its tail. The opened wheel stays rigid.
- Tear-off (owner, 02.12): docking and leaving a wall is a continuous liquid union (`OrbMeniscus`), never a blend of landmark shapes; glass identity remains stable; the inner Metaxy speech gesture uses the same geometry in free, side and corner poses.

## Acceptance

- Verify free, left/right docked, top/bottom corner, expanded and collapsed states; review hover, dragging, preview transitions and pinned state.
- Check on light and dark content and with actual native glass. Offscreen/opaque test captures prove geometry only, not refraction or animation quality.
- Run offline regression checks, native UI smoke tests where a display is available, and authorized live audio tests for routing changes. Never claim a graphical or live check unless actually performed.
- Respect the audio state and accessibility hit regions. A transparent hover reveal area must never intercept unrelated desktop clicks.
