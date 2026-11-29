# Offload

A personal assistant for macOS built around one idea: **index the user's own data locally, as it is,
and let assistants search it** — with a **hybrid retrieval** layer, so that exact details (a booking
code, an amount, what was agreed) are reachable as well as things asked about in other words.

It is written in Swift and ships as a CLI and a menu bar app. No model reads the sources: files, mail,
chats and events are PII-redacted, chunked and indexed as they are. Who the user is comes from a profile
they write themselves. The assistants (questions, reply drafts, agent tasks, suggestions) and a local MCP
server work on top of the index.

```
files · mail · chats · calendar
        │  (read locally, one item at a time, incrementally; no model)
        ▼
  PII redaction ──► chunks ──► hybrid index (BM25 + trigram + vectors)
                                     │
  your profile ──────────────────────┤
                                     ▼
 questions · reply drafts · agent tasks · MCP · suggestions
```

## Quick start

Requires macOS 26+, Xcode 26+ (built and tested on macOS 27 / Swift 6.4), Apple Silicon.

```bash
swift build
.build/debug/offload doctor                       # what is available on this Mac
.build/debug/offload sources add-folder ~/Notes   # choose what to read
.build/debug/offload cycle                        # read and index → suggestions
.build/debug/offload search "booking code K7P2QX" # hybrid search
.build/debug/offload ask "what did I agree with my landlord?"
```

Everything works with the built-in model out of the box; a stronger assistant model gives better answers
(see *Models* below).

### The app

```bash
Scripts/make_app.sh release     # build/Offload.app (icon, Info.plist, ad-hoc signature)
Scripts/make_dmg.sh             # build/Offload-<version>.dmg with an Applications shortcut
open build/Offload.app
```

On first launch a short guide walks through what to read, which permissions to grant (and why), which model to use,
what leaves the Mac, and runs the first reading while showing what it is doing. Afterwards the sparkle in the menu bar
opens **Home** (what was read, source health in plain words, last run, one button to run or stop) and **Settings**
(including **Profile**, where you write who you are; the assistants are given it with every request). Click the notch (or press ⌘⇧Space) to open the assistant and just say what you want:
it works out from your words whether to answer from your memory or operate the Mac. A reply is drafted first,
written into the app's own reply field, and sent only after you approve it, with the draft shown in the question.
Anything that cannot be undone, and filling in sensitive information (passwords, card or ID numbers, verification
codes), is asked about first. Operating the Mac needs Screen Recording and Accessibility; without them it only
answers from memory. The interface is English only and
respects Reduce Motion and VoiceOver.

For distribution, pass `SIGN_IDENTITY="Developer ID Application: …"` to `make_app.sh` and notarize the result;
that needs your Apple Developer account and has not been done. Diagnostics are in `logs/app.log` inside the app's
data folder (Settings → Advanced → Show log files).

### More sources

```bash
offload sources notes on                              # Apple Notes (Full Disk Access)
offload sources siyuan ~/SiYuan/data                  # a SiYuan workspace's data folder
offload sources google login --client-id <ID> --client-secret-stdin    # Gmail + Google Calendar, read-only
```

Google needs an OAuth client of your own: in Google Cloud Console create a project, enable the Gmail and Calendar
APIs and create an OAuth client of type **Desktop app**. The token is kept in your Keychain.

## Commands

| | |
|---|---|
| `doctor`, `status` | environment checks; what has been indexed, what was empty or failed, whether your profile is filled in |
| `config …`, `sources …` | the assistant model, embeddings, folders, chats, mail, calendar, Apple Notes, SiYuan, Google |
| `cycle` | read and index what is new, prepare suggestions |
| `watch` | keep search following your folders as files are added, edited, moved or deleted (the app does this by default, and catches up at launch on what changed while it was closed; folders you have not read yet are left alone) |
| `search <q>` | `--mode hybrid\|lexical\|exact\|vector` |
| `ask <q>` | answer from memory, citing only the sources used. With a Claude subscription and `config model assistant --provider claude-cli --memory-tools`, Claude can also search and read what was indexed itself while answering (read-only) |
| `draft` | draft a reply to text on stdin, or `--screen` to read the screen |
| `agent <task>` | tool-using assistant; `--computer` lets it operate the Mac. With a Claude subscription and `config model assistant --provider claude-cli --agent-tools`, Claude runs the task itself and calls the assistant's tools back in Offload (which still asks you first). Add `--vision` to let it see screenshots (they are sent to Anthropic and cannot be cleaned first), which it needs only when an app does not list its controls to accessibility (the assistant reads the accessibility tree first and acts on controls by name, and falls back to a screenshot). `--mode read-only\|write\|act\|prompt\|allow`, `--allow/--deny/--ask RULE`, `--plan` (look first, act only after you approve a plan), `--no-mcp` |
| `tools` | what the assistant can do, and which tools run, ask or are refused under the current mode |
| `apps …` | connect other apps (MCP servers) the assistant can use: `apps add notes -- npx some-mcp-server`, `apps test`, `apps list` |
| `suggestions` | review what was prepared overnight |
| `mcp` | MCP server on stdio (Claude Desktop / Claude Code) |
| `schedule install` | nightly run through a per-user LaunchAgent |
| `eval` | compare retrieval strategies on the bundled corpus |

### Use your memory from Claude

```json
{ "mcpServers": { "offload": { "command": "/path/to/offload", "args": ["mcp"] } } }
```

