cask "agentbar" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/@REPO@/releases/download/v#{version}/AgentBar-#{version}.zip"
  name "AgentBar"
  desc "Menu bar usage, limits and balances for AI coding subscriptions"
  homepage "https://github.com/@REPO@"

  depends_on macos: :sonoma

  app "AgentBar.app"
  binary "#{appdir}/AgentBar.app/Contents/Resources/bin/agentbar"

  uninstall quit: "dev.agentbar"

  zap trash: [
    "~/.config/agentbar",
    "~/Library/Application Support/AgentBar",
    "~/Library/Caches/AgentBar",
    "~/Library/Preferences/dev.agentbar.plist",
  ]

  caveats <<~EOS
    AgentBar lives in the menu bar. Right-click its icon for Open at Login,
    Settings… (~/.config/agentbar/settings.json) and Quit.
    It reads each agent's own sign-in (Claude Code's from the login Keychain)
    and never writes to them. The `agentbar` command manages accounts:
      agentbar account list claude
  EOS
end
