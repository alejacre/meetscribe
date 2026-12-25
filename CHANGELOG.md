# Changelog

All notable changes to MeetScribe are documented here.

The project follows semantic versioning once public releases begin.

## Unreleased

### Added

- Copy transcript, in the recording menu and the recordings browser, copies the full transcript with timestamps and speakers
- Notes list the decisions and action items that were explicitly agreed, in the language of the meeting
- The recordings browser plays audio in place, and clicking a timestamp plays from that moment
- The recordings browser copies the summary with its decisions and action items, and moves a recording to the Trash after confirmation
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

- Recordings show a readable title, start time, and short duration instead of the file name
- MLX Whisper installs into MeetScribe-managed directories
- CI runs on Intel macOS machines, which are not scarce, and every step has a deadline
- CI test execution has an explicit process-tree watchdog
- The production line-coverage gate increases to 75%
- Remote destinations export Markdown only unless manifest, raw JSON, or audio are explicitly selected
- Local audio and raw-transcript retention can be configured in Privacy settings
- A finished transcript sends one notification with the note name instead of two
- Recording notifications retain absolute note paths and meeting identity

### Fixed

- A meeting recording that cannot start is tried again while the meeting is on
- A warning appears during a recording when less than 2 GB are free
- A transcription that failed in the last week gets one more try at launch
- One rename left halfway no longer hides the other recordings
- A meeting that starts while another is being recorded or closed is recorded too, by its own rule, or reported by name when it cannot be
- A meeting whose recording stopped on its own (silence, interrupted capture) is offered again while it is still on
- Stopping while the capture restarts no longer leaves a stream on or announces the finished recording as resumed
- An error while stopping the stream no longer leaves saved audio without a transcript
- A failed write after the note is renamed no longer transcribes the recording twice
- Changing the microphone during a recording keeps the speed of the audio
- Time asleep no longer counts as silence of the meeting
- Launch recovery never touches a recording that has just started, and one broken recording does not stop the others
- Source tracks are kept when the combined audio could not be created
- A recording without audio is reported instead of producing an empty transcript
- Whisper runs offline, and long meetings are no longer cut by a fixed 30-minute limit
- The menu bar icon shows a pending warning, for when notifications are off
- The installer never replaces the application while it is still running
- Git exports run one at a time and accept accented file names left by a failed commit
- A processing agent that never reads its input now hits the timeout instead of blocking the queue
- One audio file that cannot be deleted no longer stops the recordings list from updating
- Your own words are kept when the microphone joined them to an echo of the remote side; before, the whole sentence was dropped or the echo stayed in it
- A transcript agent that edits the frontmatter or the metadata comment no longer fails the note: the original parts are restored
- Notes whose topic the agent omits are named from its summary instead of the most frequent words of the conversation (`let-say`, `last-week`), and agent topics longer than three words are shortened to their first meaningful words instead of discarded
- A recording with no linked meeting that hears nothing for three minutes warns during the recording instead of ending as an empty transcript
- The menu and the recordings browser refresh when notes are moved, renamed, or deleted outside the app, and when the output folder changes
- Recording submenus no longer change while the menu is open, which tore down the open submenu when a transcription finished
- A library refresh no longer moves the selection in the recordings browser or blanks an active search
- Recording problems have their own dismissible menu warning, so they no longer replace or clear an unrelated failure
- The combined `audio.m4a` is encoded at 64 kbps like its source tracks (about a quarter of the previous size) and replaces an existing file only after a complete encode
- Subprocess timeouts find descendants through the kernel instead of `ps`, which restricted environments block
- Failed transcript agent runs retry automatically at launch and hourly, up to
  five times per launch, and the stored error keeps the failing line instead of the
  agent's startup log
- Recordings survive crashes, force quits, and power loss: tracks are captured as PCM CAF and converted to `.m4a` at stop, a system quit (logout, restart, installer) finalizes the active recording first, and launch recovery transcribes interrupted recordings or marks them failed with a reason instead of leaving them stuck in `recording`/`transcribing`
- The silence auto-stop counts your own microphone speech as meeting activity and sends a "Still recording?" notification with a Keep recording action one minute before stopping
- A failed `audio.m4a` mix no longer blocks transcription of the separate tracks
- A capture stream that dies mid-meeting is restarted (up to three attempts) into the same tracks instead of ending the recording
- Write errors and a microphone that stops delivering audio for 30 seconds are surfaced during the recording (menu warning and one notification) instead of only at stop
- Microphone and computer tracks share a recording start and timestamp gaps are filled with silence, so the tracks no longer drift apart
- Kiro output is kept when only the temporary session cleanup fails; the cleanup failure is recorded as a warning
- Library scans and retention run off the main thread, age-based retention keeps audio while an audio export is pending, and Whisper transcriptions run one at a time off the Swift cooperative thread pool
- The coverage gate measures the newest build artifacts for both SwiftPM build layouts instead of a possibly stale tree

- Whisper output containing Python-style `NaN`/`Infinity` values no longer fails the whole transcription
- Transcription and capture failures persist their reason in the manifest and show it in the recordings browser
- Test suites no longer leave `test.meetscribe.*` preference files in `~/Library/Preferences`
- Microphone capture no longer takes over a Bluetooth headset's call audio route
- Safe Kiro cleanup no longer fails or retries when the model omits a topic name
- Subprocess completion no longer waits indefinitely when a descendant retains an output pipe
- Meeting-probe failures no longer masquerade as meeting-end events
- Transcript-agent validation rejects substantial partial transcript loss
