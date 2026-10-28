# Reading implementation evidence

Date: 2026-10-27. Executor: reading agent. Working branch: `feature/implementation`; final commit recorded by integration lead.

| Layer | Check | Result | Evidence |
| --- | --- | --- | --- |
| L1 | Standard CRC32 vector; immutable EPUB path; cache/offline reuse; anonymous-only chapter requests | PASS | `spec/unit/reading_spec.lua` |
| L1 | Resumable jobs, repeated selection deduplication, explicit refresh generations, once-per-chapter refresh | PASS | Same suite |
| L1 | Retry-After cannot be bypassed by manual resume; old-account tasks cannot be fetched, resumed, paused, cancelled, or committed into a different account | PASS | Same suite |
| L1 | External chapter cannot disappear from a supposedly complete full-book export | PASS | Same suite |
| L1 | Missing image transport blocks completion; valid 1x1 GIF packed; oversized GIF rejected | PASS | Same suite |
| L1 | Restore/layout/automatic jump/suspend produce no reading intent; actual movement+dwell does | PASS | Deterministic fake event clock in same suite |
| L1 | Same-chapter exact pointer updates; cross-chapter rereading; same pointer across different EPUBs increments sequence | PASS | Same suite |
| L1 | Unchanged content+validated native pointer migrates; changed content falls back to chapter start with visible notice | PASS | Injected document/TOC test, not an engine acceptance claim |
| L1 | 2×2 MiB file-backed chapters written through streaming ZIP | PASS | `.work/test-reading/run-1793128994-3515/streamed.epub` |
| L1 | ZIP CRC, first uncompressed mimetype, XML parsing, OPF manifest/spine references | PASS | `python3 spec/unit/reading_epub_test.py` |
| Static | LuaJIT syntax/global/unused warnings for five reading/worker modules | PASS | `luacheck ... --std luajit --no-max-line-length`: 0 warnings / 0 errors |
| Source API | ReaderUI, ReaderRolling, ReaderToc, Trapper fixed official source | PASS | `docs/reader-api.md` references; source snapshots under ignored `.work/api` |
| L1 | Actual main composition rejects deferred reading callbacks after account/session switch | PASS | `spec/unit/reading_main_guard_spec.lua` loads actual main with minimal UI ports |
| L3 | Real plugin mock roundtrip, three-chapter native TOC mapping, logical XPointer reopen | PASS (integration agent) | `.work/roundtrip-1793129172-606`; see environment evidence for authoritative log |
| EPUB | EPUBCheck 5.2.1 + Java 21, five generated books including GIF and 4 MiB streaming export | PASS (integration agent) | All five: 0 fatal / 0 errors / 0 warnings; separate integration log |
| L3+ | PluginLoader/co-install/UI/subprocess cancellation | See integration evidence | Environment agent runs these separately; local tests do not imply additional success |
| L5 | Real ESJ writing and no-side-effect download | BLOCKED | No private credentials supplied to this agent; capability remains gated |
| L6 | Kindle exact restoration, memory/latency, sleep/wake, website readback | NOT_RUN | No target Kindle supplied to this agent |

Commands executed in Ubuntu-24.04 via WSL:

```sh
cd /mnt/e/aigent/esjzone.koplugin
luajit .work/reading-run.lua
python3 spec/unit/reading_epub_test.py
luacheck esjzone/infra/epub.lua esjzone/services/reading.lua esjzone/services/download.lua esjzone/koreader/reader_port.lua esjzone/koreader/worker.lua --std luajit --no-max-line-length
```

`.work/reading-run.lua` is an untracked convenience harness that invokes the same returned test suite with a minimal `t.test` function. The maintained `scripts/test-unit.sh` runs the suite using the shared runner. Tests use only invented text, localhost-independent fake services, and a synthetic image; no real accounts or novels.
