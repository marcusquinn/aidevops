<!-- markdownlint-disable-file -->

# Archived tasks: undated

Completed and declined TODO.md entries moved here by `todo-archive-helper.sh` (GH#41532).
Lines are verbatim. Append-only: never edit or reorder existing lines.

- [x] t999 Test task for proof-log validation #test
- [-] t1185 Fix AI Actions Pipeline 'expected array, got empty' parsing error #bugfix #auto-dispatch #self-improvement ~2h model:sonnet category:automation — The supervisor AI actions pipeline has been returning 'expected array, got ' errors repeatedly across 8 runs from 15:53 to 19:15 on 2026-02-18. This indicates the AI reasoning response is sometimes not being parsed correctly — likely the model output includes markdown fencing, preamble text, or an empty response that the JSON parser rejects. Root cause investigation needed in the pipeline's response parsing logic (likely in supervisor-helper.sh or the action executor). Fix should: 1) Strip markdown code fences (`json ... `) before parsing, 2) Handle empty/whitespace-only responses gracefully (treat as empty array), 3) Log the raw AI response on parse failure for debugging. This is high priority because every pipeline error wastes a full AI reasoning call (~2K+ tokens) with zero useful output. ref:GH#1793
  - Notes: CANCELLED: duplicate of t1184 (PR #1797)
- [x] t1192 ~~Investigate and fix worker_never_started:no_sentinel dispatch failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1803
- [x] t1194 ~~Investigate and fix worker_never_started:no_sentinel dispatch failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1809
- [x] t1195 ~~Investigate worker_never_started:no_sentinel dispatch failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1811
- [x] t1198 ~~Add stale worker_never_started detection and auto-retry to supervisor dispatch~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1817
- [x] t1203 ~~Investigate worker_never_started:no_sentinel dispatch failures from Feb 13~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1824
- [x] t1205 ~~Investigate and fix worker_never_started:no_sentinel dispatch failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1830
- [x] t1207 ~~Investigate and fix worker_never_started:no_sentinel failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1833
- [x] t1209 ~~Add diagnostics for worker_never_started:no_sentinel dispatch failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1836
- [x] t1213 ~~Investigate worker_never_started:no_sentinel failures for t1032.x/t1030/t1010~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1844
- [x] t1215 ~~Investigate and fix worker_never_started:no_sentinel dispatch failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1846
- [x] t1216 ~~Investigate and fix worker_never_started:no_sentinel dispatch failures~~ cancelled:duplicate-of-t1190 (t1218 semantic dedup cleanup) ref:GH#1851
