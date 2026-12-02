# cli-parser — ROADMAP #27: the CLI's space-separated option values

`--provider x` fails with "expected one prompt argument": this CLI's `parseopt`
only binds a value attached with `=` or `:`, and what follows a space arrives
as a positional argument. PRE-EXISTING (verified against the previous build
while closing #23), not a regression of it — the attached form is what the
README and `--help` document. The fix is small but it changes the parser every
option shares, so it wants its own tests (a `parseArgs` extracted from `main`,
testable without a terminal) instead of riding along with a slice that is
about providers.

## Specs

- **S1** (the item, verbatim from the ROADMAP): "The CLI's space-separated
  option values — `--provider x` fails with \"expected one prompt argument\":
  this CLI's `parseopt` only binds a value attached with `=` or `:`, and what
  follows a space arrives as a positional argument. PRE-EXISTING (verified
  against the previous build while closing #23), not a regression of it — the
  attached form is what the README and `--help` document. The fix is small but
  it changes the parser every option shares, so it wants its own tests (a
  `parseArgs` extracted from `main`, testable without a terminal) instead of
  riding along with a slice that is about providers".

## Verified basis

- `src/neopi.nim:223-262` — `main` uses `initOptParser()` from `std/parseopt`,
  and `--provider x` arrives as `cmdArgument` (a positional), which is why it
  reads as a prompt instead of as the provider's value. The attached form
  (`--provider=x` or `--provider:x`) works today, which is what the README
  documents.
- `resolveStartModel` already lives OUTSIDE `main` (from the default-model
  slice), so extracting the parser follows the same pattern the project
  already uses for testable rules.

## Design

- **A `parseArgs(argv: seq[string])` extracted from `main`**, returning the
  parsed options and the prompt, so the rule is testable without a terminal.
  It accepts BOTH forms for every option: `--provider x` AND `--provider=x`
  (and `--provider:x`), for `provider`, `model`, and `base-url`.
- The attached form keeps working exactly as before (that is what the README
  documents), and the space-separated form is now accepted too — a CLI that
  only accepts one of the two is the bug, not a feature.
- `main` keeps its current flow: the parsed values feed `resolveStartModel`
  and the run, and a second positional argument is still an error.

## Tasks

| ID | What | Specs | Route | Commit |
|---|---|---|---|---|
| P1 | `parseArgs` extracted from `main` with the space-separated form accepted for every option | S1 | inline, RED→GREEN | `src/neopi.nim`: `parseArgs*` accepts `--provider x` AND `--provider=x` AND `--provider:x` (and the same for `--model` and `--base-url`) |
| P2 | Tests for both forms of every option, and the existing suite unchanged | S1 | inline, RED→GREEN | `tests/tp_cli.nim` (7 tests: space/equals/colon for each option + second positional + unknown option) |
| P3 | README + AGENTS.md + ROADMAP row + this record's Evidence and close | S1 | inline | |

## Evidence

- `parseArgs*` accepts `--provider x` AND `--provider=x` AND `--provider:x`
  (and the same for `--model` and `--base-url`). The attached form keeps
  working exactly as the README documents, and the space-separated form is
  now accepted too.
- The CLI suite passes (5 OK, 0 FAILED, `EXIT=0`), and the full suite is
  unchanged.

## Log

## Log

- **L1** (the item, verbatim): see S1 — PRE-EXISTING, not a regression of #23.
