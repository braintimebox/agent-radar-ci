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
let search = HFQuery(name: "  Qwen  ", tasks: [.text], scale: .medium)
let searchURL = try search.urls()[0]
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
let obsolete = Product(id: "agent/nubobot", name: "NuboBot", kind: .agent, info: "Ожидает Eval", evals: [])
var upgraded = Preferences()
check(!upgraded.pins.contains(obsolete.id) && !upgraded.custom.contains(where: {$0.id == obsolete.id}), "Fresh catalog excludes automatic NuboBot")
upgraded.custom.append(obsolete)
upgraded.pins.formUnion([obsolete.id, "agent/instinct"])
upgraded.groups.append(WatchGroup(name:"Personal", members:["agent/instinct"]))
upgraded.hfBookmarks["test"] = HFEntry(type:"model",repo:"demo/model")
var grouped = upgraded
grouped.groups[0].members.insert(obsolete.id)
grouped.removeLegacySeed()
check(grouped.custom.contains(where: {$0.id == obsolete.id}), "Explicit list membership preserved")
let before = try JSONEncoder().encode(upgraded)
var after = try JSONDecoder().decode(Preferences.self,from:before)
after.removeLegacySeed()
check(!after.pins.contains(obsolete.id) && !after.custom.contains(where: {$0.id == obsolete.id}), "Remove old seed")
check(after.pins.contains("agent/instinct") && after.groups.first?.members == ["agent/instinct"] && after.hfBookmarks["test"] != nil, "Preserve favorites, groups and HF")
after.custom.append(obsolete)
after.removeLegacySeed()
check(after.custom.contains(where: {$0.id == obsolete.id}), "Once only, respects later manual addition")
var rangeCheck = HFScale.any
rangeCheck.move(lower: true, to: 8)
rangeCheck.move(lower: false, to: 22)
check(rangeCheck.bounds == "min:3B,max:32B", "Custom parameter range")
let multi = try HFQuery(name:"demo",tasks:[.text,.image],scale:rangeCheck).urls()
check(multi.count == 2 && multi.allSatisfy { $0.absoluteString.contains("num_parameters") }, "Multiple tasks with shared size")
rangeCheck.move(lower: true, to: 100)
rangeCheck.move(lower: false, to: -10)
check(rangeCheck.low < rangeCheck.high && HFScale.any.bounds == nil, "Handles cannot cross and reset removes bounds")
for count in 0...10 {
    var sample = Preferences()
    sample.pins = Set(board.prefix(count).map(\.id))
    let sections = ArenaBoard.sections(expanded, sample)
    check(sections.favorites.count == min(count,3) && sections.top.count == 10-min(count,3) && Set((sections.favorites + sections.top).map(\.id)).count == 10, "No duplicates with \(count) pins")
}
let flash = expanded.first { $0.name == "DeepSeek V4.1 Flash" }!
check(ArenaBoard.rank(flash) == 30 && ArenaBoard.score(flash) == 1154, "Flash outside top ten")
check(expanded.filter { $0.kind == .model }.allSatisfy { ArenaBoard.score($0) != nil && ArenaBoard.rank($0) != nil }, "All bundled model scores")
var screenshotPrefs = Preferences()
screenshotPrefs.pins = [board[0].id, board[1].id, flash.id]
let screen = ArenaBoard.sections(expanded, screenshotPrefs)
check(screen.favorites.compactMap(ArenaBoard.rank) == [1,2,30] && screen.top.compactMap(ArenaBoard.rank) == Array(3...9), "Screenshot 3 + 7 ranks")
let videoURLs = try HFQuery(name:"demo",tasks:[.video,.text]).urls()
check(videoURLs.allSatisfy { $0.absoluteString.contains("sort=trendingScore") && $0.absoluteString.contains("direction=-1") }, "Search and tasks keep Hot order")
let trending = try JSONDecoder().decode([HFTrendingModel].self, from: Data(#"[{"id":"a","trendingScore":1},{"id":"b","trendingScore":42},{"id":"a","trendingScore":2}]"#.utf8))
check(HFTrendingModel.mergeHot(trending).map(\.id) == ["b","a"], "Merge by trend without repeats")

let miniFit = AgentFit.extra[0]
check(AgentFit(hermes,[Need.manual.rawValue:1]).group == 0, "Default mandatory evidence")
let strictFit = [Need.manual.rawValue:3]
check(AgentFit(hermes,strictFit).group == 1, "Delegation does not establish manual mode")
check(AgentFit(hermes,[Need.local.rawValue:3]).group == 2, "Required local execution excludes server")
check(AgentFit(miniFit,[Need.learn.rawValue:3]).group == 1, "Skills do not imply verified adaptation")
let previewFit = [miniFit.id+"/stage":2]
check(AgentFit.ranked([miniFit],previewFit).isEmpty, "Hide beta")
check(AgentFit.ranked([miniFit],previewFit.merging(["beta":1]) { a,_ in a }).count == 1, "Show beta")
check(AgentFit.ranked([miniFit,hermes],[:]).first?.id == hermes.id, "Weighted preference")

check(!ArchitectureBoard.full(hermes.id,[:]), "No architecture match without evidence")
let archValues = Dictionary(uniqueKeysWithValues: ArchitectureCriterion.allCases.map { (ArchitectureBoard.key(hermes.id,$0),1) })
check(ArchitectureBoard.full(hermes.id,archValues), "All criteria needed")
var missingArch = archValues
missingArch[ArchitectureBoard.key(hermes.id,.manual)] = 0
check(!ArchitectureBoard.full(hermes.id,missingArch), "Manual evidence is mandatory")
let latestCatalog = AnalysisBoard.complete(ArchitectureBoard.complete(expanded))
check(latestCatalog.contains { $0.name == "Rakazo" }, "Discovery independent of Eval")
let prices = AnalysisBoard.sorted(latestCatalog.filter { $0.kind == .model },.price).compactMap { AnalysisBoard.metric($0,.price) }
check(prices == prices.sorted(by:>) && prices.first == 32.67 && prices.last == 0.0932, "AA price descending")
let qualities = AnalysisBoard.sorted(latestCatalog.filter { $0.kind == .model },.quality).compactMap { AnalysisBoard.metric($0,.quality) }
check(qualities == qualities.sorted(by:>) && qualities.first == 65, "AA quality descending")
var modelPrefs = Preferences(); modelPrefs.pins = [Product.key("GPT-6.2 Sol",.model)]
let aaTop = AnalysisBoard.sections(latestCatalog,modelPrefs,.price)
check(aaTop.favorites.count == 1 && aaTop.top.allSatisfy { AnalysisBoard.metric($0,.price) != nil && !modelPrefs.pins.contains($0.id) }, "Known cost only, no duplicate favorites")
var advancedHF = HFQuery()
advancedHF.format = "GGUF"; advancedHF.runtime = "llama.cpp"; advancedHF.toolCalling = true; advancedHF.sort = "downloads"
let advancedURL = try advancedHF.urls()[0].absoluteString
check(advancedURL.contains("filter=gguf") && advancedURL.contains("filter=tool-use") && advancedURL.contains("sort=downloads"), "Advanced HF URL parameters")
let referencePrefs = Preferences()
check(referencePrefs.pins == ["agent/dots","agent/grok bot","agent/hermes"], "A4.8 default favorites")
let referenceDiscovery = ArchitectureBoard.discovery(ArchitectureBoard.complete([]))
check(referenceDiscovery.prefix(6).map(\.name) == ["Rakazo","OpenHuman","Paperclip","Turnstone","Open Minis","Ox"], "Reference candidates in intended order")
check(referenceDiscovery.allSatisfy{ !ArchitectureBoard.full($0.id,[:]) }, "No fictional architecture match")

check(ModelSort.allCases == [.quality,.price],"Quality, Price only")
check(AnalysisBoard.results.filter { $0.cost != nil }.count == 20,"AA verified costs")
let profileDefaults = UserDefaults(suiteName:"profile-test-58")!
profileDefaults.removePersistentDomain(forName:"profile-test-58")
var custom58 = HFQuery.restore(defaults:profileDefaults)
check(custom58.hardware == "Custom Profile","Custom profile default")
custom58.profileName = "ASUS"; custom58.name = "transient"; custom58.ram = 16; custom58.reserve = 4; custom58.context = 16; custom58.quant = "Q5"
custom58.persist(defaults:profileDefaults)
let restored58 = HFQuery.restore(defaults:profileDefaults)
check(restored58.displayName == "ASUS" && restored58.name.isEmpty && restored58.ram-restored58.reserve == 12 && restored58.context == 16 && restored58.quant == "Q5","Profile persistence")
custom58.hardware = "Mac M1"; custom58.persist(defaults:profileDefaults)
check(HFQuery.restore("local.custom58",defaults:profileDefaults).displayName == "ASUS","Custom retained after preset")
profileDefaults.removePersistentDomain(forName:"profile-test-58")
print("4.8.3 profile and ranking tests passed")
