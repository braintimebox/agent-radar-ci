import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct HFEntry: Codable, Identifiable, Hashable {
    let type: String
    let repo: String
    var id: String { "hf/" + type + "/" + repo }
    var url: URL? {
        let prefix: String
        switch type {
        case "model": prefix = ""
        case "space": prefix = "/spaces"
        case "dataset": prefix = "/datasets"
        case "collection": prefix = "/collections"
        case "paper": prefix = "/papers"
        case "bucket": prefix = "/buckets"
        default: return nil
        }
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = "huggingface.co"; parts.path = prefix + "/" + repo
        return parts.url
    }
}
struct HFCollection: Codable, Identifiable {
    let slug: String
    let title: String
    let items: [Item]
    var id: String { slug }
    var uniqueEntries: [HFEntry] {
        var seen = Set<String>()
        return items.map(\.entry).filter { seen.insert($0.id).inserted }
    }
    struct Item: Codable, Identifiable {
        let id: String
        let type: String
        var entry: HFEntry { HFEntry(type: type, repo: id) }
    }
}
struct HFLike: Decodable {
    let repo: Repo
    struct Repo: Decodable { let name: String; let type: String }
}
struct HFMetadata: Codable {
    let id: String?
    let sha: String?
    let lastModified: String?
    let likes: Int?
    let downloads: Int?
    let pipeline_tag: String?
    let tags: [String]?
}
struct HFTrendingModel: Codable, Identifiable {
    let id: String
    let likes: Int?
    let downloads: Int?
    let pipeline_tag: String?
    struct Counts: Codable { let total: Int? }
    var safetensors: Counts? = nil
    var trendingScore: Double? = nil
    var tags: [String]? = nil
    var library_name: String? = nil
    var createdAt: String? = nil
    static func mergeHot(_ input: [HFTrendingModel]) -> [HFTrendingModel] {
        var seen = Set<String>()
        return input.sorted { ($0.trendingScore ?? -1) > ($1.trendingScore ?? -1) }.filter { seen.insert($0.id).inserted }
    }
    var sizeLabel: String? {
        guard let n = safetensors?.total, n > 0 else { return nil }
        let unit = n >= 1_000_000_000 ? 1_000_000_000.0 : 1_000_000.0
        return (Double(n) / unit).formatted(.number.precision(.fractionLength(0...2))) + (unit > 1_000_000 ? "B" : "M")
    }
    var entry: HFEntry { HFEntry(type: "model", repo: id) }
    var summary: String {
        [sizeLabel, pipeline_tag, likes.map { "♥ " + String($0) }].compactMap { $0 }.joined(separator: " · ")
    }
}
struct HFHotSnapshot: Codable {
    let fetchedAt: Date
    let models: [HFTrendingModel]
}
struct HFSnapshot: Codable {
    let username: String
    let fetchedAt: Date
    let likes: [HFEntry]
    let collections: [HFCollection]
    var entries: [HFEntry] {
        var seen = Set<String>()
        return (likes + collections.flatMap { $0.items.map(\.entry) }).filter { seen.insert($0.id).inserted }
    }
}
enum HFError: LocalizedError {
    case invalidUsername, invalidURL, invalidResponse, http(Int), rateLimit(Int?), paginationLimit
    var errorDescription: String? {
        switch self {
        case .invalidUsername: return "Неверное имя пользователя Hugging Face."
        case .invalidURL: return "Неподдерживаемый URL Hugging Face."
        case .invalidResponse: return "Некорректный ответ Hugging Face."
        case .http(let code): return "Hugging Face HTTP \(code). Последний кеш сохранён."
        case .rateLimit(let seconds): return "Лимит Hugging Face (429)." + (seconds.map { " Повтори через \($0) сек." } ?? " Повтори позднее.")
        case .paginationLimit: return "Слишком много страниц. Неполные данные не сохранены."
        }
    }
}
struct HFClient {
    let session: URLSession
    init(session: URLSession = .shared) { self.session = session }
    static func validUsername(_ raw: String) -> Bool {
        !raw.isEmpty && raw.count <= 100 && raw.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_").contains($0) }
    }
    static func allowed(_ url: URL) -> Bool { url.scheme == "https" && url.host == "huggingface.co" && url.path.hasPrefix("/api/") }
    static func nextURL(_ header: String?, relativeTo url: URL) -> URL? {
        guard let header else { return nil }
        for part in header.components(separatedBy: ",") where part.contains("rel=\"next\"") || part.contains("rel=next") {
            guard let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">"), start < end else { continue }
            return URL(string: String(part[part.index(after: start)..<end]), relativeTo: url)?.absoluteURL
        }
        return nil
    }
    func endpoint(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"; components.host = "huggingface.co"; components.path = "/api/" + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw HFError.invalidURL }
        return url
    }
    func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        guard Self.allowed(url) else { throw HFError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HFError.invalidResponse }
        if http.statusCode == 429 { throw HFError.rateLimit(http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)) }
        guard (200..<300).contains(http.statusCode) else { throw HFError.http(http.statusCode) }
        return (data, http)
    }
    func pages<T: Decodable>(_ first: URL, as: T.Type) async throws -> [T] {
        var output: [T] = [], next: URL? = first, seen = Set<URL>()
        while let url = next {
            guard seen.count < 100, seen.insert(url).inserted else { throw HFError.paginationLimit }
            let (data, response) = try await fetch(url)
            output += try JSONDecoder().decode([T].self, from: data)
            next = Self.nextURL(response.value(forHTTPHeaderField: "Link"), relativeTo: url)
        }
        return output
    }
    func sync(username: String) async throws -> HFSnapshot {
        guard Self.validUsername(username) else { throw HFError.invalidUsername }
        let likes = try await pages(endpoint("users/\(username)/likes", query: [.init(name: "limit", value: "100")]), as: HFLike.self)
        let previews = try await pages(endpoint("collections", query: [.init(name: "owner", value: username), .init(name: "limit", value: "100")]), as: HFCollection.self)
        var collections: [HFCollection] = []
        for preview in previews {
            let (data, _) = try await fetch(endpoint("collections/" + preview.slug))
            collections.append(try JSONDecoder().decode(HFCollection.self, from: data))
        }
        var seen = Set<String>()
        let entries = likes.map { HFEntry(type: $0.repo.type, repo: $0.repo.name) }.filter { seen.insert($0.id).inserted }
        return HFSnapshot(username: username, fetchedAt: Date(), likes: entries, collections: collections)
    }
    func trendingModels() async throws -> [HFTrendingModel] {
        let url = try endpoint("models", query: [.init(name: "sort", value: "trendingScore"), .init(name: "direction", value: "-1"), .init(name: "limit", value: "10")])
        let (data, _) = try await fetch(url)
        return try JSONDecoder().decode([HFTrendingModel].self, from: data)
    }
    func metadata(_ entry: HFEntry) async throws -> HFMetadata {
        let type: String
        switch entry.type {
        case "model": type = "models"
        case "space": type = "spaces"
        case "dataset": type = "datasets"
        default: throw HFError.invalidURL
        }
        let (data, _) = try await fetch(endpoint(type + "/" + entry.repo))
        return try JSONDecoder().decode(HFMetadata.self, from: data)
    }
}

