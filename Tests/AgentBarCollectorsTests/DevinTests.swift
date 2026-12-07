import Foundation
import XCTest
@testable import AgentBarCollectors
@testable import AgentBarCore

final class DevinTests: XCTestCase {
    typealias F = CGCDFixture

    override func setUp() { F.sandbox() }

    // Just enough protobuf to write a UserStatus.
    enum P {
        static func varint(_ v: UInt64) -> [UInt8] {
            var v = v, out: [UInt8] = []
            while v >= 0x80 { out.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
            out.append(UInt8(v))
            return out
        }
        static func int(_ field: UInt64, _ v: Int64) -> [UInt8] { varint(field << 3) + varint(UInt64(bitPattern: v)) }
        static func bytes(_ field: UInt64, _ b: [UInt8]) -> [UInt8] { varint(field << 3 | 2) + varint(UInt64(b.count)) + b }
        static func text(_ field: UInt64, _ s: String) -> [UInt8] { bytes(field, Array(s.utf8)) }
    }

    var cacheDir: URL { Paths.home.appendingPathComponent(".cache/devin/cli") }
    var dataDir: URL { Paths.home.appendingPathComponent(".local/share/devin/cli") }

    func writeStatus(_ name: String, _ payload: [UInt8], fetchedAt: Double = Date().timeIntervalSince1970) {
        F.write(cacheDir.appendingPathComponent("user_status.\(name).bin"),
                ["payload": Data(payload).base64EncodedString(), "fetched_at_secs": Int(fetchedAt)])
    }

    func devin() -> JSONObject { F.collect(DevinCollector()) }

    func testUnused() {
        let record = devin()
        XCTAssertEqual(record["ready"] as? Bool, false)
        XCTAssertEqual(record["usageStatusText"] as? String, "")
    }

    func testQuotaPlan() {
        let reset = Int64(Date().timeIntervalSince1970) + 3600
        let plan = P.text(2, "Devin Pro") + P.int(35, 2)
        let planStatus = P.bytes(1, plan) + P.int(14, 40) + P.int(17, reset) + P.int(18, reset + 86400)  // weekly: nothing left
        writeStatus("a", P.int(10, 17) + P.bytes(13, planStatus) + [0x0D, 1, 2, 3, 4] + P.int(99, 5))
        let record = devin()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["tierLabel"] as? String, "Devin Pro")
        XCTAssertEqual(F.limits(record).map { str($0["label"]) }, ["Daily", "Weekly"])
        XCTAssertEqual(F.percent(record, 0), 0.6, accuracy: 1e-9)
        XCTAssertEqual(F.percent(record, 1), 1.0, accuracy: 1e-9)
        XCTAssertEqual(F.limits(record)[0]["resetsAt"] as? String, ISOTime.string(Date(timeIntervalSince1970: Double(reset))))
        XCTAssertEqual(record["limitsStale"] as? Bool, false)
    }

    func testCreditPlanHiddenWindowAndTierByNumber() {
        let end = Int64(Date().timeIntervalSince1970) + 10 * 86400
        let plan = P.int(1, 16) + P.int(36, 1) + P.int(12, 500)  // daily hidden, 500 prompt credits
        let planStatus = P.bytes(1, plan) + P.bytes(3, P.int(1, end)) + P.int(6, 125) + P.int(17, 1) + P.int(18, end)
        writeStatus("b", P.bytes(13, planStatus), fetchedAt: Date().timeIntervalSince1970 - 3600)
        let record = devin()
        XCTAssertEqual(record["tierLabel"] as? String, "Devin Pro")
        XCTAssertEqual(F.limits(record).map { str($0["label"]) }, ["Weekly", "Prompt credits"])
        XCTAssertEqual(F.percent(record, 1), 0.25, accuracy: 1e-9)
        XCTAssertEqual(record["limitsStale"] as? Bool, true)
    }

