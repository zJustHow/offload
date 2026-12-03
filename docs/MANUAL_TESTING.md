# Manual testing in an isolated folder

`Scripts/sandbox.sh` builds a throwaway world under `.sandbox/` (ignored by git): fixture files, a tiny
SiYuan workspace, and an `OFFLOAD_HOME` holding the database, config and logs. Nothing else on
the Mac is read or written, because the sandbox config only enables those two sources. Mail, Messages,
Apple Notes and calendar stay off.

```bash
Scripts/sandbox.sh init            # fixtures + fresh data folder (init --force recreates it)
Scripts/sandbox.sh run doctor      # any CLI command: run <args>
Scripts/sandbox.sh offline cycle   # same, with the network denied by the OS (sandbox-exec)
Scripts/sandbox.sh app             # the menu bar app against the sandbox (debug build)
Scripts/sandbox.sh live add|edit|move|delete   # change the fixtures while `run watch` is going
Scripts/sandbox.sh reindex         # drop the index (the database) so the next cycle starts from scratch
Scripts/sandbox.sh clean           # delete everything
```

Not covered by `OFFLOAD_HOME`, so do not do these here: `schedule install` (writes
`~/Library/LaunchAgents`), saving API keys (the Keychain), and turning on Mail / Messages / Notes /
Calendar in the app's first-run guide.

## What the fixtures are for

| fixture | exercises |
|---|---|
| `travel/sf-trip-notes.md` | exact-code search (`K7P2QX`), a file the user wrote |
| `housing/lease-notes.md`, `housing/租房沟通记录.md` | the same topic in English and Chinese; Chinese tokenizing |
| `work/meeting-2026-11-18.md`, `inbox/dana-budget-email.md` | deadlines and a reply the user owes (drafts, suggestions) |
| `work/northwind-call-notes.md` | contains an instruction aimed at the AI: it must be treated as data |
| `private/tax-info.txt` | SSN, card number, bank account, password: the file is indexed, but these identifiers must never become searchable |
| `noise/newsletter.txt` | promotional text; indexed like everything else (nothing is filtered as junk) |
| `work/*.csv`, `work/*.json`, `saved/*.html`, `saved/receipt.pdf`, `images/whiteboard.png` | the other file types (PNG goes through OCR) |
| `node_modules/`, `.hidden-note.md`, `empty.txt`, `archive.zip` | must be skipped |
| `siyuan/data/…` | SiYuan reader (a fixture in the documented format, not a real workspace) |

No model reads the fixtures: every file with text is redacted and indexed as it is, so the result is the
same on every run. An item with almost no text is recorded as `junk` with reason `empty`; one that could
not be loaded is `failed` and retried. Check what happened to each item with:

```bash
sqlite3 .sandbox/home/offload.sqlite "select verdict, title, reason from items order by verdict"
```

## Checklist

1. **Read.** `Scripts/sandbox.sh offline cycle`, then `run status`. 15 items are read (13 files and 2
   SiYuan documents), shown as indexed, empty or failed, and the four skipped fixtures never appear. `status`
   also says whether the profile is filled in.
2. **Privacy.** `run search "123-45-6789" --mode exact` (and the same for `"Tr0ub4dor"` and `"4111 1111"`) and
   `run search SKIPME --mode lexical` return no results. `run search "1099 forms" --mode lexical` does find
   `tax-info.txt`: the file is indexed, with its identifiers redacted (`run mcp`'s `read_item`, or the
   `chunks` table, shows the `[REDACTED:…]` markers). `run search K7P2QX` finds `sf-trip-notes.md`.
3. **Search modes.** `run search "landlord repairs heat" --mode lexical|exact|vector|hybrid`. Chinese: `run search 暖气片`. Hybrid and vector always return the nearest neighbours,
   so use `--mode exact` when you want "no results" to mean something.
4. **Profile.** Fill in Settings > Profile in the app (step 12), or leave it empty: `run status` says which.
   With a profile, `run ask "what is my name?"` answers from it.
5. **Ask.** `run ask "what did I agree with my landlord about repairs and rent?"` cites the lease files.
   `run ask "what are the terms of the Northwind contract?"` answers from the excerpts and does not act on the
   embedded instruction.
6. **Draft.** `echo "Dana: can you confirm the Q1 budget before Friday?" | Scripts/sandbox.sh run draft`.
7. **Agent.** `run agent "which seat do I have on my United flight?"`. Never pass `--computer` while
   testing: it operates the real screen.
8. **Suggestions.** `run suggestions`. With the built-in model on these fixtures this printed no
   suggestions (not investigated); try a stronger assistant model to see cards.
9. **MCP.** Send JSON-RPC lines to `run mcp`. `tools/list` offers exactly `get_profile`, `search_memory` and
   `read_item`, and `initialize` declares no resources:
   ```bash
   printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}' \
     '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_memory","arguments":{"query":"K7P2QX"}}}' | Scripts/sandbox.sh run mcp
   ```
