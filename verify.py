import json, pathlib, math
rows=json.loads(pathlib.Path("App/catalog.json").read_text())
index={(r['kind'],r['name']):r['v'] for r in rows}
assert len(rows)==len(index)
for (kind,name),v in index.items():
    assert len(v)==[3,5,2,3][kind] and all(math.isfinite(x) and x>=0 for x in v)
assert index[0,'Muse']==[28.9,26.6,34.9]
assert index[0,'Hermes'][0]==19.7 and index[1,'Hermes'][0]==49.4
assert all((0,n) not in index and (3,n) in index for n in ('Mem0','MIRIX','Supermemory'))
assert (0,'DeepSeek Harness') not in index
print('Catalog OK', [sum(k==j for k,n in index) for j in range(4)])

# Source-level acceptance gates; runtime behavior is tested by Tests/main.swift on macOS.
source = pathlib.Path("App/Radar.swift").read_text()
core = pathlib.Path("App/RadarCore.swift").read_text()
hf = pathlib.Path("App/HuggingFace.swift").read_text()
assert 'case agents = "Agents", models = "Models", localAI = "LocalAI"' in source
assert 'var coding = false' in core and 'var personal = true' in core
assert 'let key = Product.key(row.name, kind)' in core and 'p.evals.append' in core
assert 'AddProductView' in source and '.searchable(text: $search' in source
assert 'URLRequest(url: url' in hf and '"/api/" + path' in hf
assert 'value: username' in hf and 'collections/" + preview.slug' in hf
assert 'value(forHTTPHeaderField: "Link")' in hf
assert 'options: .atomic' in core and 'DiskStore.save(result, Self.cacheKey)' in source
assert 'case .rateLimit' in source and '6 * 3600' in source
assert 'Authorization' not in hf and 'POST' not in hf
assert 'Link("Источник Eval ↗", destination: result.benchmark.url)' in source
print("A4.3 source gates OK")

# Visual regression gates: branded header, a single compact benchmark control and real icon assets.
assert 'Text("Radar")' in source and 'CFBundleShortVersionString' in source
rating = source[source.index('private func rating('):source.index('private func row(')]
assert 'Toggle(' not in rating and 'Menu {' in rating and 'ScrollView {' in rating
assert 'private var hfLibrary' in source and 'private var favorites' in source
icon=pathlib.Path('App/Assets.xcassets/AppIcon.appiconset')
for filename in ('Icon120.png','Icon180.png','Icon1024.png'):
    assert (icon/filename).read_bytes()[:8] == b'\x89PNG\r\n\x1a\n'
print('A4.3.1 visual resource gates OK')
assert 'radarIcon(product.name' in source and 'Text(String(product.name.prefix' not in source
assert 'Picker("Критерий"' in source and 'Настройки рейтинга' in source
assert all(token in source for token in ["Models","Datasets","Watchlist","Hot","Size","Fit","localSaved","localModels","HFMatches","effectiveQuery","Поиск агента","Поиск модели","Поиск Hugging Face","analysisSubtitle(p)","Cost/Task ↓","pinAction(product)"])
assert 'trendingScore' in hf and 'hf-hot.v1.json' in source
for mark in pathlib.Path('App/Assets.xcassets').glob('brand-*.imageset/mark.png'):
    data=mark.read_bytes()
    assert data[:8]==b'\x89PNG\r\n\x1a\n' and data[25]==6
assert len(list(pathlib.Path('App/Assets.xcassets').glob('brand-*.imageset/mark.png'))) == 15
print('A4.3.2 layout and transparent brand asset gates OK')
import re
marks=pathlib.Path('App/BrandMark.swift').read_text()
names={r['name'].lower() for r in rows}|{'openbot','openhuman'}
mapped=re.findall(r'^        "([^"]+)": ',marks,re.M)
assert set(mapped)==names|{'hugging face'} and len(set(mapped))==len(mapped)
for asset in re.findall(r'^        "[^"]+": "([^"]+)",',marks,re.M):
    assert pathlib.Path('App/Assets.xcassets/brand-'+asset+'.imageset/mark.png').is_file()
assert '.id(benchmark.rawValue + String(metric))' in source and '@AppStorage("personalMetric.v1")' in source
print('All',len(names),'catalog items mapped')

assert '.safeAreaInset(edge: .bottom' not in source
assert 'min(14, area.safeAreaInsets.bottom)' in source
assert 'prefs.removeLegacySeed()' in source

# A4.8 reference layout: conditional architecture, concise leaderboard, catalogue access.
assert 'MARKETING_VERSION: 4.8.3\n' in pathlib.Path('project.yml').read_text()
assert 'ranked.prefix(7)' in rating and 'sheet = .leaderboard' in rating
assert rating.index('agentSection("Architecture"') < rating.index('agentSection("Favorites"') < rating.index('agentSection("Leaderboard"') < rating.index('agentSection("Discovery"')
assert 'if !items.isEmpty' in rating and 'ArchitectureBoard.full' in rating
print('A4.8 reference layout gates OK')

assert "modelSort = ModelSort.quality" in source and "case .value:" not in source and "newQuery.persist()" in source
