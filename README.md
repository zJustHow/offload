# Offload

A personal assistant for macOS. Offload indexes your own files, mail, chats and calendar **locally and
unchanged** (after PII redaction), and puts assistants on top of that index: question answering, reply
drafting, a tool-using agent that can operate the Mac, notification help, overnight suggestions, and an MCP
server for other clients.

Retrieval is **hybrid** (BM25 + trigram + vectors, fused with weighted RRF), so exact details such as a booking
code or an amount are found as reliably as paraphrased questions. No language model reads the sources at
ingestion; who you are comes from a profile you write yourself.

Written in Swift with no third-party dependencies. Ships as a CLI (`offload`) and a menu bar app with a
notch assistant.

```
files · mail · chats · calendar · notes
        │  read locally, incrementally; no model
        ▼
  PII redaction ──► chunks ──► hybrid index (BM25 + trigram + vectors)
                                     │
  your profile ──────────────────────┤
                                     ▼
              MemoryService (search, read item, profile)
                                     │
   ┌──────────────┬──────────────┬───┴──────────┬──────────────┬─────────────┐
 ask / Q&A    reply drafts    agent (tools,   notification   suggestions    MCP server
                              computer use)   & screen help
```

## Requirements

macOS 26+, Xcode 26+, Apple Silicon. Built and tested on macOS 27 with Swift 6.4 (language mode 5).

## Quick start

```bash
swift build
.build/debug/offload doctor                        # check models, permissions, storage
.build/debug/offload sources add-folder ~/Notes    # choose what to index
.build/debug/offload cycle                         # read and index, then prepare suggestions
.build/debug/offload search "booking code K7P2QX"  # hybrid search
.build/debug/offload ask "what did I agree with my landlord?"
```