    func testSignInDatesTheCache() {
        // A cache fetched well before the current sign-in is the previous
        // account's.
        F.writeText(Paths.home.appendingPathComponent(".local/share/devin/credentials.toml"), "x = 1\n")
        writeStatus("old", P.bytes(13, P.bytes(1, P.text(2, "Old")) + P.int(17, Int64(Date().timeIntervalSince1970) + 60)),
                    fetchedAt: Date().timeIntervalSince1970 - 3600)
        let record = devin()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "Devin limits unavailable")
        XCTAssertTrue((record["authHelpText"] as! String).contains("Start Devin"))
    }

    func testSessionsDatabase() {
        let now = ISOTime.string(Date())
        F.sqlite(dataDir.appendingPathComponent("sessions.db"), """
            CREATE TABLE message_nodes (session_id TEXT, created_at TEXT, chat_message TEXT);
            CREATE TABLE prompt_history (session_id TEXT, timestamp TEXT);
            INSERT INTO message_nodes VALUES ('s1', '\(now)', '{"metadata":{"generation_model":"swe-1","metrics":{"input_tokens":100,"output_tokens":20,"cache_read_tokens":5,"cache_creation_tokens":1}}}');
            INSERT INTO message_nodes VALUES ('s1', NULL, '{"metadata":{"metrics":{"input_tokens":999}}}');
            INSERT INTO message_nodes VALUES ('s1', '\(now)', '{"role":"user"}');
            INSERT INTO prompt_history VALUES ('s1', '\(now)');
            INSERT INTO prompt_history VALUES ('s2', '\(now)');
            """)
        let record = devin()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["hasLocalStats"] as? Bool, true)
        XCTAssertEqual(record["todayPrompts"] as? Int, 2)
        XCTAssertEqual(record["totalSessions"] as? Int, 2)
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 126)
        XCTAssertEqual((record["modelUsage"] as! [String: [String: Int]])["swe-1"],
                       ["inputTokens": 100, "outputTokens": 20, "cacheReadInputTokens": 5, "cacheCreationInputTokens": 1])
        XCTAssertEqual(record["usageStatusText"] as? String, "Waiting for auth")
    }

    func testLegacyLayoutAndUnreadable() {
        let now = ISOTime.string(Date())
        F.sqlite(Paths.home.appendingPathComponent(".local/share/devin/cli_sessions.db"), """
            CREATE TABLE sessions (id TEXT, model TEXT, created_at TEXT, last_activity_at TEXT, total_tokens INTEGER);
            CREATE TABLE messages (session_id TEXT, role TEXT, timestamp TEXT);
            INSERT INTO sessions VALUES ('a', 'm', '\(now)', '\(now)', 500);
            INSERT INTO messages VALUES ('a', 'assistant', '\(now)');
            INSERT INTO messages VALUES ('a', 'user', '\(now)');
            """)
        var record = devin()
        XCTAssertEqual(record["todayTotalTokens"] as? Int, 500)
        XCTAssertEqual(record["todayPrompts"] as? Int, 1)

        F.sandbox()
        F.writeText(dataDir.appendingPathComponent("sessions.db"), "not a database at all, just text")
        record = devin()
        XCTAssertEqual(record["ready"] as? Bool, true)
        XCTAssertEqual(record["usageStatusText"] as? String, "Devin unavailable")
    }

    func testMacLibraryFallbackAndEnvFirst() {
        let reset = Int64(Date().timeIntervalSince1970) + 3600
        let payload = P.bytes(13, P.bytes(1, P.text(2, "Mac")) + P.int(17, reset))
        let mac = Paths.home.appendingPathComponent("Library/Caches/devin/cli")
        F.write(mac.appendingPathComponent("user_status.x.bin"), ["payload": Data(payload).base64EncodedString(), "fetched_at_secs": Int(Date().timeIntervalSince1970)])
        XCTAssertEqual(devin()["tierLabel"] as? String, "Mac")
        let custom = Paths.home.appendingPathComponent("custom")
        setenv("DEVIN_CACHE_DIR", custom.path, 1)
        XCTAssertEqual(devin()["tierLabel"] as? String, "")
    }

    func testProtoParserSurvivesTruncation() {
        // A length past the end, and a varint cut short, end the walk.
        XCTAssertTrue(DevinCollector.protoFields([0x6A, 0xFF, 0xFF, 0x03, 1, 2]).count == 1)
        XCTAssertTrue(DevinCollector.protoFields([0x08, 0x80]).isEmpty)
        let negative = DevinCollector.protoFields(P.int(1, -5))
        XCTAssertEqual(DevinCollector.varint(negative, 1), -5)
    }
}
