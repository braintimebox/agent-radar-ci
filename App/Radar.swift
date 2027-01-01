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
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-seedModels") {
            for product in base where [1, 2, 30].contains(ArenaBoard.rank(product) ?? 0) { prefs.pins.insert(product.id) }
        }
        #endif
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
        switch self { case .agents: return "person.2"; case .models: return "cube"; case .localAI: return "cpu" }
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
    @AppStorage("modelSort.v1") private var modelSort = ModelSort.price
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
                    .background(Color(white: 0.055))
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
    private func header(_ t: RadarTab) -> some View {
        HStack {
            if t == .localAI {
                BrandMark(name: "Hugging Face", fallback: "globe", size: 28)
                Text("LocalAI").bold()
                Text("HF").font(.caption.bold()).foregroundStyle(.secondary)
                Spacer()
                NavigationLink { lists } label: { Image(systemName: "folder").frame(width: 44, height: 44) }.accessibilityLabel("Мои списки")
                Button { sheet = .connect } label: { Image(systemName: "person.crop.circle").frame(width: 44, height: 44) }.accessibilityLabel("Профиль HF")
            } else {
                Image(systemName: "scope").foregroundStyle(.mint)
                Text("Radar").bold().lineLimit(1)
                Text("A" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "4.8")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if t == .agents {
                    Button { sheet = .favorites } label: { Image(systemName: "star").frame(width: 44, height: 44) }.accessibilityLabel("Всё избранное")
                }
                Button { sheet = .search } label: { Image(systemName: "magnifyingglass").frame(width: 44, height: 44) }.accessibilityLabel("Поиск")
                Button { sheet = .add(t == .models ? .model : .agent) } label: { Image(systemName: "plus").frame(width: 44, height: 44) }.accessibilityLabel("Добавить")
            }
        }.font(.title2).tint(.white).padding(.top, 8).padding(.horizontal, 16)
    }
    @State private var allModels = false
    private var modelBoard: some View {
        VStack(spacing: 8) {
            HStack {
                Menu {
                    Button("Обзор") { allModels = false }
                    Button("Все модели") { allModels = true }
                    Button("Настройки") { sheet = .settings }
                } label: {
                    HStack(spacing: 5) {
                        Text(allModels ? "Все модели" : "Модели").font(.title3.bold()).foregroundStyle(.white)
                        Image(systemName: "chevron.down").font(.caption.bold())
                    }
                }
                Spacer()
                Link("Eval ↗", destination: AnalysisBoard.source).font(.subheadline.weight(.semibold))
            }
            HStack {
                Text("AA v5.1 · 18.12.26")
                Spacer()
                Button { sheet = .favorites } label: { Label("Избранное", systemImage: "star") }
            }.font(.caption).foregroundStyle(.secondary)
            Picker("Показатель",selection:$modelSort) {
                ForEach(ModelSort.allCases,id:\.self) { Text($0.rawValue + ($0 == .price ? " ↑" : " ↓")).tag($0) }
            }.pickerStyle(.segmented)
            if allModels {
                HStack { Spacer(); modelColumns }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(AnalysisBoard.sorted(store.models.filter { minimumScore == 0 || (AnalysisBoard.result($0)?.score ?? -1) >= minimumScore },modelSort)) { p in
                            modelLine(p, rank: nil).padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
            } else {
                let groups = AnalysisBoard.sections(store.products, store.prefs, modelSort,minScore:minimumScore)
                let shown = groups.favorites + groups.top
                if shown.isEmpty {
                    ContentUnavailableView("Все модели скрыты", systemImage: "eye.slash", description: Text("Вернуть модели можно в настройках."))
                } else {
                    GeometryReader { geo in
                        let titles = (groups.favorites.isEmpty ? 0 : 1) + (groups.top.isEmpty ? 0 : 1)
                        let rowHeight = min(58, max(1, (geo.size.height - CGFloat(titles * 23) - 6) / 10))
                        VStack(spacing: 0) {
                            modelGroup(groups.favorites, title: "Favorites", pinned: true, height: rowHeight)
                            modelGroup(groups.top, title: "Leaderboard", pinned: false, height: rowHeight)
                        }
                    }
                    if shown.contains(where: { $0.name == "Gemini Helium" }) {
                        Text("¹ Предварительный результат").font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }.padding(.horizontal, 16)
    }
    @ViewBuilder private func modelGroup(_ items: [Product], title: String, pinned: Bool, height: CGFloat) -> some View {
        if !items.isEmpty {
            HStack {
                Text(title).foregroundStyle(pinned ? Color.yellow : Color.secondary)
                Spacer()
                modelColumns
            }.font(.caption).frame(height: 23)
            ForEach(items) { p in
                modelLine(p, rank: nil)
                    .frame(height: height)
                    .overlay(alignment: .bottom) { Divider() }
            }
        }
    }
    private var modelColumns: some View {
        HStack(spacing:4) {
            Text("Score").frame(width:42,alignment:.trailing)
            Text("Cost/Task").frame(width:68,alignment:.trailing)
            if modelSort == .value { Text("Value").frame(width:45,alignment:.trailing) }
        }.font(.caption2).foregroundStyle(.secondary).padding(.trailing,44)
    }
    private func modelNumbers(_ p:Product) -> some View {
        let r = AnalysisBoard.result(p)
        return HStack(spacing:4) {
            Text(r.map { String($0.score) } ?? "—").frame(width:42,alignment:.trailing).foregroundStyle(modelSort == .quality ? Color.mint : Color.primary)
            Text(r?.cost.map { String(format:"$%.2f",$0) } ?? "—").frame(width:68,alignment:.trailing).foregroundStyle(modelSort == .price ? Color.mint : Color.primary)
            if modelSort == .value { Text(analysisText(p)).frame(width:45,alignment:.trailing).foregroundStyle(.mint) }
        }.font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
    }
    private func modelLine(_ p: Product, rank: Int?) -> some View {
        HStack(spacing: 0) {
            Button { sheet = .detail(p.id) } label: {
                HStack(spacing: 8) {
                    BrandMark(name: p.name, fallback: "cpu", size: 31)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name.replacingOccurrences(of: " · Max", with: "")).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.74)
                        Text(AnalysisBoard.result(p)?.mode ?? p.info).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 3)
                    modelNumbers(p)
                }.frame(maxHeight: .infinity).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { store.pin(p) } label: {
                Image(systemName: store.prefs.pins.contains(p.id) ? "star.fill" : "star")
                    .foregroundStyle(store.prefs.pins.contains(p.id) ? Color.yellow : Color.gray)
                    .frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("Избранное " + p.name)
        }
    }
    private func analysisText(_ p:Product) -> String {
        guard let r = AnalysisBoard.result(p) else { return "—" }
        switch modelSort {
        case .price: return r.cost.map { String(format:"$%.2f",$0) } ?? "—"
        case .quality: return String(r.score)
        case .value: return r.value.map { String(format:"%.1f",$0) } ?? "—"
        }
    }
    private func analysisSubtitle(_ p:Product) -> String {
        guard let r = AnalysisBoard.result(p) else { return p.info + " · AA —" }
        return r.mode + (modelSort == .quality ? (r.cost.map { String(format:" · $%.2f/task",$0) } ?? " · $—") : " · Score " + String(r.score))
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
        let rows = agentRows
        let active = store.prefs.personal || store.prefs.coding
        let architecture = rows.filter { ArchitectureBoard.full($0.id,fitValues) }
        let remaining = rows.filter { !ArchitectureBoard.full($0.id,fitValues) }
        let favorites = remaining.filter { store.prefs.pins.contains($0.id) }
        let demo = referenceDemo && benchmark == .personal && metric == 0 && !store.prefs.wonder && architecture.isEmpty && rows.contains { $0.id == "agent/openhuman" && !store.prefs.pins.contains($0.id) }
        let eligible = remaining.filter { !store.prefs.pins.contains($0.id) && $0.result(benchmark,wonder:store.prefs.wonder) != nil }
        let sample = ["Instinct","Claude Duet","Town","Fo","Hark Pro","Kimi AI Agent","Poke"]
        let ranked = demo ? eligible.filter { sample.contains($0.name) } : eligible
        let discovery = ArchitectureBoard.discovery(remaining.filter { (!demo || $0.id != "agent/openhuman") && !store.prefs.pins.contains($0.id) && $0.result(benchmark,wonder:store.prefs.wonder) == nil })
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Menu {
                    if store.prefs.personal { benchmarkChoice(.personal) }
                    if store.prefs.coding { benchmarkChoice(.coding) }
                    if benchmark == .personal {
                        Picker("Критерий", selection: $personalMetric) {
                            Text("Общий").tag(0); Text("Разовые").tag(1); Text("Долгие").tag(2)
                        }
                    }
                    Button { sheet = .settings } label: { Label("Настройки", systemImage: "slider.horizontal.3") }
                } label: {
                    HStack(spacing: 4) {
                        Text(active ? (benchmark == .personal ? ["Personal Agents","Разовые","Долгие"][min(max(personalMetric,0),2)] : "Coding Agents") : "Нет активных Eval")
                        Image(systemName:"chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.mint)
                    }.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                }.accessibilityLabel("Выбрать Eval")
                Spacer()
                if active { Link("Eval ↗",destination:benchmark.url).font(.subheadline.weight(.semibold)) }
                Button { sheet = .settings } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 38,height: 34)
                }.accessibilityLabel("Настройки рейтинга")
            }.padding(.bottom,4)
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
                        if demo { demoArchitecture }
                        agentSection("Architecture",items:architecture,benchmark:benchmark,metric:metric,highlight:.mint)
                        agentSection("Favorites",items:favorites,benchmark:benchmark,metric:metric,highlight:.yellow)
                        if !ranked.isEmpty {
                            agentSection("Leaderboard",items:Array(ranked.prefix(7)),benchmark:benchmark,metric:metric)
                            Button { sheet = .leaderboard } label: {
                                HStack { Text("Весь рейтинг"); Spacer(); Image(systemName:"chevron.right") }
                                    .font(.subheadline.weight(.medium)).frame(minHeight:40).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.mint)
                        }
                        if !discovery.isEmpty {
                            agentSection("Discovery",items:showAllDiscovery ? discovery : Array(discovery.prefix(5)),benchmark:benchmark,metric:metric)
                            if discovery.count > 5 {
                                Button(showAllDiscovery ? "Свернуть" : "Все кандидаты · " + String(discovery.count)) { showAllDiscovery.toggle() }
                                    .font(.subheadline.weight(.medium)).frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,10)
                            }
                        }
                        if store.prefs.personal { discoveredRepos }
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
                Button("Demo  ×") { referenceDemo = false }
                    .font(.caption.bold()).foregroundStyle(.orange).padding(.horizontal,9).padding(.vertical,4)
                    .background(Color.orange.opacity(0.13),in:Capsule()).accessibilityLabel("Закрыть демо")
            }
            Button { sheet = .detail("agent/openhuman") } label: {
                HStack {
                    BrandMark(name:"OpenHuman",fallback:"person",size:30)
                    VStack(alignment:.leading,spacing:1) {
                        Text("OpenHuman").font(.subheadline.bold())
                        Text("Гипотетический будущий релиз").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("100%").bold().foregroundStyle(.mint)
                }.padding(8).background(Color.mint.opacity(0.08),in:RoundedRectangle(cornerRadius:12))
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
    @ViewBuilder private func agentSection(_ name:String, items:[Product], benchmark:Benchmark, metric:Int, highlight:Color = .white) -> some View {
        if !items.isEmpty {
            HStack {
                Text(name).font(.subheadline.bold()).foregroundStyle(highlight)
                Spacer()
                if name == "Leaderboard" { Text(benchmark.rawValue).foregroundStyle(.secondary) }
                else if name == "Architecture" { Text("100%").foregroundStyle(.mint) }
                else { Text(String(items.count)).foregroundStyle(.secondary) }
            }.font(.caption.weight(.semibold)).padding(.top,7).padding(.bottom,2)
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
                    BrandMark(name: product.name, fallback: product.kind == .model ? "cpu" : "person.crop.circle",size:30)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(product.name == "Dots" ? "OpenAI Dots" : product.name == "Hermes" ? "Hermes Agent" : product.name).font(.subheadline.bold()).lineLimit(1)
                        if architecture {
                            Text("Eval " + (product.result(benchmark,wonder:store.prefs.wonder)?.format(metric) ?? "—")).font(.caption2).foregroundStyle(.secondary)
                        } else if product.name == "Muse" {
                            Text(store.prefs.wonder ? "Meta · Wonder" : "Meta · Spark").font(.caption).foregroundStyle(.secondary)
                        } else if product.id == "agent/deepseek harness" && benchmark == .personal {
                            Text("Нет Personal Eval").font(.caption).foregroundStyle(.secondary)
                        } else if product.result(benchmark,wonder:store.prefs.wonder) == nil && product.info != benchmark.rawValue {
                            Text(product.name == "Rakazo" ? "Bots-first" : product.info).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    Text(architecture ? "100%" : product.result(benchmark, wonder: store.prefs.wonder)?.format(metric).replacingOccurrences(of:"%",with:"") ?? "—").fixedSize(horizontal: true, vertical: false)
                        .font(.headline.weight(.semibold)).monospacedDigit().foregroundStyle(architecture ? Color.mint : Color.primary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { store.pin(product) } label: {
                Image(systemName: store.prefs.pins.contains(product.id) ? "star.fill" : "star")
                    .foregroundStyle(store.prefs.pins.contains(product.id) ? Color.yellow : Color.secondary)
                    .frame(width: 44, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel("Избранное " + product.name)
        }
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
    @State private var query = ProcessInfo.processInfo.arguments.contains("-video") ? HFQuery(tasks: [.video]) : ProcessInfo.processInfo.arguments.contains("-testSearch") ? HFQuery(name: "Qwen", tasks: [.text], scale: .medium) : HFQuery()
    #else
    @State private var query = HFQuery()
    #endif
    private var hfLibrary: some View {
        VStack(spacing: 0) {
            HFControls(query: $query)
            hfFeed
        }
    }
    private var hfFeed: some View {
        List {
            if query.active {
                HFMatches(query: query) { model in
                    hfRow(model.entry, subtitle: model.summary + (query.estimate(model).map { String(format:" · ~%.1f GB RAM", $0) } ?? ""))
                }.id(query).id(searchRevision)
            } else {
            Section("Hot") {
                ForEach(store.hot?.models ?? []) { model in
                    hfRow(model.entry, subtitle: model.summary + (query.estimate(model).map { String(format:" · ~%.1f GB RAM", $0) } ?? ""))
                }
                if store.hotLoading { ProgressView() }
                if let error = store.hotError { Text(error).font(.caption).foregroundStyle(.orange) }
                if store.hot == nil && !store.hotLoading && store.hotError == nil {
                    Text("Загрузка моделей…").foregroundStyle(.secondary)
                }
            }
            }
            Section("Сохранено на HF и в приложении") {
                Picker("Тип", selection: $hfFilter) {
                    Text("Все").tag("All"); Text("Models").tag("model"); Text("Spaces").tag("space")
                }.pickerStyle(.segmented)
                if store.prefs.hfUsername.isEmpty {
                    Button("Подключить профиль HF") { sheet = .connect }
                } else {
                    Text("@" + store.prefs.hfUsername).font(.caption).foregroundStyle(.secondary)
                }
                let entries = store.hfFavorites.filter { ($0.type == "model" || $0.type == "space") && (hfFilter == "All" || $0.type == hfFilter) }
                ForEach(entries) { hfRow($0) }
                if entries.isEmpty { Text("Нет избранного").font(.caption).foregroundStyle(.secondary) }
                if let message = store.message { Text(message).font(.caption).foregroundStyle(.orange) }
            }
            Section("Datasets") {
                let datasets = store.hfFavorites.filter { $0.type == "dataset" }
                ForEach(datasets) { hfRow($0) }
                if datasets.isEmpty { Text("Нет сохранённых датасетов").font(.caption).foregroundStyle(.secondary) }
            }
        }.listStyle(.plain).scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .task { await store.refreshHot(); await store.refresh() }
        .refreshable {
            if query.active { searchRevision += 1 }
            else { await store.refreshHot(force: true); await store.refresh(force: true) }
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
                Text("Price: USD за задачу AA. Value: Score/$, расчётная величина. Снимок v5.1, 18.12.2026. Нет данных — не включается в топ выбранной метрики.").font(.caption)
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
                    Section("Artificial Analysis v5.1 · 18.12.26") {
                        LabeledContent("Score",value:String(aa.score))
                        LabeledContent("Reasoning",value:aa.mode)
                        LabeledContent("Cost / Task",value:aa.cost.map { String(format:"$%.2f",$0) } ?? "—")
                        LabeledContent("Score / $",value:aa.value.map { String(format:"%.1f",$0) } ?? "—")
                        LabeledContent("Time / Task",value:"Нет данных")
                        LabeledContent("Tokens / Task",value:"Нет данных")
                        Link("Источник AA ↗",destination:AnalysisBoard.source)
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

private struct HFControls: View {
    @Binding var query: HFQuery
    @State private var showFilters = false
    @State private var sizeFirst = false
    @FocusState private var focused: Bool
    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Название модели или автор", text: $query.name)
                    .focused($focused).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search).onSubmit { focused = false }
                if !query.name.isEmpty {
                    Button { query.name = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel("Очистить название")
                }
            }.padding(.horizontal, 12).frame(minHeight: 40).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            Button { focused = false; sizeFirst = false; showFilters = true } label: {
                HStack {
                    Image(systemName:"desktopcomputer")
                    Text(query.hardware).bold()
                    Text(String(query.ram) + " GB RAM")
                    Spacer()
                    Text(query.quant + " · " + String(query.context) + "K")
                    Image(systemName:"chevron.right")
                }.font(.caption).padding(.vertical,7).contentShape(Rectangle())
            }.foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button { focused = false; sizeFirst = false; showFilters = true } label: {
                    filterTitle(query.taskLabel, !query.tasks.isEmpty)
                }
                Button { focused = false; sizeFirst = true; showFilters = true } label: {
                    filterTitle(query.scale.label, query.scale != .any)
                }.fixedSize()
                Spacer(minLength: 0)
                Button { focused = false; sizeFirst = false; showFilters = true } label: { Label("Фильтры",systemImage:"slider.horizontal.3") }.accessibilityLabel("Расширенные фильтры")
                if query.active {
                    Button("Сбросить") { query = HFQuery(); focused = false }.fixedSize()
                }
            }.font(.subheadline).frame(minHeight: 42)
        }.padding(.horizontal, 16)
        .sheet(isPresented: $showFilters) {
            HFEditor(draft: query, sizeFirst: sizeFirst) { query = $0 }
                .presentationDetents([.medium, .large])
        }
        #if targetEnvironment(simulator)
        .onAppear { if ProcessInfo.processInfo.arguments.contains("-filters") { showFilters = true } }
        #endif
    }
    private func filterTitle(_ title: String, _ active: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
            Image(systemName: "chevron.down").font(.caption2.bold())
        }.foregroundStyle(active ? Color.mint : Color.primary)
    }
}
private struct HFMatches<Row: View>: View {
    let query: HFQuery
    let row: (HFTrendingModel) -> Row
    @State private var results: [HFTrendingModel] = []
    @State private var next: [URL] = []
    @State private var error: String?
    @State private var busy = true
    @State private var revision = 0
    @State private var loadedRevision = -1
    @State private var visibleCount = 10
    var body: some View {
        Section("Результаты") {
            ForEach(results.filter { query.includes($0) }.prefix(visibleCount)) { model in row(model) }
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
                            .symbolVariant(selected ? .fill : .none)
                            .font(.system(size: 21, weight: .medium))
                            .frame(height: 25)
                        Text(item.rawValue).font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(selected ? Color.mint : Color(white: 0.66))
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background {
                        if selected {
                            LinearGradient(colors: [.mint.opacity(0.10), .clear], startPoint: .top, endPoint: .bottom)
                        }
                    }
                    .overlay(alignment: .top) {
                        if selected {
                            Capsule().fill(Color.mint).frame(width: 38, height: 2)
                                .matchedGeometryEffect(id: "selection", in: indicator)
                        }
                    }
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
                            ForEach(["Mac M1","Lenovo","Custom"],id:\.self) { Text($0) }
                        }.onChange(of:draft.hardware) { _, value in if value != "Custom" { draft.ram = 8 } }
                        Stepper("RAM: " + String(draft.ram) + " GB",value:$draft.ram,in:4...128,step:4)
                        Stepper("Резерв: " + String(draft.reserve) + " GB",value:$draft.reserve,in:0...16)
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
                    Text("Применить").font(.headline).frame(maxWidth: .infinity, minHeight: 34)
                }.buttonStyle(.borderedProminent).tint(.mint).foregroundStyle(.black).padding(.horizontal)
            }
            .navigationTitle(sizeFirst ? "Размер" : "Фильтры").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Сбросить") { let name = draft.name; draft = HFQuery(name:name); term = "" } }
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
