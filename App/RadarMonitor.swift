import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct RadarRelease: Codable {
    let tag_name: String
    let published_at: String?
    let prerelease: Bool
    let html_url: String?
}
struct RadarCandidate: Codable {
    let full_name: String
    let name: String
    let description: String?
    let html_url: String
    let archived: Bool
}
struct RadarMonitorSnapshot: Codable {
    let date: Date
    let releases: [String:RadarRelease]
    let candidates: [RadarCandidate]
}
enum RadarMonitor {
    static let repos = ["agent/openhuman":"tinyhumansai/openhuman", "agent/hermes":"NousResearch/hermes-agent", "agent/open minis":"OpenMinis/OpenMinis", "agent/ox":"ziyzhu/openox"]
    static func fetch<T:Decodable>(_ path: String, _ type:T.Type) async throws -> T {
        guard let url = URL(string:"https://api.github.com/" + path),url.host == "api.github.com" else { throw URLError(.badURL) }
        var request = URLRequest(url:url,timeoutInterval:12)
        request.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        let (data,response) = try await URLSession.shared.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(type,from:data)
    }
    private struct SearchResult: Decodable { let items:[RadarCandidate] }
    static func refresh(_ old:RadarMonitorSnapshot?) async throws -> RadarMonitorSnapshot {
        var releases = old?.releases ?? [:]
        let candidates = try await fetch("search/repositories?q=topic%3Apersonal-ai+stars%3A%3E100+archived%3Afalse&sort=updated&per_page=10",SearchResult.self)
        for (id,repo) in repos {
            if let release = try? await fetch("repos/" + repo + "/releases/latest",RadarRelease.self) { releases[id] = release }
        }
        return RadarMonitorSnapshot(date:Date(),releases:releases,candidates:candidates.items.filter{ !$0.archived })
    }
}
