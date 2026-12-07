import Foundation
import AgentBarCore

/// Run every enabled collector at once and write each record to Paths.usageDir/<id>.json.
public enum Refresh {
    public static func collector(_ id: String) -> (any Collector)? { Registry.all.first { $0.id == id } }

    /// Run collectors (all enabled ones when `ids` is empty) and write their
    /// records. Returns each record's JSON line by id.
    @discardableResult
    public static func run(ids: [String] = [], options: CollectOptions = CollectOptions(), write: Bool = true) async -> [String: Data] {
        let settings = Settings.load()
        let chosen = Registry.all.filter { c in
            ids.isEmpty ? !settings.disabled.contains(c.id) : ids.contains(c.id)
        }
        let records = await withTaskGroup(of: (String, Data).self) { group in
            for collector in chosen {
                group.addTask { (collector.id, encodeRecord(await collector.collect(options))) }
            }
            var out: [String: Data] = [:]
            for await (id, record) in group { out[id] = record }
            return out
        }
        if write {
            for (id, record) in records {
                do { try writeAtomically(Paths.usageDir.appendingPathComponent("\(id).json"), record) }
                catch { warn("could not write \(id) record (\(error))") }
            }
            if ids.isEmpty {
                for id in settings.disabled { try? FileManager.default.removeItem(at: Paths.usageDir.appendingPathComponent("\(id).json")) }
            }
        }
        return records
    }
}
