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
check(!Ranking.agents(catalog, prefs).contains { $0.name == "Codex" }, "Coding-only agents hidden")
let dsh = Ranking.agents(catalog, prefs).first { $0.name == "DeepSeek Harness" }
check(dsh != nil && dsh?.result(.personal, wonder: false) == nil, "DeepSeek is general purpose without an invented personal score")
check(dsh?.result(.coding, wonder: false)?.score == 51.6, "DeepSeek coding score remains separate")
prefs.coding = true
check(Ranking.agents(catalog, prefs).contains { $0.name == "Codex" }, "Coding can be enabled")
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
let hot = try JSONDecoder().decode([HFTrendingModel].self, from: Data(#"[{"id":"demo/model","likes":12,"downloads":40,"pipeline_tag":"text-generation"}]"#.utf8))
check(hot.first?.entry.id == "hf/model/demo/model", "Trending model schema")
check(hot.first?.summary == "text-generation · ♥ 12", "Trending model metadata")
var rankPrefs = Preferences(); rankPrefs.pins = []
let longRank = Ranking.agents(catalog, rankPrefs, metric: 2)
let longScores = longRank.compactMap { $0.result(.personal, wonder: false)?.values[2] }
check(longScores == longScores.sorted(by: >), "Long-session ranking uses selected metric")
var lists = Preferences()
lists.groups.append(WatchGroup(name: collection.title))
lists.importList(collection)
lists.importList(collection)
check(lists.groups.count == 2 && lists.groups[0].members.isEmpty && lists.groups[1].members.count == 2, "Repeated import preserves unrelated same-name list")
let pre433 = try JSONDecoder().decode(WatchGroup.self, from: Data(#"{"id":"229CC72B-4A11-4DA0-B805-AC6DCE015F60","name":"Old","members":[]}"#.utf8))
check(pre433.collectionSlug == nil, "Existing lists remain readable")
let search = HFQuery(name: "  Qwen  ", use: .text, scale: .medium)
let searchURL = try search.url()
let params = URLComponents(url: searchURL, resolvingAgainstBaseURL: false)!.queryItems!
check(params.contains(.init(name:"search",value:"Qwen")) && params.contains(.init(name:"pipeline_tag",value:"text-generation")) && params.contains(.init(name:"num_parameters",value:"min:3B,max:8B")), "Combined HF search")
let filterURL = try HFQuery(scale: .tiny).url()
check(filterURL.absoluteString.contains("trendingScore") && !HFQuery(name:"  ").active, "Size alone and Hot reset")
let encoded = try HFQuery(name:"a+b&c").url()
check(encoded.absoluteString.contains("a%2Bb%26c"), "Escaped search")
let sized = try JSONDecoder().decode(HFTrendingModel.self, from: Data(#"{"id":"demo","safetensors":{"total":7000000000}}"#.utf8))
check(sized.sizeLabel == "7B" && hot.first?.sizeLabel == nil, "Model size and missing metadata")
print("HF_TEST_URL=" + searchURL.absoluteString)
let expanded = ArenaBoard.complete(catalog)
let board = ArenaBoard.leaders(expanded, hidden: [])
check(board.count == 10 && Set(board.map(\.id)).count == 10, "Ten distinct configurations")
check(board.compactMap(ArenaBoard.rank) == Array(1...10), "Arena rank order")
check(board[1].info == "Max" && board[7].info == "Medium", "Astra modes remain distinct")
check(ArenaBoard.leaders(expanded,hidden:[board[0].id]).first?.id == board[1].id, "Hide preserves source rank")
