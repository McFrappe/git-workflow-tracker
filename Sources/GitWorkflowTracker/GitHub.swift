import Foundation
import Security

// MARK: Models (field names match the GitHub REST API)

struct Owner: Codable, Hashable {
    let login: String
    let avatar_url: URL?
}

struct Repo: Codable, Identifiable, Hashable {
    let id: Int
    let full_name: String
    let owner: Owner?
}

struct Actor: Codable {
    let login: String
}

struct Run: Codable, Identifiable {
    let id: Int
    let name: String?
    let display_title: String?
    let head_branch: String?
    let status: String?
    let conclusion: String?
    let html_url: URL
    let created_at: Date
    let updated_at: Date
    let run_started_at: Date?
    let actor: Actor?
    let repository: Repo

    var isDone: Bool { status == "completed" }
}

struct RunsResponse: Codable {
    let workflow_runs: [Run]
}

struct Step: Codable, Identifiable {
    let number: Int
    let name: String
    let status: String?
    let conclusion: String?
    let started_at: Date?
    let completed_at: Date?
    var id: Int { number }
}

struct Job: Codable, Identifiable {
    let id: Int
    let name: String
    let status: String?
    let conclusion: String?
    let started_at: Date?
    let completed_at: Date?
    let steps: [Step]?
}

struct JobsResponse: Codable {
    let jobs: [Job]
}

/// Runs that finished since the previous poll. `old == nil` is the first poll
/// of a repo: that is the baseline, so nothing notifies.
func newlyCompleted(old: [Run]?, new: [Run]) -> [Run] {
    guard let old else { return [] }
    let wasDone = Dictionary(old.map { ($0.id, $0.isDone) }, uniquingKeysWith: { a, _ in a })
    return new.filter { $0.isDone && wasDone[$0.id] != true }
}

// MARK: Client

enum GHError: LocalizedError {
    case unauthorized
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "GitHub rejected the token."
        case .http(let code, let message): return "GitHub \(code): \(message)"
        }
    }
}

/// Error text for the interface: what went wrong, in plain words.
func friendly(_ error: Error) -> String {
    if error is URLError { return "Can't reach GitHub. Check the connection." }
    if let gh = error as? GHError, case .http(404, _) = gh { return "Not found, or the token can't access it." }
    return error.localizedDescription
}

/// "failed", "succeeded"… for a run's `conclusion`, to follow the workflow name.
func outcome(_ conclusion: String?) -> String {
    switch conclusion {
    case "success": return "succeeded"
    case "failure": return "failed"
    case "cancelled": return "was cancelled"
    case "timed_out": return "timed out"
    case "skipped": return "was skipped"
    case "startup_failure": return "failed to start"
    case "action_required": return "needs action"
    default: return "finished"
    }
}

// GitHub sends dates both with and without fractional seconds.
let ghDecoder: JSONDecoder = {
    let plain = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { d in
        let s = try d.singleValueContainer().decode(String.self)
        if let date = plain.date(from: s) ?? fractional.date(from: s) { return date }
        throw DecodingError.dataCorrupted(.init(codingPath: d.codingPath, debugDescription: "Bad date \(s)"))
    }
    return decoder
}()

@MainActor
final class GitHub {
    private let token: String
    private let session: URLSession
    // ETag cache: a 304 doesn't count against the rate limit.
    private var cache: [URL: (etag: String, data: Data)] = [:]

    init(token: String) {
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
    }

    func get<T: Decodable>(_ path: String) async throws -> T {
        let url = URL(string: "https://api.github.com" + path)!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let cached = cache[url] {
            request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200:
            if let etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") {
                cache[url] = (etag, data)
            }
            return try ghDecoder.decode(T.self, from: data)
        case 304:
            guard let cached = cache[url] else { throw GHError.http(304, "No cached copy") }
            return try ghDecoder.decode(T.self, from: cached.data)
        case 401:
            throw GHError.unauthorized
        default:
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["message"] ?? "Request failed"
            throw GHError.http(status, message)
        }
    }
}

// MARK: Keychain

enum Keychain {
    /// The single token saved before the app supported several accounts.
    static let legacyAccount = "github-token"

    /// One keychain item per account, keyed by GitHub login.
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "git-workflow-tracker",
         kSecAttrAccount as String: account]
    }

    static func load(account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String, account: String) {
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData as String] = Data(token.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}

// MARK: Self-check (`GitWorkflowTracker --self-check`, run by build.sh)

func selfCheck() {
    func run(_ id: Int, _ status: String) -> Run {
        let json = """
        {"id":\(id),"name":"CI","display_title":"t","head_branch":"main","status":"\(status)",
         "conclusion":null,"html_url":"https://github.com/o/r/actions/runs/\(id)",
         "created_at":"2026-01-01T10:00:00Z","updated_at":"2026-01-01T10:00:00.000+01:00",
         "run_started_at":null,"actor":{"login":"me"},"repository":{"id":1,"full_name":"o/r"}}
        """
        return try! ghDecoder.decode(Run.self, from: Data(json.utf8))
    }
    func ids(_ old: [Run]?, _ new: [Run]) -> [Int] { newlyCompleted(old: old, new: new).map(\.id) }

    precondition(ids(nil, [run(1, "completed")]) == [], "first poll is a baseline")
    precondition(ids([run(1, "in_progress")], [run(1, "completed")]) == [1], "finished since last poll")
    precondition(ids([run(1, "completed")], [run(1, "completed")]) == [], "already finished")
    precondition(ids([run(1, "in_progress")], [run(1, "in_progress")]) == [], "still running")
    precondition(ids([], [run(2, "completed")]) == [2], "started and finished between polls")
    print("self-check ok")
}
