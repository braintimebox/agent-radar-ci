import SwiftUI
import Observation

@main struct RadarApp: App {
    var body: some Scene {
        WindowGroup {
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("-checkMarks") {
                MarkCheck().preferredColorScheme(.dark)
            } else {
                Radar().preferredColorScheme(.dark).tint(.mint)
            }
            #else
            Radar().preferredColorScheme(.dark).tint(.mint)
            #endif
        }
    }
}

@MainActor @Observable final class RadarStore {
    private static let prefsKey = "preferences.v2.json"
    private static let cacheKey = "huggingface.v1.json"
    let base: [Product]
    let catalogLoaded: Bool
    var prefs: Preferences
    var snapshot: HFSnapshot?
    var hot: HFHotSnapshot?
    var monitor = DiskStore.load(RadarMonitorSnapshot.self,"radar-monitor.v1.json")
    var monitorBusy = false
    var monitorError: String?
    var monitorAttempt: Date?
    func refreshMonitor(force:Bool = false) async {
        guard !monitorBusy else { return }
        if !force, let date = monitorAttempt ?? monitor?.date, Date().timeIntervalSince(date) < 86400 { return }
        monitorBusy = true; monitorAttempt = Date(); monitorError = nil
        defer { monitorBusy = false }
        do {
            let result = try await RadarMonitor.refresh(monitor)
            try DiskStore.save(result,"radar-monitor.v1.json")
            monitor = result
        } catch { monitorError = "Discovery недоступен. Сохранён последний каталог." }
    }
    var hotLoading = false
    var hotError: String?
    var hotRetry: Date?
    var syncing = false
    var message: String?
    var retryAfter: Date?
    init() {
        let data = Bundle.main.url(forResource: "catalog", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
        let rows = data.flatMap { try? JSONDecoder().decode([LegacyItem].self, from: $0) }
        catalogLoaded = rows != nil
        base = AnalysisBoard.complete(ArchitectureBoard.complete(ArenaBoard.complete(Product.catalog(rows ?? []))))
        prefs = DiskStore.load(Preferences.self, Self.prefsKey) ?? Preferences.migrate(UserDefaults.standard.data(forKey: "preferences.v1"))
        prefs.normalizeBenchmark()
        prefs.removeLegacySeed()
        if !UserDefaults.standard.bool(forKey:"seedModels57") {
            if !prefs.pins.contains(where: { $0.hasPrefix("model/") }) {
                for n in ["Muse Ember 1.1","GPT-6.2 Sol","GPT-6.3 Astra · Max"] { prefs.pins.insert(Product.key(n,.model)) }
            }
            if (try? DiskStore.save(prefs, Self.prefsKey)) != nil { UserDefaults.standard.set(true,forKey:"seedModels57") }
        }
        let cached = DiskStore.load(HFSnapshot.self, Self.cacheKey)
        snapshot = cached?.username == prefs.hfUsername ? cached : nil
        hot = DiskStore.load(HFHotSnapshot.self, "hf-hot.v1.json")
    }
    var products: [Product] {
        let ids = Set(base.map(\.id))
        return base + prefs.custom.filter { !ids.contains($0.id) }
    }
    var agents: [Product] { Ranking.agents(products, prefs) }
    var models: [Product] { Ranking.sorted(products.filter { $0.kind == .model && !prefs.hidden.contains($0.id) }, prefs, .models) }
    func save() {
        do { try DiskStore.save(prefs, Self.prefsKey) }
        catch { message = "Не удалось сохранить настройки: " + error.localizedDescription }
    }
    func updateFilters(personal: Bool? = nil, coding: Bool? = nil) {
        if let personal { prefs.personal = personal }
        if let coding { prefs.coding = coding }
        prefs.normalizeBenchmark(); save()
    }
    func pin(_ product: Product) {
        if prefs.pins.contains(product.id) { prefs.pins.remove(product.id) }
        else { prefs.pins.insert(product.id); prefs.hidden.remove(product.id) }
        save()
    }
    func add(_ product: Product) {
        prefs.pins.insert(product.id); prefs.hidden.remove(product.id); save()
    }
    func addCustom(_ name: String, kind: ProductKind) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = Product.key(name, kind)
        if let match = products.first(where: { $0.id == id }) { add(match); return }
        let product = Product(id: id, name: name, kind: kind, info: "Ожидает Eval", evals: [])
        prefs.custom.append(product); add(product)
    }
    func toggleGroup(_ id: String, group: UUID) {
        guard let i = prefs.groups.firstIndex(where: { $0.id == group }) else { return }
        if prefs.groups[i].members.contains(id) { prefs.groups[i].members.remove(id) }
        else { prefs.groups[i].members.insert(id) }
        save()
    }
    func bookmark(_ entry: HFEntry) {
        if prefs.hfBookmarks[entry.id] != nil { prefs.hfBookmarks.removeValue(forKey: entry.id) }
        else { prefs.hfBookmarks[entry.id] = entry }
        save()
    }
    var hfFavorites: [HFEntry] {
        var index = prefs.hfBookmarks
        for entry in snapshot?.likes ?? [] { index[entry.id] = entry }
        return index.values.sorted { $0.repo.localizedCaseInsensitiveCompare($1.repo) == .orderedAscending }
    }
    func refreshHot(force: Bool = false) async {
        guard !hotLoading, hotRetry.map({ $0 <= Date() }) ?? true else { return }
        if !force, let hot, Date().timeIntervalSince(hot.fetchedAt) < 6 * 3600 { return }
        hotLoading = true; hotError = nil
        defer { hotLoading = false }
        do {
            let result = HFHotSnapshot(fetchedAt: Date(), models: try await HFClient().trendingModels())
            try DiskStore.save(result, "hf-hot.v1.json")
            hot = result
        } catch {
            if let hf = error as? HFError, case .rateLimit(let seconds) = hf { hotRetry = Date().addingTimeInterval(Double(seconds ?? 300)) }
            if !(error is CancellationError) { hotError = error.localizedDescription }
        }
    }
    func importCollection(_ collection: HFCollection) {
        prefs.importList(collection)
        save()
    }
    func connect(_ raw: String) async {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard HFClient.validUsername(name) else { message = HFError.invalidUsername.localizedDescription; return }
        guard !syncing else { return }
        await sync(username: name, force: true)
    }
    func refresh(force: Bool = false) async {
        guard !prefs.hfUsername.isEmpty else { return }
        await sync(username: prefs.hfUsername, force: force)
    }
    private func sync(username: String, force: Bool) async {
        guard !syncing else { return }
        if !force, let snapshot, snapshot.username == username, Date().timeIntervalSince(snapshot.fetchedAt) < 6 * 3600 { return }
        if let retryAfter, retryAfter > Date() { message = "Лимит HF: попробуй позже."; return }
        syncing = true; message = nil
        defer { syncing = false }
        do {
            let result = try await HFClient().sync(username: username)
            try DiskStore.save(result, Self.cacheKey)
            prefs.hfUsername = username
            snapshot = result; save()
        } catch {
            if let hf = error as? HFError, case .rateLimit(let seconds) = hf { retryAfter = Date().addingTimeInterval(Double(seconds ?? 300)) }
            if !(error is CancellationError) { message = error.localizedDescription }
        }
    }
}

