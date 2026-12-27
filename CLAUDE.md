# CLAUDE.md

Rules for coding assistants working in this repository.

## Purpose

An iPhone app sends photo originals over Wi-Fi to a Python program on the user's own PC, replaces the photos on the phone with
smaller copies and deletes the originals from the phone. After that, the PC has the only originals, so a mistake here can
destroy photos for good. When something isn't certain, keep the original.

The Android app only backs up: it never changes or deletes anything in the photo library.

## Before you change anything

- Read `docs/design.md`. It keeps the decisions that protect the photos. If you change one, change the page.
- `docs/protocol.md` is the contract between the phone and the PC. Change it together with both programs.
- The reasons for earlier decisions are in `docs/design.md` and in the tests. Read the tests of the code you change.

## Rules

- No comments or docstrings. Only marks that a tool reads stay, such as `# noqa`. Use clear names instead.
  Leave files that Flutter, Xcode or mise write as they are.
- The reason for a change goes into the commit message, and what the code should do goes into tests.
- `packages/optimg_core/` doesn't depend on Flutter.
- Tests use only photos they made themselves. Never change or delete a user's own photos, on a phone, a simulator or a PC.
- `mise run test-ios <UDID>` replaces every photo in the simulator it is given. Use a simulator kept for tests.
- `mise run test-android` borrows an emulator with `emu`, or uses the emulator whose serial it is given. Never give `adb` a
  command without a serial: a real phone may be connected.
- Run `mise run lint` and `mise run test` before a commit. Both must pass. `mise tasks` lists the other commands.

## Texts for users

Short, plain English:

- If the user manages without a text, delete it. Keep what can't be undone, what the user must do so as not to lose photos,
  limits, and results.
- An error says what happened and the single next step, if there is one.
- A confirmation is a question plus the consequence that can't be undone. Buttons are verbs.
- Sentence case, simple words, no exclamation marks, no "please", no "successfully", no invented terms.
- Use Apple's names, such as Recently Deleted and Live Photo. The phone, the PC and the README use the same words: "originals",
  "smaller copies", "storage folder", "PC".
