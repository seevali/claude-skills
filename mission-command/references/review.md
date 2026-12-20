# Reviewing a change someone else wrote

How a mission-command conductor reviews a change it did not write: a pull request, another agent's branch, or a fix commit pushed in answer to an earlier review. Added 2026-12-17 with version 1.7.0.

Terms used here, as in the rest of the skill: the **conductor** is the flagship session that plans and adjudicates; a **worker** is a sub-agent run under a shipped agent definition (`agents/mc-worker-*.md` for Claude Code, `agy/agents/mc-worker-*.md` for Antigravity CLI), dispatched with `scripts/mc-dispatch.sh` and landed with `scripts/mc-land.sh` (contract: `references/landing.md`; brief shape: `references/brief.md`). A **refuter** is a worker whose job is to break a claim, not to confirm it. The **base** is the branch the change targets (usually `main`); the **head** is the change.

## Why this exists

Between 2026-12-15 and 2026-12-17 this protocol reviewed PR #8 of `seevali/claude-skills`, which added Antigravity CLI (`agy`) support to this skill and was written by an agy agent. The author's suite passed at every step (187, then 203, 209, 218 tests), and its PR description reported a live end-to-end run. The review still found, across four commits, about twenty defects the author had not, and each of the first three fix commits introduced at least one new defect. Examples: a worker that finished correctly recorded as `unlanded`; a turn counter that lost counts under contention; `--mode plan` silently ignored; a reinstall that would make every hook fire twice.

The reviewer did not know agy better than its author. Its first guess about agy behaviour (that relative hook paths would resolve against the wrong folder) was wrong. What found the defects was the setup, which any model can run:

1. **The author's tests encode the author's beliefs.** Tests written from the same mental model as the code can only confirm that model. Several asserted the text of a printed command, not what the command does.
2. **Refuters must produce a failing input.** A finding without a concrete input and its wrong output is not a finding. This forces the reviewer to execute the code in states the happy path never visits.
3. **Every claim is checked against a reference.** "Unchanged" is checked against the base by diffing outputs. Claims about an external system are checked against that system, observed, not against the author's reading of it.
4. **Each fix commit is a new change.** A fixer looks at the finding; a refuter looks at the whole diff.

## The procedure

Run the steps in order. Steps 2, 4 and 5 are worker units; the conductor writes their briefs, lands them, and adjudicates.

### 1. Deterministic gate first

Check out the head in a clean worktree. Run the repository's test suite and any validators the project uses (for this repository: `bash tests/mission-command/run.sh`, `claude plugin validate`, and for agy packaging `agy plugin validate`). Record the commands and counts. Treat every sentence of the PR description that claims a result as a hypothesis to test, not as evidence.

### 2. Refute, one worker per lens

Choose two or three lenses that cover the change. For a change that adds a second code path beside an existing one, the useful split was:

- **Existing-path compatibility.** Is the old path's behaviour byte-identical? Run a differential check: the same inputs through the base's copy (`git archive <base>`) and the head's, outputs diffed byte for byte. Build the input corpus deliberately: every branch the code has (for hooks: each gauge band, the reserve, the stop gate) times hostile variants (empty input, non-JSON, missing fields, null fields). PR #8 used 90 inputs.
- **New-path invariants.** For each invariant the code exists to protect (here: the turn cap holds, the reserve admits only landing operations, the stop gate never releases an unlanded worker), construct the state that would break it: concurrency, a killed process mid-operation, oversized inputs, abnormal termination, a second caller. Run it.
- **Conventions and claims.** Version bumps, manifests and READMEs in sync, size limits, and every sentence in the docs that the code must back.

Each finding carries: `file:line`; the concrete input or state; the wrong outcome; severity (BLOCKER / MAJOR / MINOR); the demo command with its output pasted. Refuters write demos in a scratch directory and never edit the repository.

### 3. Label each finding's ground

Mark every finding, and every later "fixed" verdict, with the evidence it rests on:

- **demonstrated**: the reviewer ran it and pasted the output;
- **read**: established by reading code only;
- **assumed**: depends on how an external system behaves (a CLI's hook semantics, a payload's field names, a flag's effect) and that behaviour was not observed.

An assumed item stays open, whichever way it points. A test input built from the field names the author's code reads is circular: it checks the code against the author's own reading of the external system.

### 4. Ground the assumptions against the real system

When assumed items remain, one worker runs the real system with a **recorder**: a hook, plugin or wrapper that appends every event's raw input, working directory, process id and timestamp as one JSON line to a file, and prints nothing. Rules for that unit:

- Run in a scratch worktree outside the code under review, so path resolution is tested honestly.
- Use session-only configuration; never change the user's persistent configuration. A question that needs a persistent change is reported `blocked` with the exact change needed.
- Bound the runs (PR #8 used eight) and keep prompts trivial.
- Write one question per assumption, answered with the recorded line that settles it.
- Test what the outputs do, not only what the inputs look like: does a deny block, does a rewrite reach the model, does a terminate stop the run, and what exit code results.

Then re-run the earlier demos with recorded inputs in place of guessed ones, and relabel each finding true, false, or still open. Keep the recorder as a test fixture for the project.

### 5. Re-review every fix commit as a new change

For each commit pushed in answer to the review, dispatch a fresh refuter with the commit's diff and the previous return files (which hold the demos). It returns:

- a verdict per earlier finding (FIXED / PARTIAL / NOT FIXED / DOC ONLY), proven by re-running that finding's original demo against the new code;
- new regressions anywhere in the diff, with the same proof standard as step 2;
- the test churn: for every removed or changed assertion, whether it became stricter, moved, or was loosened. A test changed so that it passes while the tool it wraps still fails is a finding;
- the differential check from step 2, re-run.

### 6. Spot-check before reporting

The conductor confirms the two or three findings that decide the verdict against the artifacts themselves (the event file, the log line, the source condition) before reporting them. Nothing is reported on a worker's word.

## Red flags in the change's own tests

- Assertions on a printed or dry-run command string instead of the command's effect.
- A check that filters a validator's output down to the lines that pass, or discards its exit code.
- Wall-clock limits that will flake on a slow host.
- Tests that pass only when the developer's environment lacks some variable.
- New behaviour covered only on the path the author exercised (for example, the success half of a two-sided rule).

## Refuter brief

Fill in the shape from `references/brief.md`. The parts specific to a review:

```
UNIT     <id> — refute <lens> on <change> (<base>...<head>)
READ     <the diff saved to a file>; <the contract docs it must obey>; <earlier return files, for a fix commit>
DO       1. For each claim/invariant in the lens: construct a breaking input, run it, paste command + output
            → write it into the return file
         2. Differential check vs <base> where the lens claims "unchanged" → write the result
RETURN   per finding: file:line · input/state · wrong outcome · severity · ground (demonstrated/read/assumed) · demo
         per earlier finding (fix-commit review only): verdict + the re-run demo
NOT YOURS  editing the repository; changing persistent configuration; the merge decision
```

Add to the standing lines: *read-only: the return file and a scratch directory are your only writes*; *no input, no finding*; *the author's description is a hypothesis, not evidence*.

## The report

Lead with the verdict (merge / merge after named fixes / do not merge) and who it is safe for. Then: the gate results with counts; a table of findings or of per-finding verdicts; new regressions; what remains assumed and what would settle it; paths to the evidence. Post nothing to the forge unless the user asks.