enum HFUse: String, CaseIterable, Codable {
    case any = "Назначение", text = "Текст", vision = "Зрение и текст", image = "Генерация изображений", edit = "Обработка изображений", video = "Видео", speech = "Распознавание речи", voice = "Синтез речи", audio = "Генерация аудио", embedding = "Эмбеддинги", similarity = "Сходство текстов", translation = "Перевод", classify = "Классификация текста", detection = "Поиск объектов"
    var tag: String? {
        switch self {
        case .any: return nil
        case .text: return "text-generation"
        case .vision: return "image-text-to-text"
        case .image: return "text-to-image"
        case .edit: return "image-to-image"
        case .video: return "text-to-video"
        case .speech: return "automatic-speech-recognition"
        case .voice: return "text-to-speech"
        case .audio: return "text-to-audio"
        case .embedding: return "feature-extraction"
        case .similarity: return "sentence-similarity"
        case .translation: return "translation"
        case .classify: return "text-classification"
        case .detection: return "object-detection"
        }
    }
}
struct HFScale: Hashable, Codable {
    static let stops = ["0","100M","250M","500M","750M","1B","1500M","2B","3B","4B","5B","6B","7B","8B","9B","10B","12B","14B","16B","20B","24B","27B","32B","40B","48B","64B","70B","100B","120B","200B","400B","700B","1000B","∞"]
    static let last = stops.count - 1
    var low = 0
    var high = last
    static let any = HFScale()
    static let tiny = HFScale(high: 5)
    static let medium = HFScale(low: 8, high: 13)
    var label: String {
        if self == .any { return "Размер" }
        if low == 0 { return "До " + Self.stops[high] }
        if high == Self.last { return "От " + Self.stops[low] }
        return Self.stops[low] + "–" + Self.stops[high]
    }
    var bounds: String? {
        var parts = [String]()
        if low > 0 { parts.append("min:" + Self.stops[low]) }
        if high < Self.last { parts.append("max:" + Self.stops[high]) }
        return parts.isEmpty ? nil : parts.joined(separator: ",")
    }
    mutating func move(lower: Bool, to point: Int) {
        if lower { low = min(high-1, max(0,point)) }
        else { high = max(low+1, min(Self.last,point)) }
    }
}
struct HFQuery: Hashable, Codable {
    static let custom = "Custom Profile"
    var profileName = ""
    var displayName:String {
        let cleaned = profileName.trimmingCharacters(in:.whitespacesAndNewlines)
        return hardware == Self.custom && !cleaned.isEmpty ? cleaned : hardware
    }
    static func restore(_ key:String = "local.active58", defaults:UserDefaults = .standard) -> HFQuery {
        guard let data = defaults.data(forKey:key), let q = try? JSONDecoder().decode(Self.self,from:data) else { return HFQuery(scale:HFScale(high:13)) }
        return q
    }
    func persist(defaults:UserDefaults = .standard) {
        var q = self
        q.name = ""
        q.reserve = min(max(0,q.reserve),q.ram-1)
        guard let data = try? JSONEncoder().encode(q) else { return }
        defaults.set(data,forKey:"local.active58")
        if hardware == Self.custom { defaults.set(data,forKey:"local.custom58") }
    }
    var format = "All"
    var runtime = "All"
    var quant = "Q4"
    var ram = 8
    var reserve = 3
    var fit = false
    var hardware = "Custom Profile"
    var sort = "trendingScore"
    var toolCalling = false
    var reasoning = false
    var context = 8
    var tags: [String] {
        var result: [String] = []
        if format != "All" { result.append(format.lowercased()) }
        if runtime == "MLX" && !result.contains("mlx") { result.append("mlx") }
        if runtime == "ONNX" && !result.contains("onnx") { result.append("onnx") }
        if ["Ollama","llama.cpp","LM Studio"].contains(runtime) && !result.contains("gguf") { result.append("gguf") }
        if toolCalling { result.append("tool-use") }
        if reasoning { result.append("reasoning") }
        return result
    }
    func estimate(_ m:HFTrendingModel) -> Double? {
        guard let n = m.safetensors?.total, n > 0 else { return nil }
        let bitMap: [String:Double] = ["Q2":2,"Q3":3,"Q4":4,"Q5":5,"Q6":6,"Q8":8,"FP16":16]
        let bits: Double = bitMap[quant] ?? 4.0
        // Weight estimate + runtime overhead + illustrative KV reserve. Real KV cache is architecture dependent.
        let isLanguageModel = m.pipeline_tag == "text-generation" || m.pipeline_tag == "image-text-to-text"
        let kvReserve: Double = isLanguageModel ? Double(context) * 0.06 : 0.0
        let bytesPerParameter: Double = bits / 8.0
        let weightsGB: Double = Double(n) / 1_000_000_000.0 * bytesPerParameter
        let runtimeGB: Double = weightsGB * 1.15 + 0.8
        return runtimeGB + kvReserve
    }
    func includes(_ m:HFTrendingModel) -> Bool {
        guard fit else { return true }
        guard let memory = estimate(m) else { return false }
        let available: Double = Double(max(0,ram-reserve))
        return memory <= available
    }
    func ordered(_ models:[HFTrendingModel]) -> [HFTrendingModel] {
        var seen = Set<String>()
        return models.filter { seen.insert($0.id).inserted }.sorted {
            if sort == "downloads" { return ($0.downloads ?? -1) > ($1.downloads ?? -1) }
            if sort == "createdAt" { return ($0.createdAt ?? "") > ($1.createdAt ?? "") }
            return ($0.trendingScore ?? -1) > ($1.trendingScore ?? -1)
        }
    }

