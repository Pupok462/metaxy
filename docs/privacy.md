# Privacy and data handling

- API keys are managed through the application and macOS Keychain. Never put keys in source, Git, issue reports, or release archives.
- Active translation can send audio or text to the selected external provider. Provider-specific processing and retention depend on that provider. Review consent and provider settings before use.
- Recording and cloud post-call review are separate choices. Obtain the necessary participant consent. Recordings, transcripts and generated reviews may contain private information; treat them as sensitive.
- Local recording retention is configurable in Recording and processing: 7, 14, 30 or 90 days, one year, or Never delete. The default remains 30 days. When a new recording starts, expired completed meeting folders move to macOS Trash; unfinished recordings and folders currently locked by the processor are kept. Never delete disables this cleanup. Provider-side retention is separate.
- The repository intentionally contains only fixed synthetic speech fixtures, not user recordings or transcripts. Speech fixtures are regenerated offline with eSpeak NG from neutral original scripts; sound effects are mathematical tones. The generator and SHA-256 ledger are checked by the publication guard. See [audio provenance](audio-fixtures.md).
- Local recordings, reviews, logs and diagnostic data may reside under the user's application-support directory. Do not attach them to public reports without reviewing and redacting them. `scripts/review_monitor.py` processes local technical journals offline.
- The source export allowlist excludes private archives, logs, generated screenshots and media. Its pattern scan is only a guardrail and cannot prove absence of personal data or secrets.