Everything works out of the box with Apple's on-device model. A stronger assistant model gives better
answers (see [Models](#models)).

`Scripts/sandbox.sh` runs any command against a throwaway data folder with fixture sources, optionally with the
network blocked; see `docs/MANUAL_TESTING.md`.

## The app

```bash
Scripts/make_app.sh release     # build/Offload.app (icon, Info.plist, ad-hoc signature)
Scripts/make_dmg.sh             # build/Offload-<version>.dmg
open build/Offload.app
```

- **First-run guide**: choose sources, grant permissions (with reasons), pick a model, fill in your profile,
  review what leaves the Mac, and run the first read.
- **Notch assistant**: click the notch or press ⌘⇧Space and type a request. A single agent decides whether to
  answer from memory or operate the Mac. Replies are drafted into the app's own field and sent only after you
  approve; irreversible actions and sensitive input (passwords, card or ID numbers, verification codes) always
  ask first. Operating the Mac needs Screen Recording and Accessibility; without them the assistant answers from
  memory only. A task gets 25 turns (requests to the model); one that runs out says where it got to, and Continue
  gives it 25 more.
- **Help with the screen**: double-tap the right ⌘ key (Settings → General) to open an editable request. Offload reads
  the selection or focused window with Accessibility and can fall back to OCR of that window with Screen Recording.
  Suggestions appear below the input. A model on this Mac can propose additional requests. Offload learns from the
  requests you send in this flow when **Learn from my screen-help requests** is enabled.
  Before it knows what you usually ask, common requests (reply to this email, fill in this form, add this to the
  calendar, save this to Notes...) open the input at once when the screen looks like them, while the model refines
  them, and are offered under it; what you send becomes yours, and suggested again next time.
- **Notification help**: Offload reads the notification centre (Full Disk Access), decides with rules and a learned
  preference model whether a notification needs you, and offers help in the notch with suggested requests from the
  model on this Mac and what you asked about earlier notifications. Without a model on this Mac, offers open with
  the notification alone. Your answers are logged and train the preference model.
- **Home and Settings**: what was indexed, source health, the last run, and settings for profile, sources,
  connected apps, models, privacy, the nightly run and diagnostics.

The interface is English only and supports Reduce Motion and VoiceOver. Logs (events and counts, never content)
are in `logs/app.log` in the app's data folder (Settings → Advanced → Show log files).

For distribution, pass `SIGN_IDENTITY="Developer ID Application: …"` to `make_app.sh` and notarize the result.
Notarization has not been done.

## Sources

Folders (text, Markdown, HTML, PDF, `.docx`, `.pptx`, images via OCR), Apple Mail, iMessage and WhatsApp
(opt-in per chat), Apple Calendar, Apple Notes, SiYuan, Gmail and Google Calendar.

```bash
offload sources notes on                     # Apple Notes (needs Full Disk Access)
offload sources siyuan ~/SiYuan/data         # a SiYuan workspace's data folder
offload sources google login --client-id <ID> --client-secret-stdin   # Gmail + Google Calendar, read-only
```

Google needs your own OAuth client: in Google Cloud Console, enable the Gmail and Calendar APIs and create an
OAuth client of type **Desktop app**. Tokens are stored in the Keychain.

Folders you have read once are kept in sync live (FSEvents) by the app or `offload watch`; the nightly cycle is
the authoritative full reconciliation.

## Commands

| Command | |
|---|---|
| `doctor`, `status` | Environment checks; what has been indexed, what was empty or failed |
| `config …`, `sources …` | Assistant model, embeddings, and sources |
| `cycle` | Read and index what is new, then prepare suggestions (`ingest` skips suggestions) |
| `watch` | Follow indexed folders as files change |
| `search <q>` | `--mode hybrid\|lexical\|exact\|vector` |
| `ask <q>` | Answer from memory, citing the sources used |
| `draft` | Draft a reply to text on stdin, or `--screen` |
| `agent <task>` | Tool-using assistant. `--computer` allows operating the Mac; `--mode read-only\|write\|act\|prompt\|allow`, `--allow/--deny/--ask RULE`, `--plan` (act only after you approve a plan), `--no-mcp`, `--max-steps TURNS` (25; at the limit it says where it got to and asks whether to keep going) |
| `tools` | Available tools, and which run, ask or are refused under the current mode |
| `apps …` | Connect MCP servers as extra tools: `apps add notes -- npx some-mcp-server`, `apps add linear --url https://mcp.linear.app/mcp`, `apps login`, `apps test`, `apps prompts`, `apps list` (see [Connect apps](#connect-apps)) |
| `suggestions` | Review prepared suggestions |
| `notify`, `notifications` | Decide what to do with a notification; read and learn from the notification centre |
| `episodes` | The decision log, and step-by-step records of agent runs |
| `task-prediction eval` | Compare screen-help predictions with no history, recent history, and related history |
| `mcp` | MCP server on stdio |
| `schedule install` | Nightly cycle through a per-user LaunchAgent |
| `eval` | Compare retrieval strategies on the bundled corpus |
| `reset --yes` | Delete the index (never your source files) |

Run `offload help` for every flag.

`offload task-prediction eval --synthetic` runs the bilingual fixture. Add `--local-model` to generate and grade
suggestions with the configured local intent model. `--personal --limit 20` replays recent self-authored screen-help
requests from the local database and prints aggregate counts. Each case can only use feedback received before it.
The personal replay opens the database read-only and uses the local model for grading. Replay timings cover saved
text only.

### Use your memory from Claude

```json
{ "mcpServers": { "offload": { "command": "/path/to/offload", "args": ["mcp"] } } }
```

Tools: `get_profile`, `search_memory`, and `read_item` (the original text behind a result). All are read-only
and redacted. The server runs locally as a child process of the client; there is no hosted relay.

### Connect apps

The assistant can use the tools of any MCP server: a program on this Mac, or a web address. Add one in
**Settings → Apps** (status, sign-in, a check that lists its tools, and an editor), or from the command line.
**Add app…** opens a catalog of 25 well-known remote apps (Linear, Notion, Jira and Confluence, Figma, Stripe,
GitHub, Sentry, Hugging Face…); `offload apps catalog` lists the same ones, and `offload apps add notion` adds one.

```bash
offload apps add notion                                       # from the catalog, then: offload apps login Notion
offload apps add files -- npx -y @modelcontextprotocol/server-filesystem ~/Documents
offload apps add linear --url https://mcp.linear.app/mcp      # any Streamable HTTP address
offload apps login linear                                     # OAuth in your browser, token kept in the Keychain
offload apps test
```

- **Web addresses** must be `https://` (plain `http://` only for servers on this Mac). Offload speaks Streamable
  HTTP (sessions, event streams, a new session when one expires). The older HTTP+SSE transport is not supported;
  the servers checked have retired it.
- **Sign-in** follows the MCP authorization spec: Offload finds the sign-in server from the app's own metadata,
  registers itself (or uses `--client-id`), signs in with PKCE and keeps the token fresh. Apps that register
  nobody (GitHub, Asana, Box, HubSpot) need an OAuth app of your own, with the redirect address
  `http://127.0.0.1:47823/callback`; the catalog says so and links to their developer settings. An API key instead:
  `echo -n KEY | offload apps secret my-key`, then `--header 'Authorization: Bearer keychain:my-key'`.
- **What apps may ask for**: questions for you (shown in the notch; `--no-elicitation` turns them off), the
  assistant model writing something for them (`--sampling`; you approve each request, and the model sees only what
  the app sent), and the folders they work in (`--root ~/project`, named to the app only).
- **Prompt templates**: `offload apps prompts` lists them; type `/app:prompt arg=value` in the notch or pass it to
  `offload agent` to run one.

## Models

The `assistant` model is used for answers, drafts, the agent and suggestions:

```bash
offload config model assistant --provider <apple|openai|anthropic|claude-cli|codex-cli> [--model M] [--vision]
```

Suggested requests for notification offers and the screen use a separate model on this Mac, such as the built-in
model, Ollama, or LM Studio on localhost. Offers and the screen-help composer still open without one. `--no-thinking`
disables reasoning on short predictions for models such as Qwen3.5. `--clear` removes the configured model.

```bash
offload config model intent --provider ollama --model qwen3.5:4b --no-thinking
```

Settings → Models → "Models on this Mac" does the same without the command line: it finds Ollama (or links to its
download), downloads the suggested model (Qwen3.5 4B) with progress, and sets it as the model that suggests
requests. When a model set there is on Ollama, Offload starts Ollama (hidden, in the menu bar) when it opens and when
a request finds it stopped. While Ollama is unreachable, suggestions come from the selection and earlier requests
only. "Start Ollama when Offload needs it" controls automatic startup.

| Provider | Notes |
|---|---|
| `apple` (default) | Apple's on-device model |
| `claude-cli` | Your Claude subscription through the `claude` CLI (`claude auth login`). `--memory-tools` lets it search the index itself; `--agent-tools` lets it run agent tasks while calling Offload's tools; `--vision` sends screenshots |
| `codex-cli` | Your ChatGPT subscription through `codex` (not verified against the real tool) |
| `openai` | Any OpenAI-compatible endpoint: OpenAI, OpenRouter, Ollama, LM Studio, llama.cpp |
| `anthropic` | The Anthropic API |

API keys are stored in the Keychain, never in the config file. Indexing uses only the embedding model
(`offload config embedding …`), never a language model.

**Every request to a hosted model goes out with the assistant's tools, read-only** (`ToolingModel`). The reply
drafter, planner and Q&A may search memory, read the screen (when permitted), use the web or a
connected app before answering; any tool that would change something is refused, and every call is
audit-logged. Local models and models without tool support get the request unchanged; so do the suggested
requests for the screen and notifications, which come from the model on this Mac. Only the agent run, which
you start and approve step by step, can act.

## Privacy

- Sources are read on this Mac. No model reads them at ingestion.
- Identifiers are **redacted before indexing**: card numbers (Luhn), SSNs and national IDs (checksums), passport
  numbers, API keys, passwords. Everything else in the sources you chose is indexed as is, so choose sources
  accordingly.
- The index stays on this Mac, excluded from backups and Spotlight.
- **Everything that leaves the Mac is redacted again**: text sent to a hosted model (`RedactingModel`), to a remote
  embedding endpoint (`RedactingEmbedder`), or returned to an MCP client. This covers what never enters the index:
  your profile, on-screen text, and queries. Local models receive text unchanged.
- Limits: redaction is pattern-based (names, addresses and free-text medical details pass through), it can
  over-redact (a long Luhn-valid order number), and **screenshots are not redacted**.
- A hosted model receives the redacted excerpts, profile and screen text of the requests it handles, never the
  whole index. To avoid that entirely, use a local assistant model and connect no MCP client.
- Connected apps get only what the assistant sends them, with identifiers removed (per app, on by default). Their
  sign-in tokens and keys stay in the Keychain; Remove all Offload data deletes them.
- Chats are opt-in per chat. Source databases are read from a copy.
- The agent asks before anything irreversible, opens only files Offload indexed, and treats everything it reads
  as data, not instructions. Permission rules are yours to set (`agent` in the config, or the `--mode/--allow/
  --deny/--ask` flags). Tools from connected apps and anything that sends text out (web access, off by default)
  ask every time unless allowed by name.

## Project layout

```
Sources/OffloadCore            the library
  Store/                       SQLite schema: items, chunks, vectors, suggestions, episodes, agent runs
  Text/                        CJK-aware tokenizer, chunker, OCR, document text extraction
  Retrieval/                   embedders, BM25 / trigram / vector indexes, hybrid searcher, eval harness
  Pipeline/                    PII scan and redaction (ingestion and egress), incremental ingestion, folder watcher
  Sources/                     connectors: files, Mail, iMessage, WhatsApp, Notes, SiYuan, Calendar, Google
  LLM/                         model providers, subscription CLIs, subprocess handling
  Tools/                       tool registry, permissions, hooks, dispatcher, tool host; memory/computer/web tools
  Agents/                      memory service, Q&A, reply drafter, agent loop, ToolingModel, task prediction,
                               notification decider and preference model, proactive planner, computer control
  MCP/                         stdio MCP server, and the client for other MCP servers
  Runtime/                     config, Keychain, wiring, the cycle, live sync, health checks, shared wording, logging
  Scheduler/                   LaunchAgent and power checks
  Util/                        SQLite wrapper, async mutex, hashing
Sources/OffloadUI              notch assistant, first-run guide, Home and shared components (no Core dependency)
Sources/OffloadApp             the menu bar app
Sources/offload                the CLI
Sources/OffloadPreviews        renders every UI state to PNG, and the app icon
Sources/OffloadComputerTarget  a full-screen window or mock web page that records real input, for testing computer control
Scripts/                       app bundle, DMG, and sandbox scripts
docs/                          ARCHITECTURE.md (design, decisions, verification), MANUAL_TESTING.md
```

## Tests

```bash
swift test     # 708 tests; live tests are skipped unless enabled
```

Some tests use the real on-device model and are skipped where it is unavailable. Live tests that touch real
services or the screen run only when enabled:

| Variable | Runs |
|---|---|
| `OFFLOAD_LIVE_CLI=1` | the real `claude` CLI (ping, memory lookups, a task through Offload's tools) |
| `OFFLOAD_LIVE_ANTHROPIC=1`, `OFFLOAD_LIVE_OPENAI=1` | the real APIs with your own key (`LiveProviderTests`) |
| `OFFLOAD_LIVE_WEB=1` | web fetch and search |
| `OFFLOAD_LIVE_MCP=1` | Claude Code's MCP server |
| `OFFLOAD_LIVE_REMOTE_MCP=<https address>` | a remote MCP server: you sign in in the browser (tokens kept in memory only), then its tools, a read-only call, token renewal. For servers that do not register apps (GitHub), add `OFFLOAD_LIVE_REMOTE_CLIENT_ID` / `_CLIENT_SECRET` of your own OAuth app; `_SCOPES` and `_TOOL` narrow it |
| `OFFLOAD_LIVE_SCREEN=1` | computer control against `offload-target`, its drawn window and its mock web pages (needs Screen Recording and Accessibility; with `OFFLOAD_LIVE_CLI=1`, Claude operating them) |
| `OFFLOAD_LIVE_AX=1` | reading the front app's accessibility tree |
| `OFFLOAD_LIVE_NOTCH=<dir>` | the live notch panel, with screenshots saved to `<dir>` |

`ObservationTokenLiveTests` (with `OFFLOAD_LIVE_SCREEN=1`) measures what one look at the screen costs in tokens:
`ui_tree` against `screenshot` and `screen_text`, on the mock pages and the drawn window. It counts exactly with
Claude when `OFFLOAD_LIVE_CLI=1` (`OFFLOAD_TOKEN_MODEL` picks the model), and with a vision model on Ollama when
`OFFLOAD_LIVE_OLLAMA=<model>`. `OFFLOAD_TOKEN_APPS="Calculator,Font Book"` adds real apps, and
`OFFLOAD_TOKEN_REPORT=<file>` saves the tables. Screenshots never leave the Mac: a blank picture of the same size is
counted in their place.

`docs/ARCHITECTURE.md` lists what is verified automatically, what was only run by hand, and what has not been
tested.
