# resume-test-isolation — ROADMAP #31: the `/resume` test that fails with a fresh TMPDIR

The independent verification of #16 found that `tests/tp_tui.nim`'s
"resumeSession::/resume narrows the sessions as the composer is typed into"
FAILS with a FRESH `TMPDIR` and passes with the long-lived `$HOME/tmp-nim`,
and that it failed the same way at baseline `ec3d661` — so it is not a slice's
regression: the test's own isolation is weak. This slice fixes it.

## Specs

- **S1** (the item, verbatim from the ROADMAP): "`tests/tp_tui.nim`'s
  \"resumeSession::/resume narrows the sessions as the composer is typed into\"
  FAILS with a FRESH `TMPDIR`, and it failed the same way at baseline
  `ec3d661` — so it is not a slice's regression: the test's own isolation is
  weak and a long-lived `$HOME/tmp-nim` hides it (a false green on a clean
  machine or in CI). Reproduce: `TMPDIR=$(mktemp -d) ./build/tp_all
  'resumeSession::/resume narrows the sessions as the composer is typed into'`
  reports `st.menu.items.len was 2` after the filter. Found by #16's
  independent verification (T5); the user's call was to note it here and review
  it later".

## Verified basis

- **The test wrote its sessions in the WORKSPACE-LOCAL dir**
  (`root/.neopi/sessions/run-1.jsonl`, `run-2.jsonl`), and `listSessions`
  reads ONLY the GLOBAL dir now (#26, and the compatibility layer was dropped
  in `d426e53`). So with a fresh `TMPDIR` the global dir has no sessions at
  all, `openResume` opens nothing, and `st.menu` is nil — which is exactly the
  SIGSEGV the reproduction showed (`st.menu.items.len`).
- With a long-lived `$HOME/tmp-nim` the global dir can carry sessions from
  earlier runs, which is why the test used to pass there and why it is a FALSE
  green rather than a real one.
- `openResume` with zero sessions is NOT a bug: it reports `"no sessions to
  resume"` on the status line instead of crashing. The crash was the TEST
  assuming a menu existed after writing sessions in the wrong place.
- **The suite run then showed TWO more isolation defects**: the packaging test
  left `NEOPI_RUNTIME_DIR` pointing at a directory it deletes in its own
  `finally` (so every later test's `loadRuntime` fails with
  `runtime entry not found`), and the other `listSessions` tests also wrote in
  the workspace-local dir instead of the global home. Both are the SAME class:
  tests that set up state the code no longer reads, or that poison the
  environment for the next test.
- **The completion test was the same class too**: it wrote the session in the
  workspace-local dir, so the completed `/resume` opened nothing and
  `st.menu` was nil.
- **The composer-keys test was the same class too**: it wrote the session in
  the workspace-local dir, so the completed `/resume` opened nothing and
  `st.menu` was nil.
- **The `/new` test was the same class too**: it wrote the session in the
  workspace-local dir, so the completed `/resume` opened nothing and
  `st.menu` was nil.
- **The `/new` test's PATH assertion was the same class too**: it expected
  `st.sess.path.startsWith(root / ".neopi" / "sessions")`, which is the OLD
  workspace-local path; the fresh session now lives in the global home, so the
  assertion must use `sessionsDir(root)`.

## Tasks

| ID | What | Specs | Route | Commit |
|---|---|---|---|---|
| R1 | The test writes sessions in `sessionsDir(root)` instead of the workspace-local dir, and the gate runs with both a fresh and a long-lived TMPDIR | S1 | inline, RED→GREEN | `fix(tests): the resume and session-list tests write in the global home` |
| R2 | The packaging test restores `NEOPI_RUNTIME_DIR` in its `finally` (it was poisoning every later test) | S1 | inline, RED→GREEN | `fix(tests): the packaging test restores the runtime-dir override` |
| R3 | The other session-writing tests (`listSessions`, the completion test) write in the global home too | S1 | inline, RED→GREEN | `fix(tests): the other session-writing tests use the global home too` |
| R4 | The `/new` test's PATH assertion uses `sessionsDir(root)` instead of the old workspace-local path | S1 | inline, RED→GREEN | `fix(tests): the /new test's path assertion uses the global home too` |
| R5 | Docs: README + AGENTS.md + ROADMAP row + this record's Evidence and close | S1 | inline | `docs(resume-test-isolation): #31 leaves Remaining — the tests write in the global home` |

## Evidence

The gate ran with `PATH="$HOME/.local/share/grabnim/current/bin:$PATH"` and
`TMPDIR="$HOME/tmp-nim"`.

- **R1** — the test writes sessions in `sessionsDir(root)` instead of the
  workspace-local dir, and the gate runs with both a fresh and a long-lived
  TMPDIR. The reproduction that used to show `SIGSEGV: Illegal storage access`
  now shows `1 OK, 0 FAILED` with both.
- **R2** — the packaging test restores `NEOPI_RUNTIME_DIR` in its `finally`
  (it was poisoning every later test with `runtime entry not found`).
- **R3** — the other session-writing tests (`listSessions`, the completion
  test) write in the global home too.
- **R4** — the `/new` test's PATH assertion uses `sessionsDir(root)` instead of
  the old workspace-local path.
- **The full gate** — 292/292 OK with BOTH a fresh TMPDIR and the long-lived
  one (`FRESH_EXIT=0`, `LONG_EXIT=0`).

## Log

## Design

- **The test writes sessions in the GLOBAL home** (`sessionsDir(root)`), which
  is where `listSessions` reads them from. That is the whole fix: the test now
  sets up the state the code actually reads, instead of relying on a long-lived
  directory that happened to have something in it.
- No production change is needed: the code's zero-session case already reports
  instead of crashing.

## Tasks

| ID | What | Specs | Route | Commit |
|---|---|---|---|---|
| R1 | The test writes sessions in `sessionsDir(root)` instead of the workspace-local dir, and the gate runs with both a fresh and a long-lived TMPDIR | S1 | inline, RED→GREEN | |

## Log

- **L1** (the item, verbatim): see S1 — found by #16's independent verification
  (T5); the user's call was to note it here and review it later.
