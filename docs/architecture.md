# Architecture

MeetScribe is a local-first pipeline. The local recording workspace is created before transcription, agent processing, or publication so external failures never become the only copy of a recording.

## Pipeline

```text
CoreAudio meeting detection / manual action
                    |
                    v
          RecordingCoordinator
                    |
                    v
    RecordingBackgroundWorkController
                    |
                    v
        RecordingSession + manifest
                    |
            AudioRecorder
                    |
   RecordingTranscriptionService
                    |
         TranscriptProcessing
                    |
       local Markdown becomes ready
                    |
        PublicationService
             /             \
 GitRepositoryDestination  SFTPDestination
```

## Boundaries

### Trigger

`MeetingDetector` reports a set of active applications. `MeetingRule` maps a bundle identifier to a display name, stable output label, and `ignore`, `ask`, or `automatic` policy.

Every detected meeting follows its own rule, also while another one is being
recorded or closed. Each recording has its own capture stream and folder, so two
overlapping meetings are two recordings. A stream captures only its application;
the microphone goes to both. If macOS refuses the second stream, the meeting
waits, the user is told by name, and it starts as soon as the first capture ends.
A meeting that ends while waiting is reported as not recorded. Two meetings in
the same application are one recording, because CoreAudio reports the
application, not the call. The hotkey stops everything; the menu stops one.

Notification actions carry the meeting bundle identifier so simultaneous prompts cannot select the wrong application. Manual and hotkey recordings target the single detected non-ignored meeting when unambiguous; otherwise they capture all system audio. Meeting-linked recordings stop when detection ends or after five minutes without meeting audio from either the computer or the microphone; a "Still recording?" notification with a Keep recording action is sent one minute earlier. A meeting that is still on after its recording stopped on its own is offered again.

### Local Workspace

`RecordingSession` owns note and sidecar paths. `RecordingManifest` gives every recording a stable UUID and persists source, lifecycle, transcript, and destination state. The manifest is written atomically with mode `0600`; its asset directory uses `0700`.

The manifest schema is versioned. Incompatible changes require an explicit migration and schema update.

### Capture and Recovery

`AudioRecorder` writes each track through `CaptureTrackWriter` as 16-bit PCM
CAF (`mic.caf`, `system.caf`), which stays readable if the app dies before the
file is closed. Both tracks share a `CaptureTimeline`: the first buffer of each
track is aligned by arrival time and later gaps, measured with the track's
presentation timestamps, are filled with silence. Stopping converts the CAF
files to `mic.m4a`/`system.m4a`; the combined `audio.m4a` is best-effort and
never blocks transcription. If the capture stream dies, the coordinator
restarts it a bounded number of times into the same files before finalizing.
Buffers from an input with another format are converted to the format of the file.

`RecordingRecovery` runs at launch: manifests left in `recording`,
`transcribing`, or untranscribed `recorded` are finalized and queued for
transcription when any track is readable, otherwise marked `failed` with a
reason. One in `transcribing` that already has its note is completed without
running Whisper again. Recordings started by the running process are never touched. Recovery never deletes audio. `applicationShouldTerminate` finalizes an
active recording before logout, restart, or an installer quits the app.

Topic-based renames write a private move journal before changing either the note
or its asset directory. Library refresh completes or rolls back an interrupted
rename before exposing recordings.

`LibraryFolderWatcher` observes the output folder and `.assets`, so changes made
outside the app refresh the menu and the recordings browser. The menu's
submenus are fed from a copy in `AppState` that is frozen while a menu is open.

Transcript search uses an actor-isolated incremental index. It refreshes only
Markdown files whose size or modification date changed, removes deleted notes,
and performs matching away from the main actor with cancellation between lines.

### Transcript Agent

`TranscriptProcessing` accepts Markdown and returns processed Markdown plus a
bounded topic slug. If the agent omits the topic, the note is named from its
summary. Kiro CLI is the only supported transcript processor;
its output is validated for structure, turn identity, and bounded source-token
preservation.

Agents run after raw local Markdown is written. Topic renaming completes before
processed Markdown replaces the raw note, so any processing or rename failure
leaves a raw transcript intact.

### Destination

`RecordingDestination` validates and publishes a `RecordingExportPackage`. Packages contain the note, manifest, raw Whisper JSON, and optional audio. `PublicationService` persists attempts and errors, and `RecordingCoordinator` resumes requested incomplete publications after restart.

## Adding an Integration

### Destination

1. Implement `RecordingDestination`.
2. Validate configuration before copying data.
3. Avoid shells and interpolate no user input into command text.
4. Make retries idempotent and avoid exposing a partial final result.
5. Return actionable errors and add a local integration test where practical.

## Concurrency

Recording runs on the main actor. `RecordingBackgroundWorkController` owns
deduplication, counters, and notifications; transcription and agent processing
run one at a time on a serial dispatch queue (Whisper saturates the GPU) and
publications on a concurrent one, keeping their blocking subprocess work off
the Swift cooperative pool. `RecordingTranscriptionService` owns the local
transformation pipeline. Library scans, age-based retention, and launch
recovery run on a serial background queue, never on the main thread; age-based
retention keeps audio while an audio-including export has not succeeded. Manifest reads and writes are serialized; move journals and atomic
manifest writes provide recovery across restarts.

## Trust Model

- The macOS user and selected local output folder are trusted.
- A selected executable, Git repository and its hooks, SSH configuration, and remote server are explicit trust boundaries.
- Meeting applications and transcript contents are untrusted input.
- No destination or transcript agent is enabled by default.