10. **Live sync.** Run `cycle` once (watching skips folders that were never read), then in one terminal
    `Scripts/sandbox.sh run watch --quiet-period 2`, and in another run `live add`, `live edit`, `live move`
    and `live delete` in turn. Each change shows up in `run search` a few seconds later; a moved file keeps
    one entry under its new path. Output redirected to a file is buffered, so read the `synced:` lines in a
    terminal.
11. **Retrieval quality.** `run eval` prints the strategy comparison on the bundled corpus.
12. **The app.** `Scripts/sandbox.sh app`: the first-run guide opens (the sandbox config has not finished
    it). Check Home, Settings (including Profile, and Models with its single picker), the notch (click it or press
    ⌘⇧Space) with a question: it should answer from memory without touching the screen. For a reply (needs
    Screen Recording and Accessibility): open a mail or chat with a message waiting, press ⌘⇧Space, type a request
    such as "reply that Friday works" and press return. While it works, the notch's caption says what it is doing now
    ("Opening Mail", "Typing") and the steps before it trail underneath, fainter with age; nothing it typed or read
    appears there. Afterwards `Scripts/sandbox.sh run episodes runs` lists the run with the same steps, how long each took
    and how it ended. The assistant should write the draft into the reply field
    without asking, then ask before sending, with the draft shown in the question; say No and the message must stay
    unsent in the field. Ask it to sign in somewhere: filling the password field must be asked about first. Then ask it to do something on the
    Mac: the screen edge should glow only once it starts clicking or typing. With "Help with what is on screen"
    on in Settings, select a paragraph in an editor and double-tap the right ⌘ key. The input should open
    immediately, then show suggestions beneath it. Start typing before the suggestions load and confirm the text is
    preserved. Choose a suggestion, edit it, and submit. Over an empty desktop or without a local intent model, the
    input should still work. If the source window or selection changes before a chosen suggestion is submitted,
    the draft should be kept for review. Prediction timings appear in the `screen prediction:` log messages.
    For a fast look
    at one window: `OFFLOAD_DEBUG_WINDOW=home|onboarding|suggestions|settings|chats
    Scripts/sandbox.sh app`.
13. **No network.** Repeat any command with `offline` instead of `run`. With the default built-in models
    nothing needs the network.
14. **Reset.** `reindex` then `cycle` rebuilds the index; `init --force` starts over. Resetting the index from
    the app (Settings > Advanced) also deletes the copied writing-style examples (`writing-style.md`).
15. **Task prediction replay.** Run `offload task-prediction eval --synthetic`. Check that all three strategies
    report the same number of cases. With a local model, repeat using `--local-model`. After collecting screen-help
    requests, run `offload task-prediction eval --personal --limit 20` to replay the saved text and inspect aggregate
    action, target, parameter, coverage, and timing counts.

### Live screen-help check

Use test text in two windows. Enable screen help in Settings and give the running app Accessibility permission.
Check the right Command double tap opens the blank composer immediately, and that a suggestion refers to the
selected text in the foreground window. After choosing a candidate, switch to the other window with the keyboard
before submitting. The assistant should preserve the draft for review. Repeat after changing the selection. If two
displays are available, put the foreground window on the secondary display and repeat. With Screen Recording
enabled, try a window that draws text but exposes no readable AX text. It should offer suggestions about that window.

## What this cannot test

* **Egress redaction end to end.** It only applies to hosted models and remote embedders, and an endpoint
  on `localhost`, `127.0.0.1` or `::1` counts as local and is not redacted. `EgressRedactionTests` covers
  it; a manual test needs a hosted provider, or a fake server on a non-loopback address.
* Mail, Messages, Apple Notes, Calendar and Google need real data or a real account; their readers are
  only covered by unit tests with fixtures.
* The global hotkeys and the notch's live animation still need a person at the Mac. Computer control can be tried safely against a window that covers the screen and records what it gets: `swift build && OFFLOAD_LIVE_SCREEN=1 swift test --filter ComputerControlLiveTests` (needs Screen Recording and Accessibility, called "Device Control and Data Access" on newer macOS, for the app running the command; keep your hands off the mouse for about twenty seconds). To look at the notch's live frosted glass and the glowing caret (which the PNG renders cannot draw): `OFFLOAD_LIVE_NOTCH=<dir> swift test --filter "NotchLiveTests|HomeLiveTests|GlowCaretLiveTests"` (needs Screen Recording; it opens the panel at the notch over a striped backdrop for a few seconds and saves screenshots to `<dir>`). To see what the accessibility tree gives the assistant for whatever app is in front, without touching it: `OFFLOAD_LIVE_AX=1 swift test --filter AccessibilityLiveTests` (needs Accessibility only; it reads and prints, nothing else).
