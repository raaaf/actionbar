import XCTest
@testable import ActionBar

@MainActor
final class AppViewModelRefreshTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeVM() -> AppViewModel {
        AppViewModel(bootstrap: false, service: GitHubService(token: "tok", session: MockURLProtocol.makeSession()))
    }

    // row: vm-refresh-pipeline
    func testRefreshPopulatesStateAndNotifies() async {
        let reposBody = """
        [{"id":1,"full_name":"raaaf/a","html_url":"https://github.com/raaaf/a","open_issues_count":4}]
        """
        let runsBody = """
        {"total_count":1,"workflow_runs":[
          {"id":100,"status":"completed","conclusion":"success",
           "html_url":"https://github.com/raaaf/a/actions/runs/100",
           "created_at":"2026-06-11T10:00:00Z","updated_at":"2026-06-11T10:05:00Z","run_number":1,
           "repository":{"id":1,"name":"a","full_name":"raaaf/a","html_url":"https://github.com/raaaf/a"}}
        ]}
        """
        MockURLProtocol.handler = { req in
            let body = req.url!.path == "/user/repos" ? reposBody : runsBody
            return (MockURLProtocol.response(req.url!, status: 200), Data(body.utf8))
        }

        let vm = makeVM()
        var notified: [Int] = []
        vm.onNotifyRunCompleted = { notified.append($0.id) }
        // Prior snapshot: run 100 was in progress, so refresh sees a transition -> notifies.
        vm.runs = [Fixtures.run(id: 100, status: "in_progress", conclusion: nil, repo: "raaaf/a")]

        await vm.refresh()

        XCTAssertEqual(vm.runs.map(\.id), [100])
        XCTAssertEqual(vm.openIssuesByRepo["raaaf/a"], 4)
        XCTAssertEqual(vm.runsByRepo.first?.repoName, "raaaf/a")
        XCTAssertNotNil(vm.lastRefresh)
        XCTAssertNil(vm.error)
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(notified, [100], "completion transition fires a notification")
    }

    // row: vm-connect-retry
    func testLaunchValidationRetriesAfterATransientFailure() async {
        var userCalls = 0
        MockURLProtocol.handler = { req in
            if req.url!.path == "/user" {
                userCalls += 1
                if userCalls == 1 { throw URLError(.notConnectedToInternet) }
                return (MockURLProtocol.response(req.url!, status: 200), Data(#"{"login":"raaaf"}"#.utf8))
            }
            return (MockURLProtocol.response(req.url!, status: 200), Data("[]".utf8))
        }

        let service = GitHubService(token: "tok", session: MockURLProtocol.makeSession())
        let vm = AppViewModel(bootstrap: false, service: service)
        await vm.connect(service, retryDelay: .zero)
        vm.stopPolling()

        XCTAssertTrue(vm.isAuthenticated)
        XCTAssertEqual(vm.username, "raaaf")
    }

    // row: vm-connect-retry
    func testRetryDelayGrowsToACapAndStopsOnPermanentErrors() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func delay(_ error: Error, _ attempt: Int) -> Duration? {
            AppViewModel.retryDelay(after: error, attempt: attempt, base: .seconds(15), now: now)
        }
        let offline = URLError(.notConnectedToInternet)
        XCTAssertEqual([0, 1, 2, 6, 100].map { delay(offline, $0) },
                       [15, 30, 60, 900, 900].map { Duration.seconds($0) })
        XCTAssertNil(delay(GitHubError.unauthorized, 0))
        XCTAssertNil(delay(GitHubError.forbidden, 0))
        XCTAssertEqual(delay(GitHubError.rateLimited(until: now.addingTimeInterval(3000)), 0), .seconds(3000))
        XCTAssertEqual(delay(GitHubError.rateLimited(until: now.addingTimeInterval(-5)), 1), .seconds(30))
    }

    // row: vm-menu-content
    func testMenuShowsConnectingWhileTheRetryRuns() async {
        MockURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let service = GitHubService(token: "tok", session: MockURLProtocol.makeSession())
        let vm = AppViewModel(bootstrap: false, service: service)

        let connecting = Task { await vm.connect(service, retryDelay: .milliseconds(10)) }
        for _ in 0..<200 where vm.error == nil { try? await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(vm.menuContent, .connecting)
        vm.signOut()
        await connecting.value
        XCTAssertEqual(vm.menuContent, .unauthenticated)
    }

    // row: vm-refresh-overlap
    func testRefreshRequestedWhileBusyRunsOnceAfterwards() async {
        var repoCalls = 0
        MockURLProtocol.handler = { req in
            repoCalls += 1
            Thread.sleep(forTimeInterval: 0.2)
            return (MockURLProtocol.response(req.url!, status: 200), Data("[]".utf8))
        }

        let vm = makeVM()
        async let poll: Void = vm.refresh()
        async let afterRerun: Void = vm.refresh(queueIfBusy: true)
        async let secondRerun: Void = vm.refresh(queueIfBusy: true)
        _ = await (poll, afterRerun, secondRerun)

        XCTAssertEqual(repoCalls, 2)
        XCTAssertFalse(vm.isLoading)
    }

    // row: vm-notify-transition
    func testRepoRecoveringAfterAFailedFirstLoadDoesNotNotifyOldRuns() async {
        var repoBFails = true
        MockURLProtocol.handler = { req in
            let path = req.url!.path
            func ok(_ body: String) -> (HTTPURLResponse, Data) {
                (MockURLProtocol.response(req.url!, status: 200), Data(body.utf8))
            }
            func run(_ id: Int, _ repo: String, _ updated: String) -> String {
                """
                {"id":\(id),"status":"completed","conclusion":"success","html_url":"https://github.com/\(repo)",
                 "created_at":"\(updated)","updated_at":"\(updated)","run_number":1,
                 "repository":{"name":"x","full_name":"\(repo)"}}
                """
            }
            if path == "/user/repos" {
                return ok(#"[{"id":1,"full_name":"raaaf/a"},{"id":2,"full_name":"raaaf/b"}]"#)
            }
            if path.contains("raaaf/a") {
                return ok(#"{"total_count":1,"workflow_runs":[\#(run(1, "raaaf/a", "2026-06-11T10:00:00Z"))]}"#)
            }
            if repoBFails { return (MockURLProtocol.response(req.url!, status: 500), Data()) }
            let fresh = ISO8601DateFormatter().string(from: .now)
            return ok(#"{"total_count":2,"workflow_runs":[\#(run(2, "raaaf/b", "2026-06-11T10:00:00Z")),\#(run(3, "raaaf/b", fresh))]}"#)
        }
        let vm = makeVM()
        var notified: [Int] = []
        vm.onNotifyRunCompleted = { notified.append($0.id) }

        await vm.refresh()
        repoBFails = false
        await vm.refresh()

        XCTAssertEqual(notified, [3])
    }

    // row: vm-refresh-overlap
    func testOverlappingRefreshFetchesOnce() async {
        var repoCalls = 0
        MockURLProtocol.handler = { req in
            repoCalls += 1
            Thread.sleep(forTimeInterval: 0.2)
            return (MockURLProtocol.response(req.url!, status: 200), Data("[]".utf8))
        }

        let vm = makeVM()
        async let first: Void = vm.refresh()
        async let second: Void = vm.refresh()
        _ = await (first, second)

        XCTAssertEqual(repoCalls, 1)
        XCTAssertFalse(vm.isLoading)
    }

    // row: vm-sign-out
    func testRefreshInFlightDuringSignOutIsDiscarded() async {
        let reposBody = #"[{"id":1,"full_name":"raaaf/a","open_issues_count":0}]"#
        let runsBody = """
        {"total_count":1,"workflow_runs":[
          {"id":100,"status":"completed","conclusion":"failure",
           "html_url":"https://github.com/raaaf/a/actions/runs/100",
           "created_at":"2026-06-11T10:00:00Z","updated_at":"2026-06-11T10:05:00Z","run_number":1,
           "repository":{"name":"a","full_name":"raaaf/a"}}
        ]}
        """
        let vm = makeVM()
        MockURLProtocol.handler = { req in
            if req.url!.path == "/user/repos" {
                DispatchQueue.main.sync { MainActor.assumeIsolated { vm.signOut() } }
                return (MockURLProtocol.response(req.url!, status: 200), Data(reposBody.utf8))
            }
            return (MockURLProtocol.response(req.url!, status: 200), Data(runsBody.utf8))
        }

        await vm.refresh()

        XCTAssertTrue(vm.runs.isEmpty)
        XCTAssertTrue(vm.completedRunIDs.isEmpty)
        XCTAssertFalse(vm.isLoading)
    }

    // row: vm-refresh-error
    func testRefreshSetsErrorOnFailure() async {
        MockURLProtocol.handler = { req in
            (MockURLProtocol.response(req.url!, status: 401), Data("{}".utf8))
        }

        let vm = makeVM()
        await vm.refresh()

        XCTAssertEqual(vm.error, "Invalid or expired token")
        XCTAssertFalse(vm.isLoading)
        XCTAssertTrue(vm.runs.isEmpty)
    }
}
