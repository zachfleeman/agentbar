import Foundation
import AgentBarCore

// The Cursor and Grok Bot collectors ask as the same Cursor account, found the
// same way here, so the two never describe different people (collectors.py
// cursor_auth_path, cursor_state_db, _cursor_ide_value, cursor_account_name,
// cursor_token).
//
// macOS:
// - The Cursor CLI (`cursor-agent`) keeps its sign-in in the login Keychain by
//   default: generic passwords `cursor-access-token` and `cursor-api-key`
//   (account `cursor-user`). With AGENT_CLI_CREDENTIAL_STORE=file it writes
//   `~/.cursor/auth.json` instead. (Per Cursor's forum staff; not verified
//   here, no cursor-agent on this machine.) The Linux path
//   `$XDG_CONFIG_HOME/cursor/auth.json` is kept as a fallback.
// - The editor keeps its state under ~/Library/Application Support/Cursor.

public enum CursorAuth {
    /// Reads one of the CLI's Keychain items by service. Tests replace it so
    /// they never touch the real Keychain.
    nonisolated(unsafe) public static var keychain: @Sendable (String) -> String? = { service in
        Keychain.password(service: service, account: "cursor-user")
    }

    /// The Cursor CLI's auth.json: CURSOR_AUTH_PATH when set, else the one
    /// that exists of ~/.cursor/auth.json (macOS file store) and
    /// $XDG_CONFIG_HOME/cursor/auth.json (Linux), else the macOS one.
    public static var authPath: URL {
        if let configured = Env.get("CURSOR_AUTH_PATH") { return Paths.expand(configured) }
        let mac = Paths.home.appendingPathComponent(".cursor/auth.json")
        let xdg = Paths.xdgConfigHome.appendingPathComponent("cursor/auth.json")
        return [mac, xdg].first(where: Paths.isFile) ?? mac
    }

    /// The editor's state database: macOS's, else the XDG one.
    public static var stateDB: URL {
        let mac = Paths.libraryAppSupport.appendingPathComponent("Cursor/User/globalStorage/state.vscdb")
        let xdg = Paths.xdgConfigHome.appendingPathComponent("Cursor/User/globalStorage/state.vscdb")
        return [mac, xdg].first(where: Paths.isFile) ?? mac
    }

    /// The editor's own directories (macOS, then XDG).
    public static var editorDirs: [URL] {
        [Paths.libraryAppSupport.appendingPathComponent("Cursor"), Paths.xdgConfigHome.appendingPathComponent("Cursor")]
    }

    /// What the CLI stores: its auth.json when there is one (or
    /// CURSOR_AUTH_PATH names one), else its Keychain items, read as the same
    /// {accessToken, apiKey} shape.
    static func cliAuth(_ path: URL) -> JSONObject {
        if Paths.isFile(path) || Env.get("CURSOR_AUTH_PATH") != nil { return readJSON(path) }
        var auth: JSONObject = [:]
        if let token = keychain("cursor-access-token") { auth["accessToken"] = token }
        if Env.get("CURSOR_API_KEY") != nil, let key = keychain("cursor-api-key") { auth["apiKey"] = key }
        return auth
    }

    // The sign-in the Cursor editor keeps, for people who never ran the CLI.
    // Read-only: the editor may be writing its database right now. No
    // immutable=1, so a live database with an active WAL still reads.
    static func ideValue(_ stateDB: URL, _ key: String) -> String {
        guard let db = CollectorSQLiteDB(stateDB),
              let rows = try? db.rows("SELECT value FROM ItemTable WHERE key = ? LIMIT 1", [key]),
              let value = rows.first?.first else { return "" }
        return sqliteText(value).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func ideToken(_ stateDB: URL) -> String { ideValue(stateDB, "cursorAuth/accessToken") }

    /// The email behind a Cursor token, when the token or editor store names it.
    public static func accountName(_ token: String, stateDB db: URL? = nil) -> String {
        let email = str(JWT.claims(token)["email"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty { return email }
        if Env.get("CURSOR_AUTH_TOKEN") != nil || Env.get("CURSOR_API_KEY") != nil { return "" }
        let db = db ?? stateDB
        if !token.isEmpty && token == ideToken(db) { return ideValue(db, "cursorAuth/cachedEmail") }
        return ""
    }

    /// The token the user exported, the credential the Cursor CLI stores, or
    /// the editor's sign-in, in that order.
    ///
    /// CURSOR_AUTH_TOKEN is a bearer as it stands. CURSOR_API_KEY is not: the
    /// CLI trades it for an access token and keeps that beside the key in its
    /// auth store, so the stored token stands for the key only while it was
    /// traded for this one. The key itself never goes out as a bearer.
    ///
    /// A sign-in that has lapsed gives way to the next one that hasn't:
    /// someone who ran the CLI once and now lives in the editor would otherwise
    /// wait on a token nothing renews. With all of them lapsed, the first one
    /// decides.
    public static func token(authPath path: URL? = nil, stateDB db: URL? = nil) -> String {
        if let bearer = Env.get("CURSOR_AUTH_TOKEN") { return bearer }
        let auth = cliAuth(path ?? authPath)
        let traded = str(auth["accessToken"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let key = Env.get("CURSOR_API_KEY") {
            // With no token traded for this key, any other sign-in is someone
            // else's account than the one the CLI runs as.
            return str(auth["apiKey"]).trimmingCharacters(in: .whitespacesAndNewlines) == key ? traded : ""
        }
        let cli = traded
        if !cli.isEmpty && !JWT.lapsed(cli) { return cli }
        let ide = ideToken(db ?? stateDB)
        if !ide.isEmpty && !JWT.lapsed(ide) { return ide }
        return cli.isEmpty ? ide : cli
    }
}