    var name = ""
    var tasks: Set<HFUse> = []
    var scale = HFScale.any
    var taskLabel: String {
        if tasks.count > 1 { return "Задачи (" + String(tasks.count) + ")" }
        return tasks.first?.rawValue ?? "Назначение"
    }
    func urls() throws -> [URL] {
        let options = tasks.isEmpty ? [HFUse.any] : HFUse.allCases.filter { tasks.contains($0) }
        return try options.map { try url(use: $0) }
    }
    var term: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var active: Bool { !term.isEmpty || !tasks.isEmpty || scale != .any || !tags.isEmpty || fit || sort != "trendingScore" }
    func url(use: HFUse = .any) throws -> URL {
        var items = [URLQueryItem(name: "limit", value: "30")]
        if !term.isEmpty { items.append(.init(name: "search", value: term)) }
        items.append(.init(name: "sort", value: sort))
        items.append(.init(name: "direction", value: "-1"))
        if let tag = use.tag { items.append(.init(name: "pipeline_tag", value: tag)) }
        if let range = scale.bounds { items.append(.init(name: "num_parameters", value: range)) }
        for tag in tags { items.append(.init(name: "filter", value:tag)) }
        for field in ["pipeline_tag", "safetensors", "likes", "trendingScore", "downloads", "createdAt", "tags", "library_name"] {
            items.append(.init(name: "expand", value: field))
        }
        var c = URLComponents(url: try HFClient().endpoint("models", query: items), resolvingAgainstBaseURL: false)!
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = c.url else { throw HFError.invalidURL }
        return url
    }
}
