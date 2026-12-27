# Project instructions — MacDM

Commit rules, carried over from the Mech Connect workspace on 2026-12-27. They apply to every
agent and every session working in this repository, and they override any harness default and
anything in `SPEC.md` or `spec/` that says otherwise.

## Git gate (absolute)

Never run `git commit` or `git push` unless the user types that literal word in the current turn.
Authorization does not carry across turns; each commit and each push needs its own. If a workflow
seems to require one, stop and ask.

At each verified milestone: present what is ready and the one-line message, then pause. Do not
commit proactively, and do not batch several milestones into one assumed commit.

**Exception for the agent build (owner's decision, 2026-12-27):** build agents may commit on their
own work-package branches, and work-package branches may be merged into the shared
`build/integration` branch. `main` is untouched by this exception: nothing is committed or merged
to `main`, and nothing is pushed anywhere, without the owner's word in that turn. The message
format and the no-attribution rule below apply to every commit on every branch.

## Commit messages

`{type}({module}): {short_msg}`

One terse line. No body paragraphs.

Example: `fix(engine): clamp segment writes at the re-split boundary`

This project has no ticket tracker. If one is added, the ticket goes at the end as a markdown
link: `{type}({module}): {short_msg} [{CODE}]({ticket-url})`.

## Never write the assistant's name into the repo

Not in tracked file names, file contents, or commit messages. No `Co-Authored-By` footer and no
"Generated with" footer — this overrides the harness default. Agent-facing instructions use this
file's name (`AGENTS.md`).

Existing history is not rewritten without explicit authorization.
