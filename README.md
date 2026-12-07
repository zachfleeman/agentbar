# AgentBar

A macOS menu bar app for every AI coding subscription on the machine: rate-limit
meters and reset times, prepaid balances, pay-as-you-go spend, and local token
history for Claude, Codex, Grok, Kimi, Cursor, Grok Bot, Copilot, Muse, Gemini
(Antigravity), Devin, OpenCode, Z.ai, Ollama Cloud, MiniMax, OpenRouter and
Synthetic.

## Install

```sh
brew tap zachfleeman/agentbar https://github.com/zachfleeman/agentbar
brew install --cask agentbar
```

Right-click the menu bar icon for Open at Login, Settings… and Quit.

## Build

```sh
swift test
scripts/bundle.sh          # builds build/AgentBar.app
scripts/release.sh 0.1.0   # signed, notarized zip + Casks/agentbar.rb
open build/AgentBar.app
```

The `agentbar` command line ships inside the app (`Contents/Resources/bin`):

```sh
agentbar collect [--force] [--limits-only] [id…]   # write usage records
agentbar account list|add|use|rename|remove|threshold …
agentbar default agent [<id>|--select <line>]
agentbar launch --agent <id> [--account <id>] | --desktop <id>
```

Records live in `~/Library/Application Support/AgentBar/usage/`, caches in
`~/Library/Caches/AgentBar/`, settings in `~/.config/agentbar/settings.json`.
Credentials are only ever read (Claude Code's from the login Keychain); a token
goes nowhere but its own provider's usage endpoint.
