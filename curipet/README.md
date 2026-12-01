# Curipet voice model configuration

`OPENAI_TRANSCRIBE_MODEL` and `OPENAI_REPORT_MODEL` are optional overrides. With
both unset or blank, the app selects its own defaults. The combined app release
from Curipet #400 uses `gpt-transcribe` for clinician dictation, `whisper-1` for
owner voice notes, and `gpt-6.2-astra` for report generation. A nonblank
transcription override applies to both clinician and owner audio.

The compose file passes these overrides through without adding legacy defaults.
It does not clear values already saved in Dockhand. To adopt the app defaults,
clear old explicit `whisper-1` / `gpt-4o-mini` overrides in the app stack's
configuration and restart it. Preserve intentionally selected overrides.

The app also needs a working server-side `OPENAI_API_KEY`. Keep it in the stack's
secure configuration. Verify a synthetic recording and inspect the resulting
draft's ASR/report model identifiers; do not print the key. A healthy app or an
enabled dictation status does not prove that the provider accepts the account
or that the transcription is clinically accurate.

Deploy the matching API image before the app image. The combined release uses
CuripetAPI #71 and Curipet #400; migration history and clinical rollout checks
are documented in Curipet's `docs/faithful-dictation/operations-and-release.md`.
