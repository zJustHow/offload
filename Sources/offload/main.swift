import Foundation
import OffloadCore

/// Minimal command-line argument parser; hand-rolled to avoid third-party dependencies.
struct Args {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var switches: Set<String> = []

    init(_ raw: [String], valueFlags: Set<String>) {
        var i = 0
        while i < raw.count {
            let a = raw[i]
            if a == "--" { positional.append(contentsOf: raw[(i + 1)...]); break }     // everything after is literal
            if a.hasPrefix("--") {
                let name = String(a.dropFirst(2))
                if valueFlags.contains(name), i + 1 < raw.count { flags[name] = raw[i + 1]; i += 1 } else { switches.insert(name) }
            } else { positional.append(a) }
            i += 1
        }
    }
    func has(_ s: String) -> Bool { switches.contains(s) }
}

func out(_ s: String = "") { print(s) }
func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func fail(_ s: String) -> Never { err("error: " + s); exit(1) }

let usage = """
offload: hybrid (keyword + vector) search over your own files, mail, chats and calendar, indexed
as they are (no model reads them), plus an assistant that uses it. All data stays on this Mac
unless you configure a hosted assistant model.

USAGE: offload <command> [options]

SETUP
  doctor                                   check models, permissions and storage
  status                                   what has been read, indexed and prepared
  config show
  config model assistant --provider <apple|openai|anthropic|claude-cli|codex-cli> [--model M] [--base-url U] [--key-stdin] [--vision] [--memory-tools] [--agent-tools]
  config model intent --provider <apple|ollama|lmstudio|openai> [--model M] [--base-url U] [--no-thinking] | --clear
                                           the model on this Mac that reads notifications and the screen (a URL on
                                           localhost); without one, double taps and notification offers are off
  config embedding [--for episodes] --kind <apple-contextual|apple-sentence|hashing|openai> [--model M] [--base-url U] [--key-stdin]
                                           --for episodes: only for finding earlier cases like a new one (the index is kept)
  sources add-folder <path> | remove-folder <path> | list
  sources chats <imessage|whatsapp>        list chats you could opt into
  sources select <imessage|whatsapp> <chat-id>...
  sources mail|calendar|notes|gmail|gcal <on|off>
  sources siyuan <path-to-workspace/data | off>
  sources google <login|logout|status>   sign in with your own Google OAuth client

USE
  cycle [--max N] [--no-proactive] [--quiet] [--require-ac]   read and index what is new, prepare suggestions
  watch [--quiet-period SECONDS]           keep the index following your folders as files change (Ctrl-C to stop)
  search <query> [--mode hybrid|lexical|exact|vector] [--limit N] [--local]
  ask <question>                           answer from your memory, with sources
  draft [--instruction T] [--screen]       draft a reply to text on stdin (or the screen)
  agent <task> [--computer] [--yes] [--max-steps TURNS] [--mode read-only|write|act|prompt|allow] [--plan] [--no-mcp]
        [--allow RULE,...] [--deny RULE,...] [--ask RULE,...]   rules: tool, prefix*, tool(pattern*)
  tools [--computer]                       list what the assistant can do, and what each tool needs
  apps list | add <name> [--env K=V,K=keychain:acct] [options] -- <command> [args...]
  apps add <name> --url https://… [--header 'Name: value']... [--client-id ID] [--client-secret keychain:acct] [--scope S] [options]
                                           options: [--required] [--read-only] [--no-redact] [--timeout S] [--tools a,b]
                                           [--root FOLDER]... [--sampling] [--no-elicitation]
  apps remove <name> | enable <name> | disable <name> | test [name]   connect assistant apps (MCP servers)
  apps catalog                             well-known apps; add one by its short name: apps add notion [--client-id ID ...]
  apps login <name> | logout <name>        sign in to a remote app in the browser (OAuth)
  apps prompts [name]                      prompt templates; run one with: agent "/app:prompt arg=value"
  apps secret <account>                    store a value read from stdin for keychain:<account>
  suggestions [list | dismiss <id> | done <id> [what you actually sent]]
  notify --app <bundle-id> --from <sender> [--thread T] [--dry] <text>   decide what to do with a notification and log it (nothing is shown)
  notifications [--db FILE] [status | probe | model | learn <on|off> | poll [--dry] [--backfill HOURS] | watch [--interval S] | ignore <app>... | unignore <app>...]
                                           read the Mac's notification centre (needs Full Disk Access) and log what would be done; nothing is shown
  episodes [stats | list [--limit N]]      the decision log the assistant learns your preferences from
  episodes runs [--limit N] | run <id>     what the assistant did on each task, step by step
  episodes eval [--origin notification|screen] [--ranker hand|learned] [--show N]
                                           replay the log: would earlier cases have suggested what you then asked for?
  episodes learn                           learn from your answers how to weigh earlier cases (also nightly)
  episodes compare --kind K [--model M] [--base-url U] [--synthetic]
                                           replay with the embedder in use and another; --synthetic uses a bundled bilingual log
  episodes presets [--kind K] [--show]     how well bundled screens match the common requests offered before your log can
  mcp                                     MCP server on stdio for Claude Desktop / Claude Code
  eval                                     compare retrieval strategies on the bundled corpus
  schedule <install|uninstall|status>      run the cycle nightly through launchd
  reset --yes                              delete the index (not your source files)
"""

let argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else { out(usage); exit(0) }
let rest = Array(argv.dropFirst())
let valueFlags: Set<String> = ["url", "header", "root", "client-secret", "scope", "client-id", "max", "mode", "limit", "instruction", "provider", "model", "base-url", "kind", "max-steps", "quiet-period", "allow", "deny", "ask", "env", "timeout", "tools", "host", "app", "from", "thread", "backfill", "interval", "db", "for", "origin", "ranker", "show", "weights"]
let args = Args(rest, valueFlags: valueFlags)

do {
    switch command {
    case "help", "-h", "--help": out(usage)
    case "doctor": try await Commands.doctor()
    case "status": try Commands.status()
    case "config": try Commands.config(args)
    case "sources": try await Commands.sources(args)
    case "cycle", "ingest": try await Commands.cycle(args, ingestOnly: command == "ingest")
    case "watch": try await Commands.watch(args)
    case "search": try await Commands.search(args)
    case "ask": try await Commands.ask(args)
    case "draft": try await Commands.draft(args)
    case "agent": try await Commands.agent(args)
    case "tools": try await Commands.tools(args)
    case "apps": try await Commands.apps(args, raw: rest)
    case "suggestions": try Commands.suggestions(args)
    case "notify": try await Commands.notify(args)
    case "notifications": try await Commands.notifications(args)
    case "episodes": try await Commands.episodes(args)
    case "mcp": try await Commands.mcp(args)
    case "eval": try await Commands.eval()
    case "schedule": try Commands.schedule(args)
    case "reset": try Commands.reset(args)
    default: fail("unknown command '\(command)'. Run `offload help`.")
    }
} catch {
    fail("\(error)")
}
