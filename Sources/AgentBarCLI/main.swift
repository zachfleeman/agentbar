import Foundation
import AgentBarCollectors
import AgentBarCore

// agentbar — the command line behind the panel.
//
//   agentbar collect [--force] [--limits-only] [--print] [--except <id>]… [id…]
//       Run collectors and write their records. --print prints the records instead of writing them. After writing, the
//       limit alert runs for agents with several accounts.
//   agentbar account …    accounts and sign-ins (AgentCommands.swift)
//   agentbar default …    the default agent
//   agentbar launch …     an agent in a new terminal, or its desktop app
//   agentbar make …       an agent on a starter task in a new folder
//   agentbar instructions [--edit] [harness…]

let usage = """
usage: agentbar collect [--force] [--limits-only] [--print] [--except <id>]… [id…]
       agentbar list
       agentbar account list [claude|codex|grok] [--json]
       agentbar account add [--check] [--events] [--reauth <account|:primary>] [<agent>] [label]
       agentbar account use [claude|codex|grok] [account|next]
       agentbar account rename [claude|codex|grok] <account> <name>
       agentbar account remove [--yes] [--agent] <agent> [account|primary]
       agentbar account threshold [claude|codex|grok] [percent]
       agentbar account home <claude|codex|grok>
       agentbar account state <registry|list|homes|refresh|recover|alert> [claude|codex|grok]
       agentbar default agent [<agent> | --select <line>]
       agentbar default set <line>
       agentbar launch [--agent <agent> | <agent>] [--provider <id>] [--account <id>] [--prompt <text>] [--cwd <dir>] [--pick] [--print]
       agentbar launch --desktop <agent>
       agentbar make [--agent <agent> | --provider <id>] [--account <id>] <app|plugin|web|game> [--print]
       agentbar instructions [--edit] [harness…]
"""

func stderr(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
func stdout(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(2) }
args.removeFirst()

CLIHooks.install()

switch command {
case "collect":
    var options = CollectOptions()
    var printOnly = false
    var ids: [String] = []
    var except: Set<String> = []
    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--force": options.force = true
        case "--limits-only": options.limitsOnly = true
        case "--print": printOnly = true
        case "--except":
            guard i + 1 < args.count else { stderr("--except needs an id"); exit(2) }
            except.insert(args[i + 1]); i += 1
        case let id where !id.hasPrefix("-"): ids.append(id)
        default: stderr("unknown option \(arg)"); exit(2)
        }
        i += 1
    }
    for id in ids where Refresh.collector(id) == nil {
        stderr("no collector \(id)"); exit(2)
    }
    if !except.isEmpty {
        let settings = Settings.load()
        let base = ids.isEmpty ? Registry.all.map(\.id).filter { !settings.disabled.contains($0) } : ids
        ids = base.filter { !except.contains($0) }
        if ids.isEmpty { exit(0) }
    }
    let opts = options, chosen = ids, write = !printOnly
    let records = blocking { await Refresh.run(ids: chosen, options: opts, write: write) }
    if printOnly {
        for id in records.keys.sorted() { FileHandle.standardOutput.write(records[id]!) }
    } else {
        // The limit alert runs after each usage update.
        for provider in AccountProvider.allCases where records[provider.rawValue] != nil
            && FileManager.default.fileExists(atPath: AccountState.registryPath(provider).path) {
            do { try AccountAlert.alert(provider) } catch { stderr("\(error)") }
        }
    }
case "list":
    for c in Registry.all { print("\(c.id)\t\(c.name)") }
case "account":
    exit(AgentCommands.account(args))
case "default":
    exit(AgentCommands.defaultAgent(args))
case "launch":
    exit(AgentCommands.launch(args))
case "make":
    exit(AgentCommands.make(args))
case "instructions":
    exit(AgentCommands.instructions(args))
default:
    print(usage); exit(2)
}
