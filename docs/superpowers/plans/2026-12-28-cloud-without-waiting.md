# Cloud Without Waiting Implementation Plan

**Goal:** No action in a cloud session holds up the editor.

**Architecture:** `remote.lua` lays expected changes over a machine's state.
`client.lua` runs actions one after another per machine and takes back what
fails. Views use callbacks, or `remote.background`, where they waited.

**Spec:** docs/superpowers/specs/2026-12-28-cloud-without-waiting-design.md

## Interfaces

- `remote.wake(name)`: connect, unless it just failed.
- `remote.assume(name, change) -> undo`: `change(state)` runs on the translated copy.
- `remote.later(name, method, params, callback(reply))`: a call without waiting.
- `remote.background(fn)`: run `fn` as a coroutine; an error becomes a message.
- `remote.saved(id)`, `remote.keep(id, data)`: a conversation's copy on disk.
- `client.later(method, params, done(result, err, details))`: no order, no expectation.
- `client.act(method, params, done, prepare(params)) -> id`: in order, shown at once.
  `id` is the stand-in session of a `start`.

## Tasks

Each one: failing test in `tests/remote_test.lua`, code, tests, commit.

1. Wake on typing and on `C`; not again at every key while unreachable.
2. `assume`, `later`, `act`; settings, names, pins and answers use them.
3. Sending: in order, with attachments; returned on failure.
4. New sessions: a stand-in until the machine names the real one.
5. Conversations kept here; `run` and `cursor` in `watch`; overlaps skipped.
6. Changes, search, files and terminals open at once.
7. README; every test; a check in the real UI against a slow machine.

## Review focus

- Messages sent quickly, one with an attachment: they arrive in order.
- A failure while more was typed: both texts are kept.
- Going elsewhere before the machine answers: nobody is pulled back.
- The background process there restarted: the kept copy is replaced, not mixed.
- A connection lost after sending: the message says that it may have arrived.
