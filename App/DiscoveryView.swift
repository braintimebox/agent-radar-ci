import SwiftUI

struct DiscoveryView: View {
    let store: RadarStore
    @AppStorage("fit.preferences.v1") private var data = Data()
    @State private var tuning = false
    @State private var selected: Product?
    @State private var expanded = false
    private var values: [String:Int] { (try? JSONDecoder().decode([String:Int].self,from:data)) ?? [:] }
    private func write(_ key:String, _ value:Int?) {
        var next = values
        next[key] = value
        if let result = try? JSONEncoder().encode(next) { data = result }
    }
    private func choice(_ key:String, _ initial:Int) -> Binding<Int> {
        Binding(get: { values[key] ?? initial }, set: { write(key,$0) })
    }
    private var entries: [AgentFit] { AgentFit.ranked(store.agents,values) }
    var body: some View {
        let rows = entries
        let known = rows.filter { $0.group == 0 }
        let partial = rows.filter { $0.group == 1 && $0.stage != 0 }
        let rest = rows.filter { $0.group == 2 || $0.stage == 0 }
        VStack(spacing: 0) {
            HStack {
                Text(values["beta"] == 1 ? "Включая бета-версии" : "Без бета-версий").foregroundStyle(.secondary)
                Spacer()
                Button { tuning = true } label: { Label("Критерии",systemImage:"slider.horizontal.3") }
            }.font(.subheadline).padding(.horizontal,16).padding(.vertical,8)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:0) {
                    if known.isEmpty {
                        Text("Все обязательные условия пока не подтверждены ни у одного агента.")
                            .font(.subheadline).foregroundStyle(.secondary).padding(.vertical,10)
                    }
                    section("Подходят",known)
                    section("Нужно проверить",partial)
                    if !rest.isEmpty {
                        DisclosureGroup("Остальные · " + String(rest.count),isExpanded:$expanded) {
                            ForEach(rest) { item in line(item) }
                        }.font(.subheadline).padding(.vertical,14)
                    }
                    if rows.isEmpty { Text("Проверьте фильтр бета-версий и активные рейтинги.").font(.footnote) }
                }.padding(.horizontal,16)
            }
        }
        .sheet(isPresented:$tuning) { preferences }
        .sheet(item:$selected) { p in details(p) }
    }
    @ViewBuilder private func section(_ title:String,_ rows:[AgentFit]) -> some View {
        if !rows.isEmpty {
            Text(title + " · " + String(rows.count)).font(.footnote.bold()).foregroundStyle(.mint).padding(.vertical,8)
            ForEach(rows) { item in line(item) }
        }
    }
    private func subtitle(_ item:AgentFit) -> String {
        if let key = item.denied.first { return "Нет · " + key.rawValue }
        if item.stage == 0 { return "Статус iOS неизвестен" }
        if let key = item.missing.first { return "Проверить · " + key.rawValue }
        return item.product.name == "Hermes" ? "Нужен сервер" : "Обязательные условия выполнены"
    }
    private func line(_ item:AgentFit) -> some View {
        let p = item.product
        let pinned = store.prefs.pins.contains(p.id)
        return VStack(spacing:0) {
            HStack(spacing:4) {
                Button { selected = p } label: {
                    HStack(spacing:10) {
                        BrandMark(name:p.name,fallback:p.name == "Ox" ? "hammer.fill" : "sparkles",size:30)
                        VStack(alignment:.leading,spacing:4) {
                            HStack {
                                Text(p.name).font(.subheadline.bold())
                                if item.stage == 2 { Text("Beta").font(.caption).foregroundStyle(.orange) }
                            }
                            Text(subtitle(item)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength:0)
                        if item.total > 0 {
                            Text(String(item.confirmed) + "/" + String(item.total)).font(.subheadline.bold()).monospacedDigit()
                                .accessibilityLabel("Подтверждено \(item.confirmed) из \(item.total)")
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Button { store.pin(p) } label: {
                    Image(systemName:pinned ? "star.fill":"star").foregroundStyle(pinned ? Color.yellow : Color.secondary).frame(width:44,height:44)
                }.accessibilityLabel("Избранное " + p.name)
            }.padding(.vertical,9)
            Divider()
        }
    }
    private var preferences: some View {
        NavigationStack {
            Form {
                Toggle("Показывать бета-версии",isOn:Binding(get:{ values["beta"] == 1 },set:{ write("beta",$0 ? 1:0) }))
                Section {
                    ForEach(Need.allCases,id:\.self) { key in
                        Picker(key.rawValue,selection:choice(key.rawValue,key.initial)) {
                            Text("Неважно").tag(0)
                            Text("Желательно").tag(1)
                            Text("Важно").tag(2)
                            Text("Обязательно").tag(3)
                        }
                    }
                } footer: {
                    Text("Счётчик показывает подтверждённые условия из выбранных. Важные влияют на порядок вдвое сильнее желательных. Без подтверждения обязательного условия агент не попадёт в подборку.")
                }
                Button("Сбросить критерии") {
                    var next = values
                    for key in Need.allCases { next[key.rawValue] = nil }
                    next["beta"] = nil
                    if let result = try? JSONEncoder().encode(next) { data = result }
                }
            }.navigationTitle("Критерии").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Готово") { tuning = false } }
        }
    }
    private func details(_ p:Product) -> some View {
        let item = AgentFit(p,values)
        return NavigationStack {
            Form {
                Section {
                    Picker("Версия iOS",selection:choice(p.id+"/stage",item.stage)) {
                        Text("Неизвестно").tag(0)
                        Text("Релиз").tag(1)
                        Text("Beta / Preview").tag(2)
                    }
                    if let code = AgentFit.sources[p.id], let url = URL(string:"https://apps.apple.com/app/id"+code) {
                        Link("App Store ↗",destination:url)
                    }
                    NavigationLink("Карточка и Eval") { ProductDetailView(store:store,id:p.id) }
                } footer: {
                    Text("Релиз означает публичную версию приложения. Отдельные функции могут оставаться в бете.")
                }
                Section {
                    ForEach(Need.allCases,id:\.self) { key in
                        let path = p.id + "/" + key.rawValue
                        Picker(selection:choice(path,AgentFit.fact(p.id,key,[:]))) {
                            Text("Неизвестно").tag(0)
                            Text("Да").tag(1)
                            Text("Нет").tag(-1)
                            Text("Beta").tag(2)
                        } label: {
                            Text(key.rawValue + (values[path] == nil ? "" : " •"))
                        }
                    }
                } header: { Text("Возможности") }
                footer: { Text("Локальная оценка · 01.01.2027. Точкой отмечены ваши изменения. Функции в бете не засчитываются. Ручной режим означает выбор исполнителя в том же процессе, где доступно автоделегирование.") }
                Button("Отменить мои отметки") {
                    let next = values.filter { !$0.key.hasPrefix(p.id + "/") }
                    if let result = try? JSONEncoder().encode(next) { data = result }
                }
            }.navigationTitle(p.name).navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Готово") { selected = nil } }
        }
    }
}

struct ArchitectureSettings: View {
    @AppStorage("fit.preferences.v1") private var data = Data()
    private var values:[String:Int] { (try? JSONDecoder().decode([String:Int].self,from:data)) ?? [:] }
    private func binding(_ key:String, initial:Int, on:Int, off:Int) -> Binding<Bool> {
        Binding(get:{ (values[key] ?? initial) == on },set:{ selected in
            var next = values; next[key] = selected ? on : off
            if let d = try? JSONEncoder().encode(next) { data = d }
        })
    }
    var body: some View {
        Section("Architecture · Hermes One") {
            ForEach(ArchitectureCriterion.allCases,id:\.self) { key in
                Toggle(key.rawValue,isOn:binding("arch/profile/" + key.rawValue,initial:1,on:1,off:-1))
            }
            Toggle("Только подтверждённые Stable",isOn:binding("stableOnly",initial:0,on:1,off:0))
            Toggle("Показывать Beta",isOn:binding("beta",initial:0,on:1,off:0))
            Text("Раздел Architecture появляется только при полной проверке каждого выбранного условия. Чек-лист находится в карточке агента.").font(.caption)
        }
    }
}
struct ArchitectureDetails: View {
    let product:Product
    @AppStorage("fit.preferences.v1") private var data = Data()
    private var values:[String:Int] { (try? JSONDecoder().decode([String:Int].self,from:data)) ?? [:] }
    private func binding(_ key:String) -> Binding<Int> {
        Binding(get:{values[key] ?? 0},set:{ value in
            var next = values; next[key] = value
            if let d = try? JSONEncoder().encode(next) { data = d }
        })
    }
    var body: some View {
        Section("Architecture · Моя проверка") {
            LabeledContent("Подтверждено",value:String(ArchitectureBoard.count(product.id,values)) + "/" + String(ArchitectureBoard.profile(values).count))
            ForEach(ArchitectureBoard.profile(values),id:\.self) { criterion in
                Picker(criterion.rawValue,selection:binding(ArchitectureBoard.key(product.id,criterion))) {
                    Text("Не проверено").tag(0); Text("Да").tag(1); Text("Нет").tag(-1)
                }
            }
            Picker("Зрелость",selection:binding("maturity/" + product.id)) {
                Text("Не проверено").tag(0); Text("Stable").tag(1); Text("Beta").tag(2)
            }
            if let url = ArchitectureBoard.urls[product.id].flatMap({ URL(string:$0) }) { Link("Документация ↗",destination:url) }
            Text("Отметки добавляет владелец после проверки. Они сохраняются на устройстве. Документация сама по себе не подтверждает полную автономность.").font(.caption)
        }
        Section("Возможности · снимок 01.01.27") {
            ForEach(Need.allCases,id:\.self) { key in
                let status = AgentFit.fact(product.id,key,values)
                LabeledContent(key.rawValue,value:status == 1 ? "Да" : status == -1 ? "Нет" : "—")
            }
            if let code = AgentFit.sources[product.id],let url = URL(string:"https://apps.apple.com/app/id"+code) { Link("App Store ↗",destination:url) }
        }
    }
}
