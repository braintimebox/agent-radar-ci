import Foundation

enum Benchmark: String, Codable, CaseIterable, Identifiable {
    case personal = "PersonalAgentEval"
    case coding = "Harness Leaderboard"
    case models = "Agent Arena"
    var id: String { rawValue }
    var url: URL {
        switch self {
        case .personal: return URL(string: "https://paeval.com/benchmarks/personal-agent-eval-expanded")!
        case .coding: return URL(string: "https://harness-hub-harness-leaderboard.hf.space/")!
        case .models: return URL(string: "https://arena.ai/leaderboard/agent?mode=thought")!
        }
    }
    var snapshot: String {
        switch self { case .personal: return "13.12.2026"; case .coding: return "v0.1.24"; case .models: return "23.12.2026" }
    }
}

struct LegacyItem: Codable {
    let name: String
    let kind: Int
    let v: [Double]
    let info: String
}
enum ProductKind: String, Codable { case agent, model, memory }
struct EvalResult: Codable, Identifiable {
    let benchmark: Benchmark
    let configuration: String
    let values: [Double]
    var id: String { benchmark.rawValue + "/" + configuration }
    var score: Double? { values.first }
    var labels: [String] {
        switch benchmark {
        case .personal: return ["Общий", "Разовые", "Долгие"]
        case .coding: return ["Общий", "Цена попытки", "Надёжность 3/3", "Terminal-Bench", "DeepSWE"]
        case .models: return ["Индекс", "Цена задачи"]
        }
    }
    func format(_ index: Int) -> String {
        guard values.indices.contains(index) else { return "—" }
        if index == 1 && benchmark != .personal { return "$" + String(values[index]) }
        if benchmark == .models { return String(Int(values[index])) }
        return String(format: "%.1f%%", values[index])
    }
}
struct Product: Codable, Identifiable {
    let id: String
    let name: String
    let kind: ProductKind
    var info: String
    var evals: [EvalResult]
    static func key(_ name: String, _ kind: ProductKind) -> String { kind.rawValue + "/" + name.lowercased() }
    func result(_ benchmark: Benchmark, wonder: Bool) -> EvalResult? {
        evals.first { $0.benchmark == benchmark && (name != "Muse" || $0.configuration == (wonder ? "Wonder" : "Spark")) }
    }
    var supportsPersonal: Bool {
        kind == .agent && (id == "agent/deepseek harness" || evals.isEmpty || evals.contains { $0.benchmark == .personal })
    }
    var supportsCoding: Bool { evals.contains { $0.benchmark == .coding } }
    func enabled(in prefs: Preferences) -> Bool {
        kind != .agent || (prefs.personal && supportsPersonal) || (prefs.coding && supportsCoding)
    }
    var searchText: String {
        name + " " + info + (name == "Muse" ? " Meta Muse Spark Wonder" : "") + (name == "Hermes" ? " Nous Hermes Agent" : "")
    }
    static func catalog(_ rows: [LegacyItem]) -> [Product] {
        var index: [String: Product] = [:]
        for row in rows {
            let kind: ProductKind = row.kind == 2 ? .model : row.kind == 3 ? .memory : .agent
            let key = Product.key(row.name, kind)
            let benchmark: Benchmark = row.kind == 1 ? .coding : row.kind == 2 ? .models : .personal
            let config = row.name == "Muse" ? "Spark" : row.kind == 2 ? row.info : "Конфигурация не уточнена"
            var p = index[key] ?? Product(id: key, name: row.name, kind: kind, info: row.info, evals: [])
            if !row.v.isEmpty { p.evals.append(EvalResult(benchmark: benchmark, configuration: config, values: row.v)) }
            if row.name == "Muse" && row.kind == 0 && !row.v.isEmpty {
                p.evals.append(EvalResult(benchmark: .personal, configuration: "Wonder", values: [65.1, 66.1, 62.8]))
            }
            index[key] = p
        }
        return index.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
struct WatchGroup: Codable, Identifiable {
    var id = UUID()
    var name: String
    var members: Set<String> = []
    var collectionSlug: String? = nil
}
struct Preferences: Codable {
    var pins: Set<String> = ["agent/dots","agent/grok bot","agent/hermes"]
    var hidden: Set<String> = []
    var custom: [Product] = ["OpenBot","OpenHuman"].map { Product(id: Product.key($0, .agent), name: $0, kind: .agent, info: "Ожидает Eval", evals: []) }
    var personal = true
    var coding = false
    var wonder = false
    var benchmark = Benchmark.personal
    var groups: [WatchGroup] = []
    var hfUsername = ""
    var hfBookmarks: [String: HFEntry] = [:]
    var hfGroupEntries: [String: HFEntry] = [:]
    var removedLegacySeed: Bool? = nil
    mutating func removeLegacySeed() {
        guard removedLegacySeed != true else { return }
        removedLegacySeed = true
        let key = "agent/nubobot"
        guard !groups.contains(where: { $0.members.contains(key) }),
              let i = custom.firstIndex(where: { $0.id == key && $0.name == "NuboBot" && $0.info == "Ожидает Eval" && $0.evals.isEmpty }) else { return }
        custom.remove(at: i)
        pins.remove(key)
        hidden.remove(key)
    }
    mutating func importList(_ collection: HFCollection) {
        let items = collection.uniqueEntries
        for item in items { hfGroupEntries[item.id] = item }
        let ids = Set(items.map(\.id))
        if let i = groups.firstIndex(where: { $0.collectionSlug == collection.slug }) {
            groups[i].members.formUnion(ids)
        } else {
            var title = collection.title
            var suffix = 2
            while groups.contains(where: { $0.name == title }) {
                title = collection.title + " (" + String(suffix) + ")"
                suffix += 1
            }
            groups.append(WatchGroup(name: title, members: ids, collectionSlug: collection.slug))
        }
    }
    static func migrate(_ data: Data?) -> Preferences {
        guard let data, let old = try? JSONDecoder().decode(LegacyPrefs.self, from: data) else { return Preferences() }
        var p = Preferences()
        func key(_ s: String) -> String? {
            let a = s.split(separator: "/", maxSplits: 1)
            guard a.count == 2, let k = Int(a[0]) else { return nil }
            let kind: ProductKind = k == 2 ? .model : k == 3 ? .memory : .agent
            return Product.key(String(a[1]), kind)
        }
        p.pins = Set(old.pins.compactMap(key))
        p.hidden = Set(old.hidden.compactMap(key)).subtracting(p.pins)
        p.custom = Product.catalog(old.added)
        p.wonder = old.wonder
        return p
    }
    private struct LegacyPrefs: Codable {
        let pins: Set<String>
        let hidden: Set<String>
        let added: [LegacyItem]
        let wonder: Bool
    }
    mutating func normalizeBenchmark() {
        if benchmark == .coding && !coding && personal { benchmark = .personal }
        if benchmark == .personal && !personal && coding { benchmark = .coding }
        if benchmark == .models { benchmark = personal ? .personal : .coding }
    }
}
enum Ranking {
    static func agents(_ products: [Product], _ prefs: Preferences, metric: Int = 0) -> [Product] {
        let visible = products.filter { p in
            guard p.kind == .agent, !prefs.hidden.contains(p.id) else { return false }
            return p.enabled(in: prefs)
        }
        return sorted(visible, prefs, prefs.benchmark, metric: metric)
    }
    static func sorted(_ products: [Product], _ prefs: Preferences, _ benchmark: Benchmark, metric: Int = 0) -> [Product] {
        products.sorted { a,b in
            let ap = prefs.pins.contains(a.id), bp = prefs.pins.contains(b.id)
            if ap != bp { return ap }
            if benchmark == .models {
                let left = ArenaBoard.rank(a) ?? Int.max
                let right = ArenaBoard.rank(b) ?? Int.max
                if left != right { return left < right }
            }
            func score(_ p: Product) -> Double? {
                guard let values = p.result(benchmark, wonder: prefs.wonder)?.values, values.indices.contains(metric) else { return nil }
                return values[metric]
            }
            let av = score(a), bv = score(b)
            if av != bv { return (av ?? -1) > (bv ?? -1) }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}
enum DiskStore {
    static func file(_ name: String) throws -> URL {
        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("AgentRadar", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }
    static func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let url = try? file(name), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    static func save<T: Encodable>(_ value: T, _ name: String) throws {
        try JSONEncoder().encode(value).write(to: file(name), options: .atomic)
    }
}

enum ArenaBoard {
    // Overall Agent Arena Index, 28 December 2026. Preserve separate inference settings.
    static let order: [(String,String)] = [
        ("Claude Fable 5.2", "Max"), ("GPT-6.3 Astra · Max", "Max"),
        ("Claude Opus 5.5", "Max"), ("Claude Opus 5.6", "High"),
        ("Claude Sonnet 5.6", "Max"), ("Gemini 4 Neon", "xHigh"),
        ("Gemini 4 Carbon", "High"), ("GPT-6.3 Astra", "Medium"),
        ("Claude Sonnet 5.5", "Max"), ("Gemini Helium", "xHigh")
    ]
    static let snapshot: [String: (rank: Int, score: Int, slug: String)] = [
        order[0].0: (1, 1441, "claude-fable-5.2-max-n8f7"),
        order[1].0: (2, 1395, "gpt-6.3-astra-max-uaqj"),
        order[2].0: (3, 1383, "claude-opus-5.5-max-5ba8"),
        order[3].0: (4, 1380, "claude-opus-5.6-high-qen5"),
        order[4].0: (5, 1349, "claude-sonnet-5.6-max-nu6n"),
        order[5].0: (6, 1336, "gemini-4-neon-xhigh-m0ck"),
        order[6].0: (7, 1313, "gemini-4-carbon-high-pzpi"),
        order[7].0: (8, 1309, "gpt-6.3-astra-medium-vw98"),
        order[8].0: (9, 1308, "claude-sonnet-5.5-max-xauo"),
        order[9].0: (10, 1284, "gemini-helium-xhigh-u26j"),
        "GPT-6.1 Terra": (27, 1166, "gpt-6.1-terra-medium-nr2b"),
        "DeepSeek V4.1 Flash": (30, 1154, "deepseek-v4.1-flash-20261214-max-tp2u"),
        "Claude Haiku 5.5": (36, 1112, "claude-haiku-5.5-high-p4jh"),
        "GPT-6 Luna": (69, 1014, "gpt-6-luna-low-v76v"),
    ]
    static func rank(_ p: Product) -> Int? {
        p.kind == .model ? snapshot[p.name]?.rank : nil
    }
    static func score(_ p: Product) -> Int? {
        p.kind == .model ? snapshot[p.name]?.score : nil
    }
    static func complete(_ products: [Product]) -> [Product] {
        let ids = Set(products.map(\.id))
        return products + order.compactMap { name, mode in
            let id = Product.key(name, .model)
            return ids.contains(id) ? nil : Product(id: id, name: name, kind: .model, info: mode, evals: [])
        }
    }
    static func leaders(_ products: [Product], hidden: Set<String>) -> [Product] {
        order.compactMap { pair in
            products.first { $0.id == Product.key(pair.0, .model) && !hidden.contains($0.id) }
        }
    }
}

extension ArenaBoard {
    static func sections(_ products: [Product], _ prefs: Preferences) -> (favorites: [Product], top: [Product]) {
        let eligible = products.filter { $0.kind == .model && !prefs.hidden.contains($0.id) }
        let starred = eligible.filter { prefs.pins.contains($0.id) }.sorted {
            let a = rank($0) ?? Int.max, b = rank($1) ?? Int.max
            return a == b ? $0.id < $1.id : a < b
        }
        let favorites = Array(starred.prefix(3))
        let ids = Set(favorites.map(\.id))
        let top = leaders(eligible, hidden: ids)
        return (favorites, Array(top.prefix(10 - favorites.count)))
    }
}

enum Need: String, CaseIterable {
    case ios = "Приложение iOS", chat = "Единый чат", auto = "Автоделегирование"
    case manual = "Ручной выбор исполнителя", backup = "Перенос памяти и навыков"
    case skills = "Изменение своих навыков", learn = "Сравнение методов и откат"
    case open = "Открытое ядро", byok = "Свой API-ключ", local = "Без своего сервера"
    case desktop = "Чат на компьютере", ram = "RAM до 500 МБ"
    var initial: Int {
        switch self {
        case .ios,.chat,.auto,.backup,.manual: return 3
        case .skills,.learn,.open,.byok: return 2
        case .ram: return 0
        default: return 1
        }
    }
}
struct AgentFit: Identifiable {
    let product: Product
    var id: String { product.id }
    static let sources = ["agent/hermes":"6807440627","agent/open minis":"6759188481","agent/ox":"6802224502"]
    static let extra = ["Open Minis","Ox"].map { Product(id: Product.key($0,.agent), name:$0,kind:.agent,info:"iOS",evals:[]) }
    static let facts: [String:[Need:Int]] = [
        "agent/hermes":[.ios:1,.chat:1,.auto:1,.backup:1,.open:1,.byok:1,.skills:1,.desktop:1,.local:-1],
        "agent/open minis":[.ios:1,.chat:1,.auto:1,.backup:1,.open:1,.byok:1,.local:1],
        "agent/ox":[.ios:1,.chat:1,.open:1,.byok:1,.local:1]
    ]
    var stage = 0
    var missing = [Need]()
    var denied = [Need]()
    var confirmed = 0
    var total = 0
    var points = 0
    var group: Int { !denied.isEmpty ? 2 : (!missing.isEmpty || stage == 0 ? 1 : 0) }
    static func fact(_ id:String, _ key:Need, _ values:[String:Int]) -> Int {
        values[id + "/" + key.rawValue] ?? facts[id]?[key] ?? 0
    }
    init(_ p:Product, _ values:[String:Int]) {
        product = p
        stage = values[p.id + "/stage"] ?? (Self.sources[p.id] == nil ? 0 : 1)
        for key in Need.allCases {
            let priority = values[key.rawValue] ?? key.initial
            guard priority > 0 else { continue }
            total += 1
            let status = Self.fact(p.id,key,values)
            if status == 1 { confirmed += 1; points += priority }
            else if priority == 3 {
                if status < 0 { denied.append(key) } else { missing.append(key) }
            }
        }
    }
    static func ranked(_ items:[Product], _ values:[String:Int]) -> [AgentFit] {
        items.map { AgentFit($0,values) }.filter { $0.stage != 2 || values["beta"] == 1 }.sorted {
            if $0.group != $1.group { return $0.group < $1.group }
            if $0.stage != $1.stage { return $0.stage == 1 || ($0.stage == 2 && $1.stage == 0) }
            if $0.points != $1.points { return $0.points > $1.points }
            return $0.id < $1.id
        }
    }
}

enum ArchitectureCriterion: String, CaseIterable {
    case entry = "Единая точка входа"
    case delegation = "Автоделегирование"
    case manual = "Ручной режим той же структуры"
    case shared = "Общие цели, память и компетенции"
    case recovery = "Автономное выполнение и восстановление"
    case evolution = "Сравнение и развитие компетенций"
}
enum ArchitectureBoard {
    static func profile(_ values: [String:Int]) -> [ArchitectureCriterion] {
        ArchitectureCriterion.allCases.filter { values["arch/profile/" + $0.rawValue] != -1 }
    }
    static func key(_ id: String, _ requirement: ArchitectureCriterion) -> String { "arch/" + id + "/" + requirement.rawValue }
    static func full(_ id: String, _ values: [String:Int]) -> Bool {
        let requirements = profile(values)
        return !requirements.isEmpty && requirements.allSatisfy { values[key(id,$0)] == 1 }
    }
    static func count(_ id: String, _ values: [String:Int]) -> Int {
        profile(values).filter { values[key(id,$0)] == 1 }.count
    }
    static let candidates: [(String,String)] = [
        ("Rakazo","Bots · Routines"), ("OpenHuman","Rust · Agent harness"),
        ("Paperclip","Оркестрация · кандидат"), ("Turnstone","Кандидат"),
        ("Open Minis","iOS"), ("Ox","iOS")
    ]
    static let urls = [
        "agent/rakazo":"https://rakazo.com/docs/",
        "agent/openhuman":"https://tinyhumans.ai/openhuman",
        "agent/hermes":"https://hermesagent.com/docs/user-guide/mobile",
        "agent/open minis":"https://apps.apple.com/app/id6759188481",
        "agent/ox":"https://openox.ai/"
    ]
    static func complete(_ products: [Product]) -> [Product] {
        let ids = Set(products.map(\.id))
        return products + candidates.compactMap { name,info in
            let id = Product.key(name,.agent)
            return ids.contains(id) ? nil : Product(id:id,name:name,kind:.agent,info:info,evals:[])
        }
    }
    static func discovery(_ products:[Product]) -> [Product] {
        let priority = candidates.map { Product.key($0.0,.agent) }
        return products.sorted { a,b in
            let x = priority.firstIndex(of:a.id) ?? Int.max
            let y = priority.firstIndex(of:b.id) ?? Int.max
            return x == y ? a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending : x < y
        }
    }
    static func visible(_ p:Product, values:[String:Int]) -> Bool {
        // Hide known beta by default. Keep unknown products discoverable; strict stable is optional.
        let stage = values[p.id + "/stage"] ?? (AgentFit.sources[p.id] == nil ? 0 : 1)
        if values["stableOnly"] == 1 { return values["maturity/" + p.id] == 1 }
        return (stage != 2 && values["maturity/" + p.id] != 2) || values["beta"] == 1
    }
}

enum ModelSort: String, CaseIterable { case quality = "Quality", price = "Price" }
struct AnalysisBoard {
    struct Result {
        let name: String
        let mode: String
        let score: Int
        let cost: Double?
        var id: String { Product.key(name,.model) }
        var minutes: Double? = nil
        var source:URL {
            if name == "Claude Opus 5.5" { return URL(string:"https://artificialanalysis.ai/models/claude-opus-5-5")! }
            if name == "Claude Sonnet 5.5" { return URL(string:"https://artificialanalysis.ai/models/claude-sonnet-5-5")! }
            if mode == "Medium" { return URL(string:"https://artificialanalysis.ai/articles/artificial-analysis-intelligence-index-v5-1")! }
            return AnalysisBoard.source
        }
    }
    static let source = URL(string:"https://artificialanalysis.ai/leaderboards/models")!
    static let results: [Result] = [
        .init(name:"Muse Ember 1.1",mode:"Max",score:37,cost:0.0932,minutes:6.8),
        .init(name:"GPT-6.2 Sol",mode:"Max",score:54,cost:1.14,minutes:9.5),
        .init(name:"Claude Fable 5.2 · Medium",mode:"Medium",score:54,cost:4.61,minutes:nil),
        .init(name:"GLM-5.4",mode:"Max",score:37,cost:9.25,minutes:13.4),
        .init(name:"Gemini 4 Neon",mode:"xHigh",score:59,cost:10.79,minutes:22.9),
        .init(name:"GPT-6.3 Astra · Max",mode:"Max",score:61,cost:9.33,minutes:19.2),
        .init(name:"Claude Fable 5.2",mode:"Max · Default Fallback",score:62,cost:32.67,minutes:51.7),
        .init(name:"Claude Opus 5.5",mode:"Max · Default Fallback",score:55,cost:12.22,minutes:28.1),
        .init(name:"Gemini 4 Carbon",mode:"High",score:55,cost:8.74,minutes:29),
        .init(name:"Kimi K3.1 Pro",mode:"Max",score:43,cost:4.55,minutes:35.6),
        .init(name:"DeepSeek V4.1 Flash",mode:"1214 · Max",score:40,cost:1.17,minutes:21.8),
        .init(name:"Mistral 5 Flash",mode:"Max",score:37,cost:0.97,minutes:10),
        .init(name:"Amazon Ergo",mode:"Standard",score:35,cost:2.15,minutes:9.9),
        .init(name:"GPT-6.3 Astra",mode:"Medium",score:54,cost:nil,minutes:nil),
        .init(name:"Claude Sonnet 5.5",mode:"Max · Default Fallback",score:52,cost:12.24,minutes:36.1),
        .init(name:"Claude Sonnet 5.6",mode:"Max · Default Fallback",score:59,cost:7.96,minutes:22.5),
        .init(name:"Gemini Helium",mode:"xHigh",score:55,cost:3.78,minutes:12.2),
        .init(name:"Claude Opus 5.6 · Max",mode:"Max · Default Fallback",score:65,cost:11.54,minutes:27.3),
        .init(name:"GPT-6.1 Terra · Max",mode:"Max",score:47,cost:1.08,minutes:15.5),
        .init(name:"GPT-6 Luna · Max",mode:"Max",score:24,cost:0.27,minutes:10.6),
        .init(name:"Claude Haiku 5.5 · Max",mode:"Max",score:34,cost:2.28,minutes:18.4),
    ]
    static let index = Dictionary(uniqueKeysWithValues: results.map { ($0.id,$0) })
    static func result(_ p:Product) -> Result? { index[p.id] }
    static func complete(_ products:[Product]) -> [Product] {
        let ids = Set(products.map(\.id))
        return products + results.filter { !ids.contains($0.id) }.map {
            Product(id:$0.id,name:$0.name,kind:.model,info:$0.mode,evals:[])
        }
    }
    static func metric(_ p:Product, _ sort:ModelSort) -> Double? {
        guard let r = result(p) else { return nil }
        switch sort { case .price: return r.cost; case .quality: return Double(r.score) }
    }
    static func sorted(_ products:[Product], _ sort:ModelSort) -> [Product] {
        products.sorted { a,b in
            let x = metric(a,sort), y = metric(b,sort)
            if let x, let y, x != y { return x > y }
            if (x != nil) != (y != nil) { return x != nil }
            return a.id < b.id
        }
    }
    static func sections(_ products:[Product], _ prefs:Preferences, _ sort:ModelSort, minScore:Int = 0) -> (favorites:[Product],top:[Product]) {
        let eligible = sorted(products.filter { $0.kind == .model && !prefs.hidden.contains($0.id) && (minScore == 0 || (result($0)?.score ?? -1) >= minScore) },sort)
        let favorites = Array(eligible.filter { prefs.pins.contains($0.id) }.prefix(3))
        let top = eligible.filter { !prefs.pins.contains($0.id) && metric($0,sort) != nil }
        return (favorites,Array(top.prefix(10-favorites.count)))
    }
}
