# Kiro Transcript Processing

MeetScribe supports Kiro CLI as its only transcript agent. Processing remains
optional; disabling Kiro keeps the local Whisper transcript unchanged.

## Output Contract

The required first line is:

```markdown
<!-- topic: lowercase-topic-slug -->
```

It is removed before the note is saved and renames the note. If Kiro omits the
topic or returns an invalid topic, MeetScribe accepts an otherwise safe cleaned
transcript and names the note from its summary, or from the raw Whisper text
when the summary has no usable topic. The remaining output must:

- Preserve YAML frontmatter and the metadata comment exactly; if only those were
  edited, MeetScribe puts the originals back
- Add `## Summary` before `## Transcript`
- Optionally add `## Decisions` and `## Action items` lists between them, only for
  what the meeting explicitly settled or assigned
- Preserve every timestamp and `**Me:**` / `**Them:**` turn marker in order
- Preserve enough recognizable source words in every non-empty turn and at
  least 85% of the transcript tokens overall
- Avoid expanding the transcript body beyond the bounded validation allowance

Example:

```markdown
<!-- topic: project-review -->
---
date: 2026-08-20
attendees: []
tags: [meeting, transcript]
---

## Summary
The team reviewed the project.

## Decisions
- Ship on Thursday.

## Action items
- Me: write the rollback steps, by Wednesday

## Transcript
[00:00:03] **Me:** Welcome.

<!-- meetscribe: app=zoom, duration=00:10:00, model=example, cleaned=false, processor=none -->
```

Topic slugs are limited to three words and 64 UTF-8 bytes. When timestamps and
speaker markers still match but the agent omits too much content, MeetScribe
restores only the affected turn bodies from the raw local transcript and runs
the complete validation again. This deterministic repair is local and does not
send the transcript to the agent a second time. Structurally unsafe or
excessively expanded output is still rejected; after one failed corrective
retry, MeetScribe keeps the raw local transcript and reports the failure. A
missing topic alone does not trigger another Kiro request.

A failed agent run is retried automatically at launch and then every hour, up
to five times per recording each launch and never once its manifest records 25
attempts (each capacity backoff counts as one), so an expired login or a short outage
does not leave the note unprocessed until someone retries it by hand. The
stored error keeps the end of the agent's stderr without informational log
lines, so the line that explains the failure survives long startup output.

## Kiro CLI Adapter

The Kiro adapter invokes the local CLI in non-interactive mode with:

- A temporary workspace-scoped agent
- No tools or MCP servers in that agent
- Restricted environment variables
- Output framing and ANSI control sequences removed before validation
- The temporary local Kiro session deleted after each attempt

MeetScribe delivers the request and complete transcript over stdin so sensitive
meeting content does not appear in process arguments. Authentication and model
selection remain owned by the user's Kiro installation.

MeetScribe repairs bounded content loss from the raw local transcript and
rejects output whose structure cannot be restored safely.

## Automatic Capacity Retries

MeetScribe retries Kiro automatically when the CLI reports an explicit transient
capacity or service condition, including throttling, HTTP 429, overloaded or
capacity responses, Retry-After, temporary unavailability, and HTTP
500/502/503/504. It makes at most three retries after 5, 20, and 60 seconds, for
four total attempts. Every invocation is included in the manifest attempt count.

Authentication, configuration, missing executable, unsafe output, and session
cleanup failures do not use this backoff. A generic Kiro timeout is also not
retried because one attempt already lasts up to 5 minutes, or 15 minutes for a
long transcript. Structural contract failures retain their separate single
corrective retry.
