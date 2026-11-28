# Manual testing in an isolated folder

`Scripts/sandbox.sh` builds a throwaway world under `.sandbox/` (ignored by git): fixture files, a tiny
SiYuan workspace, and an `OFFLOAD_HOME` holding the database, config and knowledge base. Nothing else on
the Mac is read or written, because the sandbox config only enables those two sources. Mail, Messages,
Apple Notes and calendar stay off.

```bash
Scripts/sandbox.sh init            # fixtures + fresh data folder (init --force recreates it)
Scripts/sandbox.sh run doctor      # any CLI command: run <args>
Scripts/sandbox.sh offline cycle   # same, with the network denied by the OS (sandbox-exec)
Scripts/sandbox.sh app             # the menu bar app against the sandbox (debug build)
Scripts/sandbox.sh live add|edit|move|delete   # change the fixtures while `run watch` is going
Scripts/sandbox.sh reindex         # drop the index, keep the notes
Scripts/sandbox.sh clean           # delete everything
```

Not covered by `OFFLOAD_HOME`, so do not do these here: `schedule install` (writes
`~/Library/LaunchAgents`), saving API keys (the Keychain), and turning on Mail / Messages / Notes /
Calendar in the app's first-run guide.

## What the fixtures are for

| fixture | exercises |
|---|---|
| `travel/sf-trip-notes.md` | exact-code search (`K7P2QX`), a note the user wrote |
| `housing/lease-notes.md`, `housing/租房沟通记录.md` | notes merged into `Home/Apartment.md`; Chinese tokenizing |
| `work/meeting-2026-11-18.md`, `inbox/dana-budget-email.md` | deadlines and a reply the user owes (drafts, suggestions) |
| `work/northwind-call-notes.md` | contains an instruction aimed at the AI: it must be treated as data |
| `private/tax-info.txt` | SSN, card number, bank account, password: must never become searchable |
| `noise/newsletter.txt` | junk |
| `work/*.csv`, `work/*.json`, `saved/*.html`, `saved/receipt.pdf`, `images/whiteboard.png` | the other file types (PNG goes through OCR) |
| `node_modules/`, `.hidden-note.md`, `empty.txt`, `archive.zip` | must be skipped |
| `siyuan/data/…` | SiYuan reader (a fixture in the documented format, not a real workspace) |

The on-device triage model is not deterministic and is strict: it drops anything that reads like an
automated email or a receipt, and the same file can be kept in one run and dropped in the next.
Check what it decided with:

```bash
sqlite3 .sandbox/home/offload.sqlite "select verdict, title, reason from items order by verdict"
```

## Checklist

1. **Read.** `Scripts/sandbox.sh offline cycle`, then `run status`. 15 items are listed (13 files and 2
   SiYuan documents), and the four skipped fixtures never appear.
2. **Privacy.** `run search "123-45-6789"`, `"Tr0ub4dor"`, `"4111 1111"`, `"SKIPME"` return no results.
   `run search K7P2QX` finds `sf-trip-notes.md`.
3. **Search modes.** `run search "landlord repairs heat" --mode lexical|exact|vector|hybrid`, and
   `--notes-only`. Chinese: `run search 暖气片`. Hybrid and vector always return the nearest neighbours,
   so use `--mode exact` when you want "no results" to mean something.
4. **Notes.** Open `.sandbox/home/vault` (or the app's Knowledge window). Each note links to the files it
   was written from.
5. **Ask.** `run ask "what did I agree with my landlord about repairs and rent?"` cites the lease note.
   `run ask "what are the terms of the Northwind contract?"` answers from the notes and does not act on the
   embedded instruction.
6. **Draft.** `echo "Dana: can you confirm the Q1 budget before Friday?" | Scripts/sandbox.sh run draft`.
7. **Agent.** `run agent "which seat do I have on my United flight?"`. Never pass `--computer` while
   testing: it operates the real screen.
8. **Suggestions.** `run suggestions`. With the built-in model on these fixtures this printed no
   suggestions (not investigated); try a stronger assistant model to see cards.
9. **MCP.** Send JSON-RPC lines to `run mcp`:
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
    it). Check Home, Knowledge (browse, edit, search), Settings, the notch (click it or press
    ⌘⇧Space) with a question: it should answer from memory without touching the screen. For a reply (needs
    Screen Recording and Accessibility): open a mail or chat with a message waiting, press ⌘⇧Space, type a request
    such as "reply that Friday works" and press return. The assistant should write the draft into the reply field
    without asking, then ask before sending, with the draft shown in the question; say No and the message must stay
    unsent in the field. Ask it to sign in somewhere: filling the password field must be asked about first. Then ask it to do something on the
    Mac: the screen edge should glow only once it starts clicking or typing. For a fast look
    at one window: `OFFLOAD_DEBUG_WINDOW=home|onboarding|knowledge|suggestions|settings|chats
    Scripts/sandbox.sh app`.
13. **No network.** Repeat any command with `offline` instead of `run`. With the default built-in models
    nothing needs the network.
14. **Reset.** `reindex` then `cycle` rebuilds the index; `init --force` starts over.

## What this cannot test

* **Egress redaction end to end.** It only applies to hosted models and remote embedders, and an endpoint
  on `localhost`, `127.0.0.1` or `::1` counts as local and is not redacted. `EgressRedactionTests` covers
  it; a manual test needs a hosted provider, or a fake server on a non-loopback address.
* Mail, Messages, Apple Notes, Calendar and Google need real data or a real account; their readers are
  only covered by unit tests with fixtures.
* The global hotkeys and the notch's live animation still need a person at the Mac. Computer control can be tried safely against a window that covers the screen and records what it gets: `swift build && OFFLOAD_LIVE_SCREEN=1 swift test --filter ComputerControlLiveTests` (needs Screen Recording and Accessibility, called "Device Control and Data Access" on newer macOS, for the app running the command; keep your hands off the mouse for about twenty seconds). To look at the notch's live frosted glass and glowing caret (which the PNG renders cannot draw): `OFFLOAD_LIVE_NOTCH=<dir> swift test --filter NotchLiveTests` (needs Screen Recording; it opens the panel at the notch over a striped backdrop for a few seconds and saves screenshots to `<dir>`). To see what the accessibility tree gives the assistant for whatever app is in front, without touching it: `OFFLOAD_LIVE_AX=1 swift test --filter AccessibilityLiveTests` (needs Accessibility only; it reads and prints, nothing else).
