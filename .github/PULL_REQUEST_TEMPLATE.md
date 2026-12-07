## Summary

Describe the changes in this PR and why they are needed.

## Checklist

- [ ] `swift test` passes
- [ ] `python3 scripts/check-l10n.py` passes (all new UI strings are wrapped in `L("…")` and translated in `Sources/WeDBCore/L10n/Zh+*.swift`)
- [ ] `scripts/build-app.sh release` succeeds without new warnings
- [ ] No credentials, secrets, or real personal data are included in code, tests, or screenshots
