import Foundation

actor GitHubService {
    private let baseURL = "https://api.github.com"
    private let token: String

    private let session: URLSession

    private static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    private lazy var decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // Per-URL ETag + payload cache for conditional GETs. A 304 response reuses the cached
    // payload and does not count against the GitHub rate limit.
    private var responseCache: [String: (etag: String, data: Data)] = [:]

    // `session` is injectable so tests can supply a URLProtocol-backed session; production passes nil.
    init(token: String, session: URLSession? = nil) {
        self.token = token
        self.session = session ?? Self.makeDefaultSession()
    }

    // MARK: - Fetch recently pushed repos

    func fetchRecentRepos(limit: Int = 30) async throws -> [Repository] {
        let url = "\(baseURL)/user/repos?sort=pushed&direction=desc&per_page=\(limit)&type=all"
        let data = try await perform(url: url)
        return try decoder.decode([Repository].self, from: data)
    }

    // MARK: - Fetch workflow runs for a single repo

    func fetchRuns(repo: String, perPage: Int = 5) async throws -> [WorkflowRun] {
        let url = "\(baseURL)/repos/\(repo)/actions/runs?per_page=\(perPage)"
        let data = try await perform(url: url)
        let response = try decoder.decode(WorkflowRunsResponse.self, from: data)
        return response.workflowRuns
    }

    // MARK: - Fetch runs across all recent repos

    struct FetchResult {
        let runs: [WorkflowRun]
        let failedRepos: [String]
        /// Repo fullName -> open issue count (pull requests excluded).
        let openIssuesByRepo: [String: Int]
    }

    func fetchAllRuns(maxRepos: Int = 20, runsPerRepo: Int = 3) async throws -> FetchResult {
        let repos = try await fetchRecentRepos(limit: maxRepos)
        var allRuns: [WorkflowRun] = []
        var failedRepos: [String] = []

        await withTaskGroup(of: (String, Result<[WorkflowRun], Error>).self) { group in
            for repo in repos {
                group.addTask {
                    do {
                        let runs = try await self.fetchRuns(repo: repo.fullName, perPage: runsPerRepo)
                        return (repo.fullName, .success(runs))
                    } catch {
                        return (repo.fullName, .failure(error))
                    }
                }
            }

            for await (repoName, result) in group {
                switch result {
                case .success(let runs):
                    allRuns.append(contentsOf: runs)
                case .failure(let error):
                    // 404 means no Actions enabled — not a real error
                    if let ghError = error as? GitHubError, ghError == .notFound {
                        continue
                    }
                    failedRepos.append(repoName)
                }
            }
        }

        // `open_issues_count` includes PRs. Repos with a non-zero count get an exact count from the
        // issues API (ETag-cached, so unchanged repos cost a 304); on failure keep the inflated number.
        var openIssues: [String: Int] = [:]
        await withTaskGroup(of: (String, Int).self) { group in
            for repo in repos {
                let reported = repo.openIssuesCount ?? 0
                group.addTask {
                    guard reported > 0,
                          let exact = try? await self.fetchOpenIssueCount(repo: repo.fullName) else {
                        return (repo.fullName, reported)
                    }
                    return (repo.fullName, exact)
                }
            }
            for await (name, count) in group where openIssues[name] == nil {
                openIssues[name] = count
            }
        }

        return FetchResult(
            runs: allRuns.sorted { $0.updatedAt > $1.updatedAt },
            failedRepos: failedRepos,
            openIssuesByRepo: openIssues
        )
    }

    // MARK: - Open issues (without PRs)

    private struct IssueItem: Decodable {
        let pullRequest: PullRequestMarker?
        struct PullRequestMarker: Decodable {}
        enum CodingKeys: String, CodingKey { case pullRequest = "pull_request" }
    }

    /// Counts open issues on the first page (100 items); the issues endpoint also lists PRs, which carry a `pull_request` key.
    func fetchOpenIssueCount(repo: String) async throws -> Int {
        let url = "\(baseURL)/repos/\(repo)/issues?state=open&per_page=100"
        let data = try await perform(url: url)
        return try decoder.decode([IssueItem].self, from: data).filter { $0.pullRequest == nil }.count
    }

    // MARK: - Re-run workflow

    func rerunWorkflow(owner: String, repo: String, runId: Int) async throws {
        let encodedOwner = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? owner
        let encodedRepo = repo.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repo
        let url = "\(baseURL)/repos/\(encodedOwner)/\(encodedRepo)/actions/runs/\(runId)/rerun"
        _ = try await perform(url: url, method: "POST")
    }

    // MARK: - Validate token

    func validateToken() async throws -> String {
        let url = "\(baseURL)/user"
        let data = try await perform(url: url)

        struct User: Codable { let login: String }
        let user = try decoder.decode(User.self, from: data)
        return user.login
    }

    // MARK: - HTTP

    private func perform(url urlString: String, method: String = "GET") async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw GitHubError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        // Only GETs are idempotent and worth caching; send the stored ETag as a conditional request.
        let isCacheable = method == "GET"
        if isCacheable, let cached = responseCache[urlString] {
            request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response) = try await session.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw GitHubError.invalidResponse
        }

        switch http.statusCode {
        case 304:
            // Not Modified — reuse the cached payload. (Falls back to a fresh fetch next poll if absent.)
            guard let cached = responseCache[urlString] else {
                throw GitHubError.invalidResponse
            }
            return cached.data
        case 200...299:
            if isCacheable, let etag = http.value(forHTTPHeaderField: "Etag") {
                responseCache[urlString] = (etag, data)
            }
            return data
        case 401:
            throw GitHubError.unauthorized
        case 403 where Self.isRateLimit(http, body: data), 429:
            throw GitHubError.rateLimited(until: Self.rateLimitReset(http))
        case 403:
            throw GitHubError.forbidden
        case 404:
            throw GitHubError.notFound
        default:
            throw GitHubError.httpError(http.statusCode)
        }
    }

    // `retry-after` is in seconds; `x-ratelimit-reset` is an epoch and only counts when the quota is used up.
    private static func rateLimitReset(_ response: HTTPURLResponse) -> Date? {
        if let seconds = response.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init) {
            return Date(timeIntervalSinceNow: seconds)
        }
        guard response.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0" else { return nil }
        return response.value(forHTTPHeaderField: "x-ratelimit-reset")
            .flatMap(TimeInterval.init)
            .map(Date.init(timeIntervalSince1970:))
    }

    // GitHub answers 403 both for missing permissions and for primary or secondary rate limits.
    private static func isRateLimit(_ response: HTTPURLResponse, body: Data) -> Bool {
        response.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0"
            || response.value(forHTTPHeaderField: "retry-after") != nil
            || String(decoding: body, as: UTF8.self).localizedCaseInsensitiveContains("rate limit")
    }
}

enum GitHubError: LocalizedError, Equatable {
    case invalidURL
    case invalidResponse
    case unauthorized
    /// `until` is when GitHub says the limit resets, if the response told us.
    case rateLimited(until: Date? = nil)
    case forbidden
    case notFound
    case httpError(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid URL"
        case .invalidResponse: return "Invalid response"
        case .unauthorized: return "Invalid or expired token"
        case .rateLimited: return "GitHub API rate limit exceeded"
        case .forbidden: return "Permission denied: check the token's permissions"
        case .notFound: return "Resource not found"
        case .httpError(let code): return "HTTP error: \(code)"
        }
    }
}