Tools: `get_profile` (what you wrote on the Profile page), `search_memory` and `read_item` (the original text
behind a result). All of it is read-only and redacted. It runs
locally as a child process of the client; there is no hosted relay.

## Models

One model role, `assistant`, which answers, drafts, runs the agent and prepares suggestions
(`offload config model assistant --provider …`; default: the built-in on-device model). Reading and indexing
use no language model, only the embedding model (`offload config embedding …`). Configs from older versions
with `triage`, `knowledge` or `vaultPath` still load; those keys are ignored.

Providers: the built-in Apple on-device model; **your Claude subscription** (`--provider claude-cli`, needs the
`claude` tool and `claude auth login`); **your ChatGPT subscription** (`--provider codex-cli`, needs `codex login`;
not verified against the real tool); any OpenAI-compatible endpoint (OpenAI, OpenRouter, Ollama, LM Studio,
llama.cpp); and the Anthropic API. API keys go in the Keychain, never in the config file. Subscription models
and APIs are *hosted*: they receive the excerpts, profile and screen text of the requests they handle, never
everything that was read.

## Privacy model

* Raw source text is read on this Mac. No model reads it at ingestion.
* Identifiers are **redacted** from raw text before it is indexed (card numbers with Luhn check, SSNs,
  national IDs with checksum, passport numbers, API keys, passwords). Everything else in the sources you
  chose is indexed as it is; nothing is judged sensitive and dropped, so choose sources accordingly.
* The index lives on this Mac (excluded from backups and Spotlight).
* Raw excerpts (already redacted by the pass above) are returned to every consumer: local or hosted
  models and MCP clients alike. There is no switch to withhold them, so a hosted model that answers,
  drafts or acts receives those excerpts. If that is not acceptable, use a local model for `assistant`,
  and do not connect an MCP client.
* **Everything that leaves this Mac is scanned again.** Text sent to a hosted model (`RedactingModel`),
  to a remote embedding endpoint (`RedactingEmbedder`) or returned to an MCP client goes through the same
  `PIIScan.redact` first. That covers what never touches the index: your profile, on-screen text read by a
  reply draft or the agent, and search queries. Models and embedders on
  this Mac (on-device, or a server on localhost) receive text unchanged. Limits: it is the same regex
  set, so the same blind spots (names, addresses, free-text medical detail), and **screenshots are not
  scanned**. The pass can also over-redact, for example a long Luhn-valid order number.
* Chats are opt-in per chat; unselected chats are never read. Source databases are read from a copy.
* The agent asks before anything irreversible, can only open files Offload itself indexed, and
  treats everything it reads as data, not instructions. Which tools run freely, ask or are refused is
  yours to set (`agent` in the config, or the `--mode/--allow/--deny/--ask` flags). Tools from connected apps
  and anything that sends text out (web access, off by default) ask every time unless you allow them by name.

## Layout

```
Sources/OffloadCore     the library (everything below is tested)
Sources/OffloadUI       notch assistant, first-run guide, Home, the shared components in a ChatGPT-style dark theme (no dependency on Core)
Sources/OffloadPreviews renders every UI state to PNG (`offload-previews <dir>`) and the app icon (`--icon`)
  Store/      SQLite schema, items, chunks, vectors, suggestions, logs
  Text/       CJK-aware tokenizer, chunker, OCR
  Retrieval/  embedders, BM25/trigram/vector indexes, weighted-RRF hybrid searcher, eval harness
  Pipeline/   PII scan/redaction, incremental ingestion
  Sources/    files (text, Markdown, HTML, PDF, Word .docx, PowerPoint .pptx, images), iMessage, WhatsApp, Apple Mail (.emlx), Apple Notes, SiYuan, Gmail, Calendars (EventKit, Google)
  Tools/      tool registry, permissions, hooks, dispatcher; memory, profile, computer and web tools
  Agents/     memory service, Q&A, reply drafter and writing style, agent loop, history compaction, proactive planner
  MCP/        stdio MCP server, and the client that connects the assistant to other MCP servers
  Runtime/    config, Keychain, wiring, the nightly cycle, health checks, reset, wording shared by app and CLI, log
  Scheduler/  LaunchAgent, power check
Sources/offload         the CLI
Sources/OffloadApp      the menu bar app
docs/ARCHITECTURE.md     design, decisions, measured results, known gaps
```

## Tests

```bash
swift test      # 399 tests (357 core, 42 UI) before the knowledge base was removed; the count is out of date.
                # Some use the real on-device model (skipped where unavailable);
                # 3 more call the real `claude` CLI (a ping, Claude looking things up, Claude carrying out a task through the app's tools) and run only with OFFLOAD_LIVE_CLI=1,
                # 3 more read the real web (OFFLOAD_LIVE_WEB=1), 1 calls Claude Code's MCP server (OFFLOAD_LIVE_MCP=1),
                # 3 call the real Anthropic / OpenAI APIs with your own key (OFFLOAD_LIVE_ANTHROPIC=1, OFFLOAD_LIVE_OPENAI=1; see LiveProviderTests),
                # 5 drive the real screen against a recording full-screen window (OFFLOAD_LIVE_SCREEN=1; needs Screen Recording + Accessibility)
```

See `docs/ARCHITECTURE.md` for what is verified automatically, what was only smoke-tested, and what
could not be tested at all (live GUI interaction, global hotkey, computer control, real chat databases).
