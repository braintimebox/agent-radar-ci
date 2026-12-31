import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    guard condition() else { fatalError("FAIL: " + label) }
    print("PASS: " + label)
}
let rows = try JSONDecoder().decode([LegacyItem].self, from: Data(contentsOf: URL(fileURLWithPath: "App/catalog.json")))
let catalog = Product.catalog(rows)
check(catalog.count == rows.count - 2, "Hermes and OpenClaw deduplicated")
let hermes = catalog.first { $0.name == "Hermes" }!
check(hermes.evals.count == 2, "Hermes retains both independent eval records")
check(hermes.result(.personal, wonder: false)?.score == 19.7, "Personal score preserved")
check(hermes.result(.coding, wonder: false)?.score == 49.4, "Coding score preserved")
var prefs = Preferences()
check(prefs.personal && !prefs.coding, "Coding off by default")
check(!Ranking.agents(catalog, prefs).contains { $0.name == "DeepSeek Harness" }, "Coding-only agents hidden")
prefs.coding = true
check(Ranking.agents(catalog, prefs).contains { $0.name == "DeepSeek Harness" }, "Coding can be enabled")
prefs.personal = false; prefs.normalizeBenchmark()
check(prefs.benchmark == .coding, "Benchmark follows enabled filters")
check(!Ranking.agents(catalog, prefs).contains { $0.name == "Dots" }, "Personal filter works")
check(!Ranking.agents(catalog, prefs).contains { $0.kind == .memory }, "Memory never enters agent ratings")
prefs.coding = false
check(Ranking.agents(catalog, prefs).isEmpty, "Both filters disabled")
let muse = catalog.first { $0.name == "Muse" }!
check(muse.result(.personal, wonder: false)?.score == 28.9 && muse.result(.personal, wonder: true)?.score == 65.1, "Muse variants explicit")
let old = Data(#"{"pins":["0/hermes","1/hermes"],"hidden":[],"added":[],"wonder":true,"modes":[0,0,0]}"#.utf8)
let migrated = Preferences.migrate(old)
check(migrated.pins == ["agent/hermes"] && migrated.wonder, "Migration preserves preferences without duplicate pins")
let likes = try JSONDecoder().decode([HFLike].self, from: Data(#"[{"createdAt":"2026-12-29T11:26:23.000Z","repo":{"name":"demo/model","type":"model"}},{"repo":{"name":"demo/space","type":"space"}}]"#.utf8))
check(likes.count == 2 && likes[0].repo.name == "demo/model", "Observed HF likes schema")
let collection = try JSONDecoder().decode(HFCollection.self, from: Data(#"{"slug":"demo/list-id","title":"List","items":[{"id":"demo/model","type":"model"},{"id":"demo/model","type":"model"},{"id":"demo/model","type":"space"}]}"#.utf8))
check(collection.uniqueEntries.count == 2, "Deduplicate by type and repo")
let snap = HFSnapshot(username: "demo", fetchedAt: Date(), likes: [HFEntry(type: "model", repo: "demo/model")], collections: [collection])
check(snap.entries.count == 2, "Cross-source deduplication")
let decoded = try JSONDecoder().decode(HFSnapshot.self, from: JSONEncoder().encode(snap))
check(decoded.entries == snap.entries, "Offline cache round trip")
let current = URL(string: "https://huggingface.co/api/users/demo/likes")!
check(HFClient.nextURL("<https://huggingface.co/api/users/demo/likes?cursor=abc>; rel=\"next\"", relativeTo: current)?.query == "cursor=abc", "Pagination")
check(!HFClient.allowed(URL(string: "https://example.com/api/users/demo/likes")!), "Reject foreign pagination host")
check(HFClient.validUsername("test-user_1") && !HFClient.validUsername("../admin"), "Username validation")
check(HFEntry(type: "space", repo: "demo/model").url?.absoluteString == "https://huggingface.co/spaces/demo/model", "Space URL")
print("Core checks complete")