enum RadarTab: String, CaseIterable, Identifiable {
    case agents = "Agents", models = "Models", localAI = "LocalAI"
    var id: String { rawValue }
    var icon: String {
        switch self { case .agents: return "scope"; case .models: return "cpu"; case .localAI: return "externaldrive" }
    }
}
enum RadarSheet: Identifiable {
    case add(ProductKind), detail(String), settings, connect, group, hf(HFEntry), search, favorites, leaderboard
    var id: String {
        switch self {
        case .add(let kind): return "add/" + kind.rawValue
        case .detail(let id): return "detail/" + id
        case .hf(let entry): return "detail/" + entry.id
        case .leaderboard: return "leaderboard"; case .settings: return "settings"; case .connect: return "connect"; case .group: return "group"; case .search: return "search"; case .favorites: return "favorites"
        }
    }
}
@MainActor struct Radar: View {
    @State private var store = RadarStore()
    #if targetEnvironment(simulator)
    @State private var tab: RadarTab = ProcessInfo.processInfo.arguments.contains("-localAI") ? .localAI : (ProcessInfo.processInfo.arguments.contains("-models") ? .models : .agents)
    #else
    @State private var tab = RadarTab.agents
    #endif
    @State private var sheet: RadarSheet?
    @AppStorage("fit.preferences.v1") private var fitData = Data()
    @State private var modelSort = ModelSort.quality
    @AppStorage("aa.minScore.v1") private var minimumScore = 0
    private var fitValues: [String:Int] { (try? JSONDecoder().decode([String:Int].self,from:fitData)) ?? [:] }
    @AppStorage("personalMetric.v1") private var personalMetric = 0
    @State private var hfFilter = "All"
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        GeometryReader { area in
            VStack(spacing: 0) {
                TabView(selection: $tab) {
                    ForEach(RadarTab.allCases) { t in
                        NavigationStack {
                            VStack(spacing: 10) {
                                header(t)
                                switch t {
                                case .agents: rating(models: false)
                                case .models: modelBoard
                                case .localAI: hfLibrary
                                }
                            }
                            .background(Color.black)
                            .toolbar(.hidden, for: .navigationBar)
                        }
                        .toolbar(.hidden, for: .tabBar)
                        .tag(t)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                RadarNavigation(selection: $tab)
                    .padding(.bottom, min(14, area.safeAreaInsets.bottom))
                    .background(Color.black)
            }
            .ignoresSafeArea(.container, edges: .bottom)
        }
        .sheet(item: $sheet) { route in
            NavigationStack {
                switch route {
                case .add(let kind): AddProductView(store: store, kind: kind)
                case .detail(let id): ProductDetailView(store: store, id: id)
                case .settings: settings
                case .connect: ConnectView(store: store)
                case .group: NewGroupView(store: store)
                case .hf(let entry): HFDetailView(store: store, entry: entry)
                case .favorites: favorites
                case .leaderboard: fullLeaderboard
                case .search: AddProductView(store: store, kind: nil)
                }
            }
        }
        .task { await store.refresh() }
        .task { await store.refreshMonitor() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await store.refresh() } } }
    }
    @State private var agentTerm = ""
    @State private var modelTerm = ""
    @State private var localTab = "Models"
    @State private var localOrder = HFQuery.restore().fit ? "Fit" : "Hot"
    @State private var filtersOpen = false
    @State private var allModels = false
    private func header(_ t: RadarTab) -> some View {
        let term = t == .agents ? $agentTerm : (t == .models ? $modelTerm : $query.name)
        return VStack(spacing:8) {
            HStack(spacing:0) {
                Text("Radar").font(.system(size:29,weight:.heavy))
                Text("A" + (Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "4.8.2")).font(.footnote.bold()).foregroundStyle(.secondary).padding(.leading,9)
                Spacer()
                Button { if t == .localAI { sheet = .connect } else { sheet = .add(t == .models ? .model : .agent) } } label: { Image(systemName:"plus").frame(width:42,height:44) }.accessibilityLabel("Добавить")
                Button { if t == .localAI { filtersOpen = true } else { sheet = .settings } } label: { Image(systemName:"slider.horizontal.3").frame(width:34,height:44) }.accessibilityLabel("Настройки рейтинга")
            }.font(.title3).tint(.white)
            HStack {
                TextField(t == .agents ? "Поиск агента" : t == .models ? "Поиск модели" : "Поиск Hugging Face",text:term).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                if !term.wrappedValue.isEmpty { Button { term.wrappedValue = "" } label: { Image(systemName:"xmark.circle.fill") } }
            }.font(.subheadline).padding(.horizontal,14).frame(height:34).overlay(Capsule().stroke(Color.white.opacity(0.25)))
        }.padding(.horizontal,18).padding(.top,5)
    }
    private func pills(_ options:[String],_ value:Binding<String>,small:Bool = false) -> some View {
        HStack(spacing:3) {
            ForEach(options,id: \.self) { option in
                Button { value.wrappedValue = option } label: {
                    Text(option).font(.system(size:small ? 15 : 16,weight:.bold)).lineLimit(1).minimumScaleFactor(0.75)
                        .padding(.horizontal,small ? 13 : 17).frame(height:small ? 29 : 36)
                        .foregroundStyle(value.wrappedValue == option ? Color.white : Color.gray)
                        .background(value.wrappedValue == option ? Color(white:0.16) : Color.clear,in:Capsule())
                }.buttonStyle(.plain)
            }
            Spacer(minLength:0)
        }
    }
    private var modelBoard: some View {
        let groups = AnalysisBoard.sections(store.products,store.prefs,modelSort,minScore:minimumScore)
        let all = AnalysisBoard.sorted(store.models.filter { (modelTerm.isEmpty || $0.name.localizedCaseInsensitiveContains(modelTerm)) && (minimumScore == 0 || (AnalysisBoard.result($0)?.score ?? -1) >= minimumScore) },modelSort)
        return ScrollView {
            LazyVStack(spacing:0) {
                pills(ModelSort.allCases.map(\.rawValue),Binding(get:{modelSort.rawValue},set:{modelSort = ModelSort(rawValue:$0) ?? .quality}))
                HStack {
                    Link("Artificial Analysis",destination:AnalysisBoard.source)
                    Spacer()
                    Text(modelSort == .price ? "Cost/Task ↓" : "Score ↓")
                }.font(.footnote.weight(.medium)).foregroundStyle(.secondary).tint(Color.secondary).padding(.top,12)
                if allModels || !modelTerm.isEmpty {
                    modelGroup(all,"Leaderboard")
                    if all.isEmpty { Text("Нет результатов").padding() }
                } else {
                    modelGroup(groups.favorites,"Favorites")
                    modelGroup(groups.top,"Leaderboard")
                }
                if modelTerm.isEmpty { Button(allModels ? "Свернуть" : "Все модели") { allModels.toggle() }.padding() }
            }
        }.scrollDismissesKeyboard(.immediately).padding(.horizontal,18)
    }
    @ViewBuilder private func modelGroup(_ items:[Product],_ title:String) -> some View {
        if !items.isEmpty {
            Text(title).font(.footnote.weight(.medium)).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading).padding(.top,12)
            ForEach(items) { p in
                Button { sheet = .detail(p.id) } label: {
                    HStack(spacing:11) {
                        radarIcon(p.name,small:true)
                        VStack(alignment:.leading,spacing:2) {
                            Text(p.name.replacingOccurrences(of:" · Max",with:"").replacingOccurrences(of:" · Medium",with:"")).font(.headline).lineLimit(1).minimumScaleFactor(0.72)
                            Text(analysisSubtitle(p)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength:3)
                        Text(analysisText(p)).font(.title3.bold()).monospacedDigit()
                    }.frame(minHeight:68).contentShape(Rectangle())
                }.buttonStyle(.plain).contextMenu { pinAction(p) }
                Divider()
            }
        }
    }
    private func pinAction(_ p:Product) -> some View {
        Button(store.prefs.pins.contains(p.id) ? "Убрать из избранного" : "В избранное") { store.pin(p) }
    }
    private func radarIcon(_ name:String,small:Bool = false) -> some View {
        let icons:[String:(String,Color)] = [
            "OpenHuman":("touchid",.blue),"Dots":("circles.hexagonpath",.mint),"Grok Bot":("face.smiling",.gray),"Hermes":("point.3.connected.trianglepath.dotted",.orange),"Instinct":("bolt",.purple),"Claude Duet":("asterisk",.orange),"Town":("building.2",.indigo),"Fo":("circle.fill",.blue),"Hark Pro":("waveform",.purple),"Kimi AI Agent":("moon",.indigo),"Poke":("hand.raised",.orange),"Rakazo":("square.on.circle",.purple),"Paperclip":("paperclip",.orange),"Turnstone":("square.3.layers.3d",.blue),"Open Minis":("square.3.layers.3d",.blue),"Ox":("hexagon",.yellow)]
        return Group {
            if let icon = icons[name] { Image(systemName:icon.0).font(.system(size:small ? 19 : 27,weight:.medium)).foregroundStyle(icon.1) }
            else if small && !name.hasPrefix("GPT") { Image(systemName:name.hasPrefix("Claude") ? "asterisk" : name.hasPrefix("Gemini") ? "sparkles" : "cpu").foregroundStyle(name.hasPrefix("Claude") ? Color.orange : Color.mint).font(.title3) }
            else { BrandMark(name: name,fallback:"cpu",size:small ? 22 : 32) }
        }.frame(width:small ? 28 : 38)
    }
    private func analysisText(_ p:Product) -> String {
        guard let r = AnalysisBoard.result(p) else { return "—" }
        switch modelSort {
        case .price: return r.cost.map { String(format:"$%.2f",$0) } ?? "—"
        case .quality: return String(r.score)
        }
    }
    private func analysisSubtitle(_ p:Product) -> String {
        guard let r = AnalysisBoard.result(p) else { return p.info + " · Нет оценки AA" }
        return r.mode.replacingOccurrences(of:" · Default Fallback",with:"") + (modelSort == .quality ? (r.cost.map { String(format:" · $%.2f/task",$0) } ?? " · Цена не подтверждена") : " · Score " + String(r.score))
    }
    @AppStorage("referenceDemo.v1") private var referenceDemo = true
    @State private var showAllDiscovery = false
    private var agentRows: [Product] {
        Ranking.agents(store.products,store.prefs,metric:store.prefs.benchmark == .personal ? personalMetric : 0)
            .filter { ArchitectureBoard.visible($0,values:fitValues) }
    }
    private func rating(models: Bool) -> some View {
        let benchmark = store.prefs.benchmark
        let metric = benchmark == .personal ? personalMetric : 0
        let rows = agentRows.filter { agentTerm.isEmpty || ($0.name + " " + $0.info + ($0.name == "Hermes" ? " Agent" : "")).localizedCaseInsensitiveContains(agentTerm) }
        
        let architecture = rows.filter { ArchitectureBoard.full($0.id,fitValues) }
        let remaining = rows.filter { !ArchitectureBoard.full($0.id,fitValues) }
        let favorites = remaining.filter { store.prefs.pins.contains($0.id) }
        let demo = agentTerm.isEmpty && referenceDemo && benchmark == .personal && metric == 0 && !store.prefs.wonder && architecture.isEmpty && rows.contains { $0.id == "agent/openhuman" && !store.prefs.pins.contains($0.id) }
        let eligible = remaining.filter { !store.prefs.pins.contains($0.id) && $0.result(benchmark,wonder:store.prefs.wonder) != nil }
        let sample = ["Instinct","Claude Duet","Town","Fo","Hark Pro","Kimi AI Agent","Poke"]
        let ranked = demo ? eligible.filter { sample.contains($0.name) } : eligible
        let discovery = ArchitectureBoard.discovery(remaining.filter { (!demo || $0.id != "agent/openhuman") && !store.prefs.pins.contains($0.id) && $0.result(benchmark,wonder:store.prefs.wonder) == nil })
        return VStack(spacing: 0) {
            if !store.catalogLoaded { Text("Нет каталога").font(.caption).foregroundStyle(.orange) }
            if rows.isEmpty {
                ContentUnavailableView {
                    Label("Нет результатов", systemImage: "line.3.horizontal.decrease.circle")
                } actions: {
                    Button("Настроить Eval") { sheet = .settings }
                }
            } else {
                ScrollView {
                    LazyVStack(spacing:0) {
                        if demo { demoArchitecture; Divider() }
                        agentSection("Architecture",items:architecture,benchmark:benchmark,metric:metric,highlight:.mint)
                        agentSection("Favorites",items:favorites,benchmark:benchmark,metric:metric,highlight:.secondary)
                        if !ranked.isEmpty {
                            agentSection("Leaderboard",items:agentTerm.isEmpty ? Array(ranked.prefix(7)) : ranked,benchmark:benchmark,metric:metric)
                            Button { sheet = .leaderboard } label: {
                                HStack { Spacer(); Text("Весь рейтинг"); Spacer() }
                                    .font(.subheadline.weight(.medium)).frame(minHeight:52).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.secondary)
                        }
                        if !discovery.isEmpty {
                            agentSection("Discovery",items:showAllDiscovery ? discovery : Array(discovery.prefix(5)),benchmark:benchmark,metric:metric)
                            if discovery.count > 5 && !demo {
                                Button(showAllDiscovery ? "Свернуть" : "Все кандидаты · " + String(discovery.count)) { showAllDiscovery.toggle() }
                                    .font(.subheadline.weight(.medium)).frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,10)
                            }
                        }
                        if store.prefs.personal && agentTerm.isEmpty { DisclosureGroup("Momentum") { discoveredRepos }.font(.footnote).padding(.vertical,12) }
                    }.padding(.bottom,8)
                }.id(benchmark.rawValue + String(metric))
            }
        }.padding(.horizontal,16).background(Color.black)
    }
    private var demoArchitecture: some View {
        VStack(spacing: 3) {
            HStack {
                Text("Architecture").font(.subheadline.bold()).foregroundStyle(.mint)
                Spacer()
                Button("Demo") { referenceDemo = false }
                    .font(.footnote.bold()).foregroundStyle(.secondary).accessibilityLabel("Закрыть демо")
            }
            Button { sheet = .detail("agent/openhuman") } label: {
                HStack {
                    radarIcon("OpenHuman")
                    VStack(alignment:.leading,spacing:1) {
                        Text("OpenHuman").font(.subheadline.bold())
                        Text("Гипотетический будущий релиз").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("100%").font(.title3.bold()).foregroundStyle(.mint)
                }.frame(minHeight:65).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
    private var fullLeaderboard: some View {
        let benchmark = store.prefs.benchmark
        let metric = benchmark == .personal ? personalMetric : 0
        let ranked = agentRows.filter { $0.result(benchmark,wonder:store.prefs.wonder) != nil }.sorted {
            let a = $0.result(benchmark,wonder:store.prefs.wonder)?.values ?? []
            let b = $1.result(benchmark,wonder:store.prefs.wonder)?.values ?? []
            let x = a.indices.contains(metric) ? a[metric] : -Double.infinity
            let y = b.indices.contains(metric) ? b[metric] : -Double.infinity
            return x == y ? $0.name < $1.name : x > y
        }
        return List {
            Section(benchmark.rawValue + " · " + benchmark.snapshot) {
                ForEach(ranked) { p in
                    HStack {
                        NavigationLink { ProductDetailView(store:store,id:p.id) } label: {
                            HStack { ProductLabel(product:p); Spacer(); Text(p.result(benchmark,wonder:store.prefs.wonder)?.format(metric) ?? "—").monospacedDigit().font(.subheadline.bold()) }
                        }
                        Button { store.pin(p) } label: {
                            Image(systemName:store.prefs.pins.contains(p.id) ? "star.fill" : "star").foregroundStyle(store.prefs.pins.contains(p.id) ? Color.yellow : Color.secondary)
                        }.buttonStyle(.borderless).accessibilityLabel("Избранное " + p.name)
                    }
                }
            }
        }.navigationTitle("Весь рейтинг").toolbar { ToolbarItem(placement:.confirmationAction) { Button("Готово") { sheet = nil } } }
    }
    private var discoveredRepos: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("Momentum").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { Task { await store.refreshMonitor(force:true) } } label: { Image(systemName:"arrow.clockwise") }
                    .disabled(store.monitorBusy).accessibilityLabel("Обновить Discovery")
            }.padding(.vertical,8)
            if let date = store.monitor?.date { Text(date.formatted(date:.abbreviated,time:.shortened)).font(.caption2).foregroundStyle(.secondary) }
            if store.monitorBusy { ProgressView() }
            if let error = store.monitorError { Text(error).font(.caption).foregroundStyle(.secondary) }
            DisclosureGroup("Новые проекты · требуют проверки") {
                ForEach(store.monitor?.candidates ?? [],id:\.full_name) { candidate in
                    HStack {
                        VStack(alignment:.leading,spacing:3) {
                            if let url = URL(string:candidate.html_url),url.host == "github.com" {
                                Link(candidate.name,destination:url).font(.subheadline.bold())
                            } else { Text(candidate.name).font(.subheadline.bold()) }
                            Text(candidate.full_name).font(.caption).foregroundStyle(.secondary)
                            if let desc = candidate.description { Text(desc).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
                        }
                        Spacer()
                        Button { store.addCustom(candidate.name,kind:.agent) } label: { Image(systemName:"plus.circle") }
                            .accessibilityLabel("Добавить " + candidate.name)
                    }.padding(.vertical,5)
                }
            }.font(.subheadline)
        }.padding(.vertical,8)
    }
    @ViewBuilder private func agentSection(_ name:String, items:[Product], benchmark:Benchmark, metric:Int, highlight:Color = .secondary) -> some View {
        if !items.isEmpty {
            HStack {
                Text(name).font(.footnote.weight(.medium)).foregroundStyle(highlight)
                Spacer()
                if name == "Leaderboard" {
                    Menu {
                        if store.prefs.personal { benchmarkChoice(.personal) }
                        if store.prefs.coding { benchmarkChoice(.coding) }
                        if benchmark == .personal {
                            Picker("Критерий",selection:$personalMetric) {
                                Text("Общий").tag(0); Text("Разовые").tag(1); Text("Долгие").tag(2)
                            }
                        }
                        Link("Источник Eval",destination:benchmark.url)
                    } label: { Text(benchmark == .personal && metric != 0 ? (metric == 1 ? "Разовые" : "Долгие") : benchmark.rawValue).foregroundStyle(.secondary) }
                }
                else if name == "Architecture" { Text("100%").foregroundStyle(.mint) }
                else if name == "Discovery" { Button { Task { await store.refreshMonitor(force:true) } } label: { Image(systemName:"waveform.path.ecg.rectangle") }.accessibilityLabel("Обновить Discovery") }
            }.font(.caption.weight(.semibold)).padding(.top,14).padding(.bottom,2)
            ForEach(items) { p in
                row(p, benchmark:benchmark, metric:metric, architecture: name == "Architecture").frame(minHeight:40)
                Divider()
            }
        }
    }
    private func benchmarkLabel(_ title: String, benchmark: Benchmark, selectable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(title).font(.title3.bold())
                if selectable { Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.mint) }
            }.foregroundStyle(.primary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func benchmarkChoice(_ benchmark: Benchmark) -> some View {
        Button {
            store.prefs.benchmark = benchmark
            store.save()
        } label: {
            if store.prefs.benchmark == benchmark { Label(benchmark.rawValue, systemImage: "checkmark") }
            else { Text(benchmark.rawValue) }
        }
    }
    private func row(_ product: Product, benchmark: Benchmark, metric: Int, architecture: Bool = false) -> some View {
        HStack(spacing: 4) {
            Button { sheet = .detail(product.id) } label: {
                HStack {
                    radarIcon(product.name)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(product.name == "Dots" ? "OpenAI Dots" : product.name == "Hermes" ? "Hermes Agent" : product.name).font(.headline).lineLimit(1)
                        if architecture {
                            Text("Eval " + (product.result(benchmark,wonder:store.prefs.wonder)?.format(metric) ?? "—")).font(.caption2).foregroundStyle(.secondary)
                        } else if product.name == "Muse" {
                            Text(store.prefs.wonder ? "Meta · Wonder" : "Meta · Spark").font(.caption).foregroundStyle(.secondary)
                        } else if product.id == "agent/deepseek harness" && benchmark == .personal {
                            Text("Нет Personal Eval").font(.caption).foregroundStyle(.secondary)
                        } else if product.result(benchmark,wonder:store.prefs.wonder) == nil && product.name == "Rakazo" {
                            Text(product.name == "Rakazo" ? "Bots-first" : product.info).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    Text(architecture ? "100%" : product.result(benchmark, wonder: store.prefs.wonder)?.format(metric).replacingOccurrences(of:"%",with:"") ?? "—").fixedSize(horizontal: true, vertical: false)
                        .font(.title3.bold()).monospacedDigit().foregroundStyle(architecture ? Color.mint : Color.primary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
        }.frame(minHeight:68).contextMenu { pinAction(product) }
    }
    private var favorites: some View {
        List {
            ForEach([ProductKind.agent, .model, .memory], id: \.self) { kind in
                let items = store.products.filter { $0.kind == kind && store.prefs.pins.contains($0.id) }
                if !items.isEmpty {
                    Section(kind == .agent ? "Agents" : kind == .model ? "Models" : "Memory") {
                        ForEach(items) { p in
                            NavigationLink { ProductDetailView(store: store, id: p.id) } label: { ProductLabel(product: p) }
                        }
                    }
                }
            }
            if !store.hfFavorites.isEmpty {
                Section("Hugging Face") {
                    ForEach(store.hfFavorites) { entry in
                        NavigationLink { HFDetailView(store: store, entry: entry) } label: {
                            HStack {
                                BrandMark(name: entry.repo, fallback: entry.type == "dataset" ? "cylinder" : "cpu", size: 32)
                                Text(entry.repo).font(.subheadline)
                            }
                        }
                    }
                }
            }
            if store.prefs.pins.isEmpty && store.hfFavorites.isEmpty { Text("Отметь звёздочкой агента или модель.") }
        }.navigationTitle("Избранное").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { sheet = nil } } }
    }
    private var lists: some View {
        List {
            Section {
                ForEach(store.prefs.groups) { group in
                    NavigationLink {
                        List {
                            ForEach(store.products.filter { group.members.contains($0.id) }) { p in
                                Button { sheet = .detail(p.id) } label: { ProductLabel(product: p) }.buttonStyle(.plain)
                            }
                            ForEach(groupHF(group)) { entry in hfRow(entry) }
                        }.navigationTitle(group.name).toolbar(.visible, for: .navigationBar)
                    } label: {
                        HStack { Label(group.name, systemImage: "folder"); Spacer(); Text(String(group.members.count)).foregroundStyle(.secondary) }
                    }
                }
                Button { sheet = .group } label: { Label("Создать список", systemImage: "plus.circle") }
                if let collections = store.snapshot?.collections, !collections.isEmpty {
                    Menu {
                        ForEach(collections) { collection in
                            Button(collection.title) { store.importCollection(collection) }
                        }
                    } label: { Label("Импорт Collections", systemImage: "square.and.arrow.down") }
                }
            }
            Section {
                NavigationLink {
                    List(store.products.filter { $0.kind == .memory && !store.prefs.hidden.contains($0.id) }) { p in
                        Button { sheet = .detail(p.id) } label: { ProductLabel(product: p) }.buttonStyle(.plain)
                    }.navigationTitle("Memory").toolbar(.visible, for: .navigationBar)
                } label: { Label("Memory", systemImage: "memorychip") }
            }
        }.navigationTitle("Мои списки").navigationBarTitleDisplayMode(.inline).toolbar(.visible, for: .navigationBar)
    }
    @State private var searchRevision = 0
    #if targetEnvironment(simulator)
    @State private var query = ProcessInfo.processInfo.arguments.contains("-video") ? HFQuery(tasks: [.video]) : HFQuery.restore()
    #else
    @State private var query = HFQuery.restore()
    #endif
    @State private var liveHF = false
    private var hfLibrary: some View {
        VStack(spacing:8) {
            pills(["Models","Datasets","Watchlist"],$localTab)
            if localTab == "Models" {
                Button { filtersOpen = true } label: {
                    HStack {
                        Image(systemName:"desktopcomputer").foregroundStyle(.mint)
                        Text(query.displayName + " · " + String(query.ram) + " GB").font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                        Spacer()
                        Text(String(max(0,query.ram-query.reserve)) + " GB доступно").font(.footnote).foregroundStyle(.secondary)
                    }.frame(minHeight:30).contentShape(Rectangle())
                }.buttonStyle(.plain)
                pills(["Hot","Size","Fit"],$localOrder,small:true)
                Button { filtersOpen = true } label: {
                    Text(localSummary).font(.footnote).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
                }
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if localTab == "Models" { localModels }
                    else { localSaved }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.scrollDismissesKeyboard(.immediately).refreshable { searchRevision += 1; await store.refresh(force:true) }
        }.padding(.horizontal,18)
        .sheet(isPresented:$filtersOpen) {
            HFEditor(draft:effectiveQuery,sizeFirst:false) { newQuery in
                newQuery.persist()
                query = newQuery
                localOrder = newQuery.fit ? "Fit" : "Hot"
                liveHF = newQuery.scale != HFScale(high:13) || !newQuery.tags.isEmpty || !newQuery.tasks.isEmpty || newQuery.sort != "trendingScore"
                localTab = "Models"
            }
        }
    }
    private var localSummary:String {
        let scale = query.scale == .any ? "Все размеры" : query.scale.label.replacingOccurrences(of:"До ",with:"≤")
        return [query.tasks.isEmpty ? "All" : query.taskLabel,scale,query.quant,String(query.context)+"K"].joined(separator:" · ")
    }
    private var effectiveQuery:HFQuery {
        var result = query
        result.fit = localOrder == "Fit"
        return result
    }
    private var localExamples:[HFTrendingModel] {
        let entries:[(String,Double,String)] = [
            ("Qwen/Qwen3-4B",4,"LLM · 4B · Tools"),("google/gemma-3-4b-it",4,"Vision · 4B"),("HuggingFaceTB/SmolLM3-3B",3,"LLM · 3B · Tools"),
            ("Qwen/Qwen3-1.7B",1.7,"LLM · 1.7B · Tools"),("Qwen/Qwen3-0.6B",0.6,"LLM · 0.6B · Tools"),("google/gemma-3-1b-it",1,"LLM · 1B"),("microsoft/Phi-4-mini-instruct",3.8,"LLM · 3.8B · Tools"),("BAAI/bge-small-en-v1.5",0.033,"Embeddings · 0.033B"),("openai/whisper-tiny",0.039,"Speech · 0.039B")]
        return entries.map { item in
            let task = item.2.hasPrefix("Speech") ? "automatic-speech-recognition" : item.2.hasPrefix("Embeddings") ? "feature-extraction" : "text-generation"
            return HFTrendingModel(id:item.0,likes:nil,downloads:nil,pipeline_tag:task,safetensors:.init(total:Int(item.1*1e9)),tags:[item.2])
        }
    }
    private func localHeading(_ value:String) -> some View {
        Text(value).font(.footnote.weight(.medium)).foregroundStyle(.secondary).padding(.top,10)
    }
    private func localLine(_ model:HFTrendingModel,example:Bool) -> some View {
        let ram = query.estimate(model)
        let fits = (ram ?? .infinity) <= Double(max(0,query.ram-query.reserve))
        let title = model.id.split(separator:"/").last.map(String.init) ?? model.id
        let names = ["gemma-3-4b-it":"Gemma 3 4B","gemma-3-1b-it":"Gemma 3 1B","whisper-tiny":"Whisper tiny","bge-small-en-v1.5":"BGE-small-en-v1.5"]
        let detail = example ? (model.tags?.first ?? model.summary) : model.summary
        return Button { sheet = .hf(model.entry) } label: {
            HStack(spacing:12) {
                Image(systemName:detail.hasPrefix("Vision") ? "eye" : detail.hasPrefix("Speech") ? "waveform" : "cpu").foregroundStyle(.mint).frame(width:24)
                VStack(alignment:.leading,spacing:3) {
                    Text(names[title] ?? title).font(.headline).lineLimit(1).minimumScaleFactor(0.73)
                    Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength:0)
                VStack(alignment:.trailing,spacing:3) {
                    Text(ram.map { String(format:"%.1f GB",$0) } ?? "—").font(.headline).foregroundStyle(ram == nil ? Color.gray : fits ? Color.mint : Color.orange)
                    Text(ram == nil ? "Нет данных" : query.quant+" · оценка").font(.footnote).foregroundStyle(.secondary)
                }.fixedSize()
            }.frame(minHeight:68).contentShape(Rectangle())
        }.buttonStyle(.plain).contextMenu {
            Button(store.prefs.hfBookmarks[model.entry.id] == nil ? "Сохранить" : "Убрать из сохранённых") { store.bookmark(model.entry) }
        }.overlay(alignment:.bottom) { Divider() }
    }
    @ViewBuilder private var localModels:some View {
        let demo = referenceDemo && query.scale == HFScale(high:13) && query.tags.isEmpty && query.sort == "trendingScore" && !liveHF && query.term.isEmpty && query.tasks.isEmpty && store.hfFavorites.filter({$0.type == "model"}).isEmpty
        if demo {
            let examples = localExamples
            localHeading("Favorites · Demo")
            ForEach(examples.prefix(3).filter { effectiveQuery.includes($0) }) { m in localLine(m,example:true) }
            HStack { localHeading(localOrder + " · пример каталога"); Spacer(); Image(systemName:"flame").foregroundStyle(.orange) }
            let rest = Array(examples.dropFirst(3)).filter { effectiveQuery.includes($0) }
            ForEach(localOrder == "Hot" ? rest : rest.sorted { ($0.safetensors?.total ?? 0) < ($1.safetensors?.total ?? 0) }) { m in localLine(m,example:true) }
            Button { liveHF = true } label: {
                Text("Поиск в полном каталоге HF  ↗").font(.subheadline.bold()).frame(maxWidth:.infinity,minHeight:38).overlay(Capsule().stroke(Color.gray))
            }.foregroundStyle(.secondary).padding(.vertical,16)
        } else {
            let favorites = store.hfFavorites.filter { $0.type == "model" && (query.term.isEmpty || $0.repo.localizedCaseInsensitiveContains(query.term)) }
            if !favorites.isEmpty {
                localHeading("Favorites")
                ForEach(favorites) { entry in hfRow(entry) }
            }
            localHeading(localOrder + " · Hugging Face")
            HFMatches(query:effectiveQuery,sizeOrder:localOrder == "Size") { m in localLine(m,example:false) }.id(effectiveQuery).id(searchRevision)
            if liveHF && referenceDemo && query.term.isEmpty && query.scale == HFScale(high:13) && query.tags.isEmpty && query.tasks.isEmpty && query.sort == "trendingScore" { Button("Вернуть пример") { liveHF = false; localOrder = "Hot" }.padding() }
        }
    }
    @ViewBuilder private var localSaved:some View {
        let isData = localTab == "Datasets"
        let entries = store.hfFavorites.filter { (!isData || $0.type == "dataset") && (query.term.isEmpty || $0.repo.localizedCaseInsensitiveContains(query.term)) }
        if !isData { NavigationLink { lists } label: { Label("Мои списки",systemImage:"folder").padding(.vertical,12) } }
        Button(store.prefs.hfUsername.isEmpty ? "Подключить профиль HF" : "@"+store.prefs.hfUsername) { sheet = .connect }.padding(.vertical,10)
        ForEach(entries) { entry in hfRow(entry); Divider() }
        if entries.isEmpty { Text("Нет сохранённых результатов").foregroundStyle(.secondary).padding(.vertical,12) }
        if isData {
            var url = URLComponents(string:"https://huggingface.co/datasets")!
            let _ = url.queryItems = [URLQueryItem(name:"search",value:query.term)]
            if let link = url.url { Link("Поиск в Hugging Face ↗",destination:link) }
        }
    }

    private func groupHF(_ group: WatchGroup) -> [HFEntry] {
        var index = store.prefs.hfGroupEntries
        for (id, entry) in store.prefs.hfBookmarks { index[id] = entry }
        for e in store.snapshot?.entries ?? [] { index[e.id] = e }
        return group.members.compactMap { index[$0] }.sorted { $0.repo < $1.repo }
    }
    private func hfRow(_ entry: HFEntry, subtitle: String? = nil) -> some View {
        HStack(spacing: 8) {
            Button { sheet = .hf(entry) } label: {
                HStack(spacing: 8) {
                    BrandMark(name: entry.repo, fallback: entry.type == "dataset" ? "cylinder" : entry.type == "space" ? "app" : "cpu", size: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.repo).font(.subheadline.weight(.semibold))
                        HStack(spacing: 4) {
                            if store.snapshot?.likes.contains(entry) == true {
                                Image(systemName: "heart.fill").foregroundStyle(.pink).accessibilityLabel("Лайк на Hugging Face")
                            }
                            Text(subtitle ?? entry.type.capitalized)
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { store.bookmark(entry) } label: {
                Image(systemName: store.prefs.hfBookmarks[entry.id] == nil ? "star" : "star.fill")
                    .foregroundStyle(store.prefs.hfBookmarks[entry.id] == nil ? Color.gray : Color.yellow)
                    .frame(width: 44, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel("Сохранить локально " + entry.repo)
        }
    }
    private var settings: some View {
        List {
            Section("Рейтинг") {
                Button("Всё избранное") { sheet = .favorites }
                Button("Поиск по каталогу") { sheet = .search }
                Toggle("Demo A4.8 · OpenHuman и подборка",isOn:$referenceDemo)
                Text("Демо показывает гипотетический релиз и семь примеров. Весь рейтинг отсортирован по оценке.").font(.caption)
                Toggle("Personal", isOn: Binding(get: { store.prefs.personal }, set: { store.updateFilters(personal: $0) }))
                Toggle("Coding", isOn: Binding(get: { store.prefs.coding }, set: { store.updateFilters(coding: $0) }))
                Toggle("Muse Wonder", isOn: Binding(get: { store.prefs.wonder }, set: { store.prefs.wonder = $0; store.save() }))
                Text("Оценки разных Eval не объединяются. Wonder сохраняла память между заданиями.").font(.caption)
            }
            ArchitectureSettings()
            Section("Models · Artificial Analysis") {
                Stepper("Минимальный Score: " + String(minimumScore),value:$minimumScore,in:0...100)
                Text("Quality — баллы AA. Price — USD за задачу. Снимок 01.01.2027, режим Medium — 18.12.2026. В каждой группе сначала показаны наибольшие значения.").font(.caption)
            }
            Section("Возврат скрытых") {
                ForEach(store.products.filter { store.prefs.hidden.contains($0.id) }) { p in
                    Button { store.prefs.hidden.remove(p.id); store.save() } label: { ProductLabel(product: p) }
                }
            }
            Section("Данные") {
                Text("Оценки: локальный снимок декабря 2026. Hugging Face: публичный API, без токена и загрузки моделей.")
                    .font(.footnote)
            }
        }.navigationTitle("Настройки").toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { sheet = nil } } }
    }
}

struct AddProductView: View {
    let store: RadarStore
    let kind: ProductKind?
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var name = ""
    var body: some View {
        List {
            Section("Доступные") {
                ForEach(store.products.filter { (kind == nil || $0.kind == kind) && (search.isEmpty || $0.searchText.localizedCaseInsensitiveContains(search)) }) { p in
                    if kind == nil {
                        NavigationLink { ProductDetailView(store: store, id: p.id) } label: { ProductLabel(product: p) }
                    } else {
                        Button {
                            store.add(p)
                            dismiss()
                        } label: {
                            HStack {
                                ProductLabel(product: p)
                                Spacer()
                                if !p.enabled(in: store.prefs) {
                                    Text("Только избранное").font(.caption).foregroundStyle(.secondary)
                                }
                                Image(systemName: store.prefs.pins.contains(p.id) ? "star.fill" : "plus.circle")
                                    .foregroundStyle(store.prefs.pins.contains(p.id) ? Color.yellow : Color.mint)
                            }
                        }.buttonStyle(.plain).disabled(store.prefs.pins.contains(p.id))
                    }
                }
            }
            if let kind {
                Section("Нет в каталоге?") {
                    TextField("Название", text: $name)
                    Button("Добавить вручную") { store.addCustom(name, kind: kind); dismiss() }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.searchable(text: $search, prompt: "Название агента или модели")
        .navigationTitle(kind == nil ? "Поиск" : "В избранное").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
    }
}

struct ProductDetailView: View {
    let store: RadarStore
    let id: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            if let product = store.products.first(where: { $0.id == id }) {
                Section {
                    ProductLabel(product: product)
                    if product.id == "agent/deepseek harness" {
                        Text("Документы, исследования, расписания и код. В снимке есть только оценка Coding.")
                    } else { Text(product.info) }
                    if product.name == "Muse" {
                        Picker("Конфигурация", selection: Binding(get: { store.prefs.wonder }, set: { store.prefs.wonder = $0; store.save() })) {
                            Text("Spark").tag(false); Text("Wonder").tag(true)
                        }.pickerStyle(.segmented)
                    }
                }
                if product.kind == .agent {
                    ArchitectureDetails(product:product)
                    if let release = store.monitor?.releases[product.id] {
                        Section("Momentum · релиз репозитория") {
                            LabeledContent("Версия",value:release.tag_name)
                            LabeledContent("Дата",value:release.published_at ?? "—")
                            Text("Релиз репозитория не доказывает зрелость мобильного клиента и соответствие архитектуре.").font(.caption)
                            if let url = release.html_url.flatMap({URL(string:$0)}),url.host == "github.com" { Link("Release notes ↗",destination:url) }
                        }
                    }
                }
                if product.kind == .model, let aa = AnalysisBoard.result(product) {
                    Section(aa.mode == "Medium" ? "Artificial Analysis · 18.12.26" : "Artificial Analysis · 01.01.27") {
                        LabeledContent("Score",value:String(aa.score))
                        LabeledContent("Reasoning",value:aa.mode)
                        LabeledContent("Cost / Task",value:aa.cost.map { String(format:"$%.2f",$0) } ?? "—")
                        if let minutes = aa.minutes { LabeledContent("Time / Task",value:String(format:"%.1f мин",minutes)) }
                        Link("Источник AA ↗",destination:aa.source)
                    }
                }
                if product.kind == .model, let result = ArenaBoard.snapshot[product.name] {
                    Section("Agent Arena · 28.12.26") {
                        LabeledContent("Место", value: String(result.rank) + " из 83")
                        LabeledContent("Индекс", value: String(result.score))
                        if product.name == "Gemini Helium" { Text("Предварительный результат").font(.caption) }
                        Link("Источник Eval ↗", destination: URL(string: "https://arena.ai/leaderboard/agent/models/" + result.slug) ?? Benchmark.models.url)
                    }
                }
                ForEach(product.evals.filter { product.name != "Muse" || $0.configuration == (store.prefs.wonder ? "Wonder" : "Spark") }) { result in
                    Section(result.benchmark == .models ? "Архив · 23.12.26" : result.benchmark.rawValue) {
                        Text(result.configuration + " · " + result.benchmark.snapshot).font(.caption)
                        ForEach(result.labels, id: \.self) { label in
                            if let i = result.labels.firstIndex(of: label), result.values.indices.contains(i), !(result.benchmark == .coding && i == 2) { LabeledContent(label, value: result.format(i)) }
                        }
                        Link("Источник Eval ↗", destination: result.benchmark.url)
                    }
                }
                if product.evals.isEmpty && ArenaBoard.rank(product) == nil && AnalysisBoard.result(product) == nil { Text("Нет подтверждённой оценки").foregroundStyle(.secondary) }
                Section {
                    Button(store.prefs.pins.contains(id) ? "Убрать из избранного" : "В избранное") { store.pin(product) }
                    ForEach(store.prefs.groups) { group in
                        Button { store.toggleGroup(id, group: group.id) } label: {
                            HStack { Text(group.name); Spacer(); if group.members.contains(id) { Image(systemName: "checkmark") } }
                        }
                    }
                    Button("Скрыть из рейтинга", role: .destructive) {
                        store.prefs.hidden.insert(id); store.prefs.pins.remove(id); store.save(); dismiss()
                    }
                }
            }
        }.navigationTitle("Детали").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
    }
}
struct ConnectView: View {
    let store: RadarStore
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    var body: some View {
        Form {
            Section("Публичный профиль") {
                TextField("Username Hugging Face", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button {
                    Task { await store.connect(username); if store.message == nil { dismiss() } }
                } label: { if store.syncing { ProgressView() } else { Text("Импортировать") } }
                    .disabled(store.syncing || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text("Импорт публичных лайков и Collections. Пароль и токен не требуются.").font(.caption)
                if let message = store.message { Text(message).foregroundStyle(.orange) }
            }
        }.navigationTitle("Hugging Face")
            .onAppear { username = store.prefs.hfUsername }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
    }
}
struct NewGroupView: View {
    let store: RadarStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    var body: some View {
        Form {
            TextField("Название списка", text: $name)
            Button("Создать") {
                store.prefs.groups.append(WatchGroup(name: name.trimmingCharacters(in: .whitespacesAndNewlines)))
                store.save(); dismiss()
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Text("Добавляй объекты в список через карточку агента, модели или HF.").font(.caption)
        }.navigationTitle("Новый список")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
    }
}
struct HFDetailView: View {
    let store: RadarStore
    let entry: HFEntry
    @Environment(\.dismiss) private var dismiss
    @State private var meta: HFMetadata?
    @State private var error: String?
    @State private var busy = false
    private var cache: String { "hfmeta-" + Data(entry.id.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".json" }
    var body: some View {
        List {
            Section {
                Text(entry.repo).font(.headline)
                Text(entry.type.capitalized).foregroundStyle(.secondary)
                if let url = entry.url { Link("Открыть на Hugging Face", destination: url) }
                if let meta {
                    if let sha = meta.sha { LabeledContent("Revision", value: String(sha.prefix(12))) }
                    if let date = meta.lastModified { LabeledContent("Обновлено", value: String(date.prefix(10))) }
                    if let likes = meta.likes { LabeledContent("Likes", value: String(likes)) }
                    if let downloads = meta.downloads { LabeledContent("Downloads", value: String(downloads)) }
                    if let pipeline = meta.pipeline_tag { LabeledContent("Task", value: pipeline) }
                }
                if busy { ProgressView() }
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            Section {
                if store.snapshot?.likes.contains(entry) == true {
                    Label("Лайк на Hugging Face", systemImage: "heart.fill")
                }
                Button(store.prefs.hfBookmarks[entry.id] == nil ? "Сохранить локально" : "Убрать локальную звезду") { store.bookmark(entry) }
                ForEach(store.prefs.groups) { group in
                    Button {
                        if !group.members.contains(entry.id) { store.prefs.hfGroupEntries[entry.id] = entry }
                        store.toggleGroup(entry.id, group: group.id)
                    } label: {
                        HStack { Text(group.name); Spacer(); if group.members.contains(entry.id) { Image(systemName: "checkmark") } }
                    }
                }
            }
        }.navigationTitle("Hugging Face")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .task(id: entry.id) {
                meta = DiskStore.load(HFMetadata.self, cache)
                guard ["model", "space", "dataset"].contains(entry.type) else { return }
                busy = true; defer { busy = false }
                do {
                    let result = try await HFClient().metadata(entry)
                    try DiskStore.save(result, cache)
                    meta = result
                } catch { self.error = error.localizedDescription }
            }
    }
}

private struct HFMatches<Row: View>: View {
    let query: HFQuery
    let sizeOrder: Bool
    let row: (HFTrendingModel) -> Row
    @State private var results: [HFTrendingModel] = []
    @State private var next: [URL] = []
    @State private var error: String?
    @State private var busy = true
    @State private var revision = 0
    @State private var loadedRevision = -1
    @State private var visibleCount = 10
    private var orderedResults:[HFTrendingModel] { let filtered = results.filter { query.includes($0) }; return sizeOrder ? filtered.sorted { ($0.safetensors?.total ?? Int.max) < ($1.safetensors?.total ?? Int.max) } : filtered }
    var body: some View {
        Section("Результаты") {
            ForEach(orderedResults.prefix(visibleCount)) { model in row(model) }
            if busy { ProgressView().frame(maxWidth: .infinity) }
            else if let error {
                Text(error).font(.caption).foregroundStyle(.secondary)
                Button("Повторить") { revision += 1 }
            } else if results.filter({query.includes($0)}).isEmpty && next.isEmpty {
                Text("Моделей не найдено. Измени название или фильтры.").foregroundStyle(.secondary)
            } else if results.filter({query.includes($0)}).count > visibleCount || !next.isEmpty {
                Button("Показать ещё") {
                    if results.filter({query.includes($0)}).count <= visibleCount { revision += 1 }
                    visibleCount += 10
                }
            }
        }.task(id: revision) {
            guard loadedRevision != revision else { return }
            busy = true
            error = nil
            defer { busy = false }
            do {
                if results.isEmpty { try await Task.sleep(nanoseconds: 350_000_000) }
                let urls = next.isEmpty ? try query.urls() : next
                var pages = [[HFTrendingModel]]()
                var links = [URL]()
                for url in urls {
                    try Task.checkCancellation()
                    let (data, response) = try await HFClient().fetch(url)
                    pages.append(try JSONDecoder().decode([HFTrendingModel].self, from: data))
                    if let link = HFClient.nextURL(response.value(forHTTPHeaderField: "Link"), relativeTo: url),
                       link != url, link.path == "/api/models", HFClient.allowed(link) { links.append(link) }
                }
                try Task.checkCancellation()
                results = query.ordered(results + pages.flatMap { $0 })
                next = links
                loadedRevision = revision
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct RadarNavigation: View {
    @Binding var selection: RadarTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicator
    var body: some View {
        HStack(spacing: 0) {
            ForEach(RadarTab.allCases) { item in
                let selected = item == selection
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { selection = item }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.icon)
                            .symbolVariant(.none)
                            .font(.system(size: 21, weight: .medium))
                            .frame(height: 25)
                        Text(item.rawValue).font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(selected ? Color.mint : Color(white: 0.66))
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct HFEditor: View {
    @State var draft: HFQuery
    let sizeFirst: Bool
    let apply: (HFQuery) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var term = ""
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                sizeControls
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Найти назначение", text: $term).autocorrectionDisabled()
                    if !term.isEmpty { Button { term = "" } label: { Image(systemName: "xmark.circle.fill") } }
                }.padding(10).background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10)).padding(.horizontal)
                List {
                    Section("Hardware · RAM / Size") {
                        Picker("Профиль",selection:$draft.hardware) {
                            ForEach([HFQuery.custom,"Mac M1","Lenovo"],id:\.self) { Text($0) }
                        }.onChange(of:draft.hardware) { _, value in
                            if value == HFQuery.custom {
                                let term = draft.name
                                draft = HFQuery.restore("local.custom58")
                                draft.name = term
                            } else {
                                draft.ram = value == "Mac M1" ? 8 : 16
                                draft.reserve = 3
                            }
                        }
                        if draft.hardware == HFQuery.custom {
                            TextField("Название устройства",text:$draft.profileName)
                        }
                        Stepper("RAM: " + String(draft.ram) + " GB",value:$draft.ram,in:2...512)
                            .onChange(of:draft.ram) { _,ram in draft.reserve = min(draft.reserve,ram-1) }
                        Stepper("Резерв: " + String(draft.reserve) + " GB",value:$draft.reserve,in:0...max(0,draft.ram-1))
                        LabeledContent("Доступно для модели",value:String(max(0,draft.ram-draft.reserve)) + " GB")
                        Toggle("По оценке RAM",isOn:$draft.fit)
                    }
                    Section("Runtime / Format") {
                        Picker("Формат",selection:$draft.format) { ForEach(["All","GGUF","MLX","ONNX","Safetensors"],id:\.self) { Text($0) } }
                        Picker("Runtime (формат)",selection:$draft.runtime) { ForEach(["All","Ollama","llama.cpp","MLX","LM Studio","ONNX"],id:\.self) { Text($0) } }
                    }
                    Section("Quant / Context") {
                        Picker("Квантизация для оценки",selection:$draft.quant) { ForEach(["Q2","Q3","Q4","Q5","Q6","Q8","FP16"],id:\.self) { Text($0) } }
                        Picker("Контекст для оценки",selection:$draft.context) { ForEach([4,8,16,32,64,128],id:\.self) { Text(String($0)+"K").tag($0) } }
                        Text("RAM — ориентир по весам, накладным расходам и условному резерву KV-cache (0.06 GB на 1K токенов). Реальный контекст и совместимость Runtime не подтверждаются. Неизвестный размер исключается RAM-фильтром.").font(.caption)
                    }
                    Section("Tools / Reasoning") {
                        Toggle("Tool calling (тег HF)",isOn:$draft.toolCalling)
                        Toggle("Reasoning (тег HF)",isOn:$draft.reasoning)
                        Picker("Сортировка",selection:$draft.sort) {
                            Text("Hot").tag("trendingScore"); Text("Popular").tag("downloads"); Text("New").tag("createdAt")
                        }
                    }
                    Section(draft.tasks.isEmpty ? "Любая задача · можно выбрать до 3" : "Выбрано " + String(draft.tasks.count) + " из 3") {
                        ForEach(HFUse.allCases.filter { item in
                            item != .any && (term.isEmpty || item.rawValue.localizedCaseInsensitiveContains(term) || item.tag?.localizedCaseInsensitiveContains(term) == true)
                        }, id: \.self) { item in
                            let on = draft.tasks.contains(item)
                            Button {
                                if on { draft.tasks.remove(item) } else { draft.tasks.insert(item) }
                            } label: {
                                HStack {
                                    Text(item.rawValue)
                                    Spacer()
                                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(on ? Color.mint : Color.secondary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(!on && draft.tasks.count >= 3)
                        }
                    }
                }.listStyle(.plain).scrollDismissesKeyboard(.immediately)
                Button { apply(draft); dismiss() } label: {
                    Text(draft.hardware == HFQuery.custom ? "Сохранить профиль" : "Применить").font(.headline).frame(maxWidth: .infinity, minHeight: 34)
                }.buttonStyle(.borderedProminent).tint(.mint).foregroundStyle(.black).padding(.horizontal)
            }
            .navigationTitle(sizeFirst ? "Размер" : "Фильтры").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Сбросить") { let name = draft.name; draft = HFQuery(name:name,scale:HFScale(high:13)); term = "" } }
            }
        }
    }
    private var sizeControls: some View {
        VStack(spacing: 2) {
            HStack {
                Text("Параметры").font(.subheadline)
                Spacer()
                Text(draft.scale == .any ? "Без ограничений" : draft.scale.label).monospacedDigit().foregroundStyle(.mint)
            }
            HFRange(value: $draft.scale)
            HStack(spacing: 6) {
                ForEach([HFScale.any, .tiny, HFScale(high: 13), HFScale(low: 13, high: 22), HFScale(low: 26)], id: \.self) { preset in
                    Button(preset == .any ? "Любой" : preset.label) { draft.scale = preset }
                        .buttonStyle(.bordered).controlSize(.small).font(.caption).lineLimit(1).minimumScaleFactor(0.7)
                        .tint(draft.scale == preset ? Color.mint : Color.gray)
                }
            }
        }.padding(.horizontal).padding(.vertical, 10)
    }
}
private struct HFRange: View {
    @Binding var value: HFScale
    @State private var lower: Bool?
    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 30)
            let step = width / CGFloat(HFScale.last)
            let left = 15 + step * CGFloat(value.low)
            let right = 15 + step * CGFloat(value.high)
            ZStack(alignment: .leading) {
                Capsule().fill(.gray.opacity(0.4)).frame(width: width, height: 5).offset(x: 15)
                Capsule().fill(Color.mint).frame(width: right-left, height: 5).offset(x: left)
                ForEach([true,false], id: \.self) { low in
                    Circle().fill(.white).overlay(Circle().stroke(Color.mint, lineWidth: 2))
                        .frame(width: 26, height: 26).offset(x: (low ? left : right) - 13)
                        .accessibilityLabel(low ? "Минимум" : "Максимум")
                        .accessibilityValue(HFScale.stops[low ? value.low : value.high])
                        .accessibilityAdjustableAction { direction in
                            value.move(lower: low, to: (low ? value.low : value.high) + (direction == .increment ? 1 : -1))
                        }
                }
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let low = lower ?? (drag.startLocation.x < (left+right)/2)
                lower = low
                value.move(lower: low, to: Int(((drag.location.x - 15) / step).rounded()))
            }.onEnded { _ in lower = nil })
        }.frame(height: 44)
    }
}
