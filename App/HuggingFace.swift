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
    var entry: HFEntry { HFEntry(type: "model", repo: id) }
    var summary: String {
        [pipeline_tag, likes.map { "♥ " + String($0) }].compactMap { $0 }.joined(separator: " · ")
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
