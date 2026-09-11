# Changelog

All notable changes to MeetScribe are documented here.

The project follows semantic versioning once public releases begin.

## Unreleased

### Added

- Configurable per-application recording policies: ignore, ask, and automatic
- Custom meeting applications by bundle identifier
- Kiro-only transcript processing with stdin delivery, structural validation,
  temporary-session cleanup, bounded capacity retries, and migration from removed
  provider configurations
- Git publication with commit, push, retry, and dirty-worktree protection
- SFTP publication through OpenSSH with strict host verification and staged rename
- Versioned recording manifests and restart-safe publication state
- Settings tabs for triggers, agents, and destinations
- Open source contribution, security, support, and architecture documentation

### Changed

- MLX Whisper installs into MeetScribe-managed directories
- CI test execution has an explicit process-tree watchdog
- The production line-coverage gate increases to 75%
- Remote destinations export Markdown only unless manifest, raw JSON, or audio are explicitly selected
- Local audio and raw-transcript retention can be configured in Privacy settings
- Recording notifications retain absolute note paths and meeting identity

### Fixed

- Whisper output containing Python-style `NaN`/`Infinity` values no longer fails the whole transcription
- Transcription and capture failures persist their reason in the manifest and show it in the recordings browser
- Test suites no longer leave `test.meetscribe.*` preference files in `~/Library/Preferences`
- Microphone capture no longer takes over a Bluetooth headset's call audio route
- Safe Kiro cleanup no longer fails or retries when the model omits a topic name
- Subprocess completion no longer waits indefinitely when a descendant retains an output pipe
- Meeting-probe failures no longer masquerade as meeting-end events
- Transcript-agent validation rejects substantial partial transcript loss
