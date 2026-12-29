# Cloud sessions without waiting

Status: approved in conversation 2026-12-28.

**Why.** Almost every action in a cloud session froze all of avi, local sessions
included, until the machine answered. Measured on a real machine: 4.3 s for the
first connection while it sleeps, 0.3 s once awake, and 24 ms for a round trip.
So the waits come from waking the machine while holding up the editor. Going to
a cloud session also fetched its whole conversation again, every time.

**What.**

1. *Wake it early.* Starting to type in a cloud chat, or `C`, connects.
2. *Act at once.* Sending, approving, renaming, pinning, and changing the model
   show immediately and finish in the background. The chat says nothing about
   connecting. Messages arrive in the order they were sent. If one fails, it is
   taken back: a message returns to the box, above anything typed since, with
   its attachments and the error.
3. *Keep conversations here.* The last copy of a cloud conversation is shown at
   once, and only what is new is fetched.
4. *Loading states.* Changes, file search, files and terminals open at once and
   fill in.

## Approaches

1. **Show the expected result over the machine's last known state (chosen).**
   One list of expected changes per machine; the sidebar and the chat need not
   know about them.
2. Marking pending things in each view. Every view would need its own version.
3. Staying connected longer. It hides less, and costs money.

## Rules

- What is expected is never saved as the machine's state.
- Nothing that was typed is lost, whatever fails.
- A message that may have arrived says so, so that it is not sent twice.
- The machine still sleeps after two quiet minutes. The cloud is dim then.
- An unreachable machine is not tried again at every key.
- Sessions on this computer behave as before.

## Still waits

Saving a file (`:w`) waits for the machine: quitting must not lose it.
