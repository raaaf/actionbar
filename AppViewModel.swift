import Foundation
import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
    // MARK: - Published state

    @Published var runs: [WorkflowRun] = []
    @Published var isLoading = false
    @Published var error: String?
    @Published var username: String?
    @Published var lastRefresh: Date?
    @Published var isAuthenticated = false
    @Published var isConnecting = false
    @Published var runsByRepo: [(repoName: String, runs: [WorkflowRun])] = []
    @Published var loadingFrame: Int = 0
    @Published var failedRepos: [String] = []
    @Published var isRerunning: Set<Int> = []
    @Published var openIssuesByRepo: [String: Int] = [:]

    // MARK: - Settings

    @AppStorage("pollingInterval") var pollingInterval: Double = 30
    @AppStorage("maxRepos") var maxRepos: Int = 20
    @AppStorage("runsPerRepo") var runsPerRepo: Int = 3
    @AppStorage("notificationsEnabled") var notificationsEnabled: Bool = true

    // MARK: - Private

    // private(set): only this class mutates it (via authenticate/loadToken); tests inject through init.
    private(set) var service: GitHubService?
    private var pollTimer: Timer?
    private var loadingTimer: Timer?
    private var refreshingService: GitHubService? // the service whose refresh is in flight
    private var refreshQueued = false
    /// Repos that could not be fetched -> the last refresh that still saw them (their notification cutoff).
    private var failingSince: [String: Date] = [:]
    var completedRunIDs: Set<Int> = [] // Track runs we've already notified about

    // Injectable so tests can observe notification decisions without touching UNUserNotificationCenter.
    var onNotifyRunCompleted: (WorkflowRun) -> Void = { NotificationManager.shared.notifyRunCompleted($0) }

    static let loadingFrames = [
        "circle.dashed",
        "circle.dotted.and.circle",
        "circle.dotted.circle",
    ]

    static func nextLoadingFrame(_ current: Int) -> Int {
        (current + 1) % loadingFrames.count
    }

    // MARK: - Computed

    var failureCount: Int {
        runs.count { $0.status == .completed && $0.conclusion == .failure }
    }

    var menuBarIcon: String {
        if !isAuthenticated { return "gearshape" }
        if isLoading {
            return Self.loadingFrames[loadingFrame % Self.loadingFrames.count]
        }

        guard let latest = runs.first else { return "checkmark.circle.fill" }
        return latest.sfSymbol
    }

    /// Text shown next to the menu-bar icon: the failure count, or empty when nothing failed.
    var menuBarBadgeText: String {
        failureCount > 0 ? "\(failureCount)" : ""
    }

    var menuBarAccessibilityLabel: String {
        failureCount > 0 ? "ActionBar, \(failureCount) failed workflow runs" : "ActionBar"
    }

    /// Which top-level section MenuBarView renders. Precedence: auth gate, then loading-while-empty,
    /// then empty, then the runs list.
    enum MenuContent: Equatable {
        case unauthenticated, connecting, loading, empty, runs
    }

    var menuContent: MenuContent {
        if !isAuthenticated { return isConnecting ? .connecting : .unauthenticated }
        if runs.isEmpty && isLoading { return .loading }
        if runs.isEmpty { return .empty }
        return .runs
    }

    // MARK: - Init

    // `bootstrap: false` skips the notification prompt and Keychain read so tests stay isolated;
    // `service` lets tests inject a stub-backed GitHubService without the Keychain-writing auth path.
    init(bootstrap: Bool = true, service: GitHubService? = nil) {
        self.service = service
        guard bootstrap else { return }
        NotificationManager.shared.requestPermission()
        loadToken()
    }

    // MARK: - Authentication

    func loadToken() {
        guard let token = KeychainHelper.load(), !token.isEmpty else {
            isAuthenticated = false
            return
        }
        setupService(token: token)
    }

    func authenticate(token: String) async {
        let service = GitHubService(token: token)
        do {
            let login = try await service.validateToken()
            try KeychainHelper.save(token: token)
            activateService(service, username: login)
            await refresh()
        } catch {
            self.error = error.localizedDescription
            self.isAuthenticated = false
        }
    }

    func signOut() {
        KeychainHelper.delete()
        service = nil
        username = nil
        isAuthenticated = false
        isConnecting = false
        failingSince = [:]
        runs = []
        openIssuesByRepo = [:]
        updateRunsByRepo()
        completedRunIDs = []
        stopPolling()
    }

    // MARK: - Refresh

    /// `queueIfBusy`: the caller needs data newer than a refresh already in flight can deliver.
    func refresh(queueIfBusy: Bool = false) async {
        // One refresh per service at a time, so an older snapshot never overwrites a newer one.
        guard let service = service else { return }
        guard refreshingService !== service else {
            if queueIfBusy { refreshQueued = true }
            return
        }
        refreshingService = service

        isLoading = true
        startLoadingAnimation()

        repeat {
            refreshQueued = false
            await load(from: service)
        } while refreshQueued && self.service === service

        finishRefresh(of: service)
    }

    private func load(from service: GitHubService) async {
        error = nil

        do {
            let result = try await service.fetchAllRuns(
                maxRepos: maxRepos,
                runsPerRepo: runsPerRepo
            )
            // Signed out or re-authenticated meanwhile: the result belongs to the old account.
            guard self.service === service else { return }

            // Detect newly completed runs for notifications
            if notificationsEnabled {
                checkForCompletedRuns(newRuns: result.runs)
            }

            // Before `lastRefresh` moves on: it is still the last time a newly failing repo was seen.
            failingSince = Dictionary(
                result.failedRepos.map { ($0, failingSince[$0] ?? lastRefresh ?? .now) },
                uniquingKeysWith: { first, _ in first })
            runs = result.runs
            failedRepos = result.failedRepos
            openIssuesByRepo = result.openIssuesByRepo
            updateRunsByRepo()
            lastRefresh = .now
        } catch {
            if self.service === service { self.error = error.localizedDescription }
        }
    }

    private func finishRefresh(of service: GitHubService) {
        // A newer account's refresh may have taken over; it then owns the loading state.
        guard refreshingService === service else { return }
        refreshingService = nil
        isLoading = false
        stopLoadingAnimation()
    }

    // MARK: - Re-run

    func rerunWorkflow(_ run: WorkflowRun) async {
        guard let service = service else { return }

        let owner = run.repoOwner
        let repo = run.repoName
        guard !owner.isEmpty, !repo.isEmpty else { return }

        isRerunning.insert(run.id)
        do {
            try await service.rerunWorkflow(owner: owner, repo: repo, runId: run.id)
            // Brief delay so GitHub can register the new run
            try? await Task.sleep(for: .seconds(2))
            await refresh(queueIfBusy: true)
        } catch {
            self.error = "Re-run failed: \(error.localizedDescription)"
        }
        isRerunning.remove(run.id)
    }

    // MARK: - Polling

    // Never poll faster than 15s, regardless of the configured value.
    static func effectivePollingInterval(_ configured: Double) -> Double {
        max(15.0, configured)
    }

    func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(
            withTimeInterval: Self.effectivePollingInterval(pollingInterval),
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - Notifications

    func checkForCompletedRuns(newRuns: [WorkflowRun]) {
        // Look up the runs we currently hold so the membership checks below are O(1) instead of O(n) per run.
        let previousByID = Dictionary(runs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        for run in newRuns {
            let previous = previousByID[run.id]
            let isNewAttempt = previous != nil && previous?.runAttempt != run.runAttempt

            // A re-run keeps the run id, so forget it once it runs again or has a new attempt.
            if run.status != .completed || isNewAttempt { completedRunIDs.remove(run.id) }

            // On first load, don't spam notifications — just record existing completed runs.
            guard run.status == .completed, completedRunIDs.insert(run.id).inserted, !runs.isEmpty else { continue }

            if let previous {
                if previous.status != .completed || isNewAttempt { onNotifyRunCompleted(run) }
            } else {
                // Unseen runs older than the last look at their repo only entered the fetch window (more
                // repos or runs per repo, or a repo that recovered). The margin covers fetch time and clock skew.
                let since = failingSince[run.repoFullName] ?? lastRefresh
                if since.map({ run.updatedAt >= $0.addingTimeInterval(-60) }) ?? true { onNotifyRunCompleted(run) }
            }
        }

        // Prevent unbounded growth: once the set exceeds 500 IDs, keep the 300 most recent.
        // GitHub run IDs increase over time, so the highest IDs are the newest runs.
        if completedRunIDs.count > 500 {
            let sortedIDs = completedRunIDs.sorted()
            completedRunIDs = Set(sortedIDs.suffix(300))
        }
    }

    // MARK: - Private

    private func startLoadingAnimation() {
        loadingFrame = 0
        loadingTimer?.invalidate()
        loadingTimer = Timer.scheduledTimer(
            withTimeInterval: 0.6,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loadingFrame = Self.nextLoadingFrame(self.loadingFrame)
            }
        }
    }

    private func stopLoadingAnimation() {
        loadingTimer?.invalidate()
        loadingTimer = nil
        loadingFrame = 0
    }

    private func setupService(token: String) {
        let service = GitHubService(token: token)
        self.service = service

        Task { await connect(service) }
    }

    /// Wait before the next launch validation: `base` doubling up to 15 min, at least until a known
    /// rate-limit reset; nil when retrying cannot help.
    static func retryDelay(after error: Error, attempt: Int, base: Duration, now: Date = .now) -> Duration? {
        let backoff = min(base * (1 << min(attempt, 6)), .seconds(900))
        switch error as? GitHubError {
        case .unauthorized, .forbidden: return nil
        case .rateLimited(let until?): return max(backoff, .seconds(until.timeIntervalSince(now)))
        default: return backoff
        }
    }

    func connect(_ service: GitHubService, retryDelay: Duration = .seconds(15)) async {
        // Retry transient failures (e.g. launch before the network is up) until sign-out or re-auth.
        isConnecting = true
        var attempt = 0
        while self.service === service {
            do {
                let login = try await service.validateToken()
                guard self.service === service else { return }
                activateService(service, username: login)
                await refresh()
                return
            } catch {
                guard self.service === service else { return }
                self.isAuthenticated = false
                self.error = error.localizedDescription
                guard let delay = Self.retryDelay(after: error, attempt: attempt, base: retryDelay) else {
                    isConnecting = false
                    return
                }
                attempt += 1
                try? await Task.sleep(for: delay)
            }
        }
    }

    private func activateService(_ service: GitHubService, username: String) {
        self.service = service
        self.username = username
        self.isAuthenticated = true
        self.isConnecting = false
        self.error = nil
        startPolling()
    }

    func updateRunsByRepo() {
        let grouped = Dictionary(grouping: runs) { $0.repoFullName }
        runsByRepo = grouped
            .map { (repoName: $0.key, runs: $0.value.sorted { $0.updatedAt > $1.updatedAt }) }
            .sorted { a, b in
                let aDate = a.runs.first?.updatedAt ?? .distantPast
                let bDate = b.runs.first?.updatedAt ?? .distantPast
                return aDate > bDate
            }
    }
}
