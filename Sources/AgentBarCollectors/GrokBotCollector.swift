import Foundation
import AgentBarCore

// Collect Grok Bot usage into one display-ready JSON record
//.
//
// Grok Bot runs on a Cursor account, but its weekly allowance is metered apart
// from Cursor's own plan: the dashboard's GetSandUsageStatus RPC (Sand is Grok
// Bot's internal name) says how much of this week's included usage is gone and
// when it resets. It is asked as the same account the Cursor collector reads,
// found the same way (CursorAuth), so the two never describe different people.
// Grok Bot keeps nothing countable on disk, so the record carries the limit
// alone, and an account without a Grok Bot allowance gives an unused record,
// which the panel skips.

public struct GrokBotCollector: Collector {
    public let id = "grokbot"
    public let name = "Grok Bot"
    public init() {}

    static let authHelp = "Sign in to the Grok Build editor, or run `cursor-agent login`, with your Grok Bot account."
    static let usageURL = "https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus"

    struct Unreadable: Error {}

    static func fetchStatus(_ token: String) async throws -> JSONObject {
        let request = HTTP.request(usageURL, method: "POST", headers: [
            "Content-Type": "application/json",
            "Connect-Protocol-Version": "1",
            "Authorization": "Bearer \(token)",
            "x-cursor-client-type": "cli",
        ], body: Data("{}".utf8))
        guard let status = try await HTTP.json(request, timeout: 15) as? JSONObject else { throw Unreadable() }
        return status
    }

    // The answer is protobuf JSON, which leaves out a field holding zero or
    // false: no included limit means no Grok Bot allowance on this account,
    // and a week with nothing used yet has no percentage at all.
    static func weeklyLimits(_ status: JSONObject) -> [JSONObject] {
        guard GrokCollector.isTrue(status["hasNonZeroIncludedLimit"]) else { return [] }
        let resets = GrokCollector.parseTime(status["nextResetTimestampUtc"])
        return [[
            "label": "Weekly",
            "percent": max(0.0, min(1.0, finite(status["usagePercent"]) / 100)),
            "resetsAt": resets.map(ISOTime.string) ?? "",
        ]]
    }

    public func collect(_ options: CollectOptions) async -> JSONObject {
        var record = baseRecord(id, name, ["hasPromptStats": false])
        // Without a sign-in there is no telling whether this account has Grok
        // Bot at all, so the machine reads as not using it; the Cursor
        // collector is the one that asks for a sign-in.
        let token = CursorAuth.token()
        if token.isEmpty { return record }
        let accountName = CursorAuth.accountName(token)

        let cache = LimitsCache(id, JWT.accountKey(token))
        // A kept week that has ended is a fresh allowance, so it comes back at
        // zero with no reset time until a check says when the next one ends.
        // One with no known end is kept as it is.
        let kept = cache.limits
        let fetchedAt = cache.fetchedAt
        let keptTier = str(cache.data["tierLabel"])

        // A panel opened and shut repeatedly must not turn into a request per
        // flick, so an answer this recent is the answer, even one saying the
        // account has no Grok Bot.
        if cache.fresh(options.force, allowEmpty: true) {
            record["ready"] = !kept.isEmpty
            record["tierLabel"] = keptTier
            record["limits"] = kept
            record["limitsFetchedAt"] = fetchedAt
            if !accountName.isEmpty && !kept.isEmpty { record["accountName"] = accountName }
            return record
        }

        var retry = false
        let status: String, detail: String
        if JWT.lapsed(token) {
            status = Status.limitsPaused
            detail = "Cursor's access token has lapsed. Open the Grok Build editor, or run `cursor-agent`, to renew it; signing in again is not needed."
        } else {
            do {
                let answer = try await Self.fetchStatus(token)
                let limits = Self.weeklyLimits(answer)
                let tier = str(answer["grokPlanLabel"])
                // The cache only backs later runs; failing to keep it never
                // costs this run's live answer.
                record["ready"] = !limits.isEmpty
                record["tierLabel"] = tier
                record["limits"] = limits
                record["limitsFetchedAt"] = cache.save(limits, extra: ["tierLabel": tier])
                if !accountName.isEmpty && !limits.isEmpty { record["accountName"] = accountName }
                return record
            } catch let error as HttpError {
                if error.status == 401 || error.status == 403 {
                    (status, detail) = (Status.signInExpired, "Cursor refused the saved sign-in. " + Self.authHelp)
                } else if error.status != 0 {
                    (status, detail) = ("", "Cursor's dashboard returned status \(error.status).")
                } else if error.transport {
                    // No route, no DNS, refused, reset or timed out: nothing
                    // answered, so the panel tries again soon.
                    (status, detail) = ("", "Couldn't reach Cursor's dashboard. Retrying shortly.")
                    retry = true
                } else {
                    // A reply cut short or one that isn't the expected JSON came
                    // from a server that answered.
                    (status, detail) = ("", "Cursor's dashboard sent a reply that couldn't be read.")
                }
            } catch {
                (status, detail) = ("", "Cursor's dashboard sent a reply that couldn't be read.")
            }
        }

        // A failed check keeps the last good limit, marked stale so the panel
        // gives its age on hover. With nothing kept the record stays unused, so
        // a Cursor account that never had Grok Bot doesn't appear on a blip.
        record["ready"] = !kept.isEmpty
        record["tierLabel"] = kept.isEmpty ? "" : keptTier
        record["usageStatusText"] = !status.isEmpty ? status : (kept.isEmpty ? Status.limitsUnavailable("Grok Bot") : "")
        record["authHelpText"] = detail + (kept.isEmpty ? "" : " Showing the last known limit.")
        record["limits"] = kept
        record["limitsStale"] = true
        record["limitsFetchedAt"] = kept.isEmpty ? 0 : fetchedAt
        if !accountName.isEmpty && !kept.isEmpty { record["accountName"] = accountName }
        if retry { record["retryAdvised"] = true }
        return record
    }
}
