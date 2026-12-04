import AppKit
import Foundation
import UserNotifications

/// Opens the run on GitHub when its notification is clicked.
final class NotificationOpener: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let string = response.notification.request.content.userInfo["url"] as? String,
           let url = URL(string: string) {
            NSWorkspace.shared.open(url)
        }
        done()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

@MainActor
final class Store: ObservableObject {
    static let intervals: [Double] = [15, 30, 60]
    static let runningSymbol = "arrow.triangle.2.circlepath"
    static let historyCounts = [1, 3, 5, 10]

    // Accounts: GitHub logins in the order added. Each has its own token (in the keychain)
    // and client, so personal and organization tokens can sit side by side.
    @Published var accounts: [String] {
        didSet { UserDefaults.standard.set(accounts, forKey: "accounts") }
    }
    @Published var signInError: String?
    var signedIn: Bool { !accounts.isEmpty }

    // Repo picker: not loaded -> loaded (maybe empty) | error
    @Published var reposByAccount: [String: [Repo]] = [:]
    @Published var reposLoaded = false
    @Published var reposError: String?
    var repos: [Repo] { accounts.flatMap { reposByAccount[$0] ?? [] } }

    /// Which account's token polls each watched repo (repo full_name -> login).
    @Published var repoAccount: [String: String] {
        didSet { UserDefaults.standard.set(repoAccount, forKey: "repoAccount") }
    }

    // Runs, keyed by repo full_name: nil = not loaded yet, error kept beside it
    @Published var runs: [String: [Run]] = [:]
    @Published var repoErrors: [String: String] = [:]

    // Jobs, keyed by run id
    @Published var jobs: [Int: [Job]] = [:]
    @Published var jobErrors: Set<Int> = []
    @Published var expanded: Set<Int> = []

    /// Runs that failed while the app was running and the panel hasn't been opened since.
    @Published var unseenFailures: Set<Int> = []

    @Published var isPolling = false
    @Published var lastUpdated: Date?
    @Published var notice: String?
    @Published var notificationsDenied = false

    @Published var watched: [String] {
        didSet {
            UserDefaults.standard.set(watched, forKey: "watched")
            runs = runs.filter { watched.contains($0.key) }
            repoErrors = repoErrors.filter { watched.contains($0.key) }
            if !watched.isEmpty { askForNotifications() }
        }
    }
    /// Repos whose runs are folded away in the panel.
    @Published var collapsed: Set<String> {
        didSet { UserDefaults.standard.set(Array(collapsed), forKey: "collapsed") }
    }
    /// Expand/collapse transitions and the spinning menubar icon. Off = instant and still.
    @Published var animations: Bool {
        didSet { UserDefaults.standard.set(animations, forKey: "animations") }
    }
    /// Finished runs shown per repo, after any in-progress ones.
    @Published var historyCount: Int {
        didSet { UserDefaults.standard.set(historyCount, forKey: "historyCount") }
    }
    @Published var interval: Double {
        didSet {
            UserDefaults.standard.set(interval, forKey: "interval")
            if signedIn { start() }
        }
    }
    @Published var pauseWhenLocked: Bool {
        didSet { UserDefaults.standard.set(pauseWhenLocked, forKey: "pauseWhenLocked") }
    }

    private var locked = false
    private var lockObservers: [NSObjectProtocol] = []
    private var clients: [String: GitHub] = [:] // by login
    private var loop: Task<Void, Never>?
    private let opener = NotificationOpener()
    // UNUserNotificationCenter crashes outside an app bundle (e.g. `swift run`).
    private let canNotify = Bundle.main.bundleIdentifier != nil

    init() {
        watched = UserDefaults.standard.stringArray(forKey: "watched") ?? []
        let saved = UserDefaults.standard.double(forKey: "interval")
        interval = Store.intervals.contains(saved) ? saved : 30
        collapsed = Set(UserDefaults.standard.stringArray(forKey: "collapsed") ?? [])
        animations = UserDefaults.standard.object(forKey: "animations") as? Bool ?? true
        pauseWhenLocked = UserDefaults.standard.object(forKey: "pauseWhenLocked") as? Bool ?? true
        let count = UserDefaults.standard.integer(forKey: "historyCount")
        historyCount = Store.historyCounts.contains(count) ? count : 5
        repoAccount = UserDefaults.standard.dictionary(forKey: "repoAccount") as? [String: String] ?? [:]

        var known: [String] = []
        for login in UserDefaults.standard.stringArray(forKey: "accounts") ?? [] {
            if let token = Keychain.load(account: login) {
                clients[login] = GitHub(token: token)
                known.append(login)
            }
        }
        accounts = known

        if canNotify { UNUserNotificationCenter.current().delegate = opener }
        observeLock()
        if signedIn {
            if !watched.isEmpty { askForNotifications() }
            start()
            Task { await loadRepos() }
        }
        // One-time move of the token saved by the single-account version.
        if let legacy = Keychain.load(account: Keychain.legacyAccount) {
            Task {
                if await signIn(token: legacy) { Keychain.delete(account: Keychain.legacyAccount) }
            }
        }
    }

    // MARK: Menubar icon

    var runningCount: Int { runs.values.flatMap { $0 }.filter { !$0.isDone }.count }
    /// The glyph stays the app's own (a branch) unless there is something to report:
    /// runs in progress, failures since the panel was last opened, or polling is broken.
    var menuBar: (symbol: String, text: String?, label: String) {
        let idle = "arrow.triangle.branch"
        if !signedIn { return (idle, nil, "Not signed in") }
        if watched.isEmpty { return (idle, nil, "No repos watched") }
        if !repoErrors.isEmpty { return ("exclamationmark.triangle", nil, "Can't update") }
        let running = runningCount, failed = unseenFailures.count
        if running > 0 {
            // Same spinning arrows either way; new failures ride along in the text.
            return failed > 0
                ? (Store.runningSymbol, "\(running) ✕\(failed)", "\(running) running, \(failed) new failed")
                : (Store.runningSymbol, "\(running)", "\(running) running")
        }
        if failed > 0 { return ("xmark.circle.fill", "\(failed)", "\(failed) new failed") }
        return (idle, nil, "Nothing running")
    }

    /// Opening the panel acknowledges new failures.
    func markSeen() {
        if !unseenFailures.isEmpty { unseenFailures = [] }
    }

    /// GitHub repos have no icon of their own; the owner's avatar is the closest thing.
    func avatar(for repo: String) -> URL? {
        let url = runs[repo]?.first?.repository.owner?.avatar_url
            ?? repos.first { $0.full_name == repo }?.owner?.avatar_url
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "s", value: "64")]
        return parts.url
    }

    var allCollapsed: Bool { !watched.isEmpty && watched.allSatisfy(collapsed.contains) }

    /// Folds every repo and run away, or opens the repos again if they're all folded.
    func toggleCollapseAll() {
        if allCollapsed {
            collapsed = []
        } else {
            collapsed = Set(watched)
            expanded = []
        }
    }

    /// In-progress runs plus the `historyCount` most recent finished ones.
    func visibleRuns(_ repo: String) -> [Run] {
        let all = runs[repo] ?? []
        return all.filter { !$0.isDone } + all.filter(\.isDone).prefix(historyCount)
    }

    // MARK: Accounts

    /// Adds an account (or replaces its token). Returns whether GitHub accepted the token.
    @discardableResult
    func signIn(token raw: String) async -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return false }
        let client = GitHub(token: token)
        do {
            let user: Actor = try await client.get("/user")
            Keychain.save(token, account: user.login)
            clients[user.login] = client
            if !accounts.contains(user.login) { accounts.append(user.login) }
            signInError = nil
            notice = nil
            await loadRepos()
            start()
            return true
        } catch {
            signInError = friendly(error)
            return false
        }
    }

    /// Signing out removes the account, its token and the repos it was watching.
    func signOut(_ login: String) {
        forget(login)
        let gone = watched.filter { repoAccount[$0] == login }
        if !gone.isEmpty { watched.removeAll { gone.contains($0) } }
        gone.forEach { repoAccount[$0] = nil }
        if accounts.isEmpty { reset() }
    }

    /// GitHub rejected the token. The account goes, but its watched repos stay, so
    /// adding the account again picks up where it left off.
    private func expire(_ login: String) {
        forget(login)
        let message = "GitHub rejected the token for \(login). Add the account again with a new token."
        if accounts.isEmpty { signInError = message } else { notice = message }
    }

    private func forget(_ login: String) {
        Keychain.delete(account: login)
        clients[login] = nil
        accounts.removeAll { $0 == login }
        reposByAccount[login] = nil
    }

    private func reset() {
        loop?.cancel()
        reposLoaded = false
        reposError = nil
        runs = [:]
        repoErrors = [:]
        jobs = [:]
        jobErrors = []
        expanded = []
        unseenFailures = []
        lastUpdated = nil
        notice = nil
    }

    private func client(for repo: String) -> (login: String, client: GitHub)? {
        // Repos watched before accounts existed have no entry yet: use the first account.
        guard let login = repoAccount[repo] ?? accounts.first, let client = clients[login] else { return nil }
        return (login, client)
    }

    // MARK: Watching

    func isWatched(_ repo: String, account: String) -> Bool {
        watched.contains(repo) && (repoAccount[repo] ?? account) == account
    }

    func setWatched(_ repo: String, account: String, _ on: Bool) {
        if on {
            repoAccount[repo] = account
            if !watched.contains(repo) { watched.append(repo) }
            // Moving a repo to another account: drop what the old token fetched.
            runs[repo] = nil
            repoErrors[repo] = nil
        } else {
            watched.removeAll { $0 == repo }
            repoAccount[repo] = nil
        }
    }

    // MARK: Data

    func loadRepos() async {
        reposError = nil
        var failed = false
        for login in accounts {
            guard let client = clients[login] else { continue }
            do {
                var all: [Repo] = []
                // ponytail: caps at 500 repos (5 pages) per account; raise if the picker is missing some.
                for page in 1...5 {
                    let batch: [Repo] = try await client.get("/user/repos?per_page=100&sort=pushed&page=\(page)")
                    all += batch
                    if batch.count < 100 { break }
                }
                guard clients[login] === client else { continue }
                reposByAccount[login] = all
            } catch {
                guard clients[login] === client else { continue }
                reposError = "\(login): \(friendly(error))"
                failed = true
            }
        }
        reposLoaded = true

        // Give repos watched before accounts existed to the account that can see them.
        for repo in watched where repoAccount[repo] == nil {
            if let login = accounts.first(where: { login in reposByAccount[login]?.contains { $0.full_name == repo } == true }) {
                repoAccount[repo] = login
            }
        }
        // Drop watched repos their account can no longer see. Only when every account
        // loaded, so one failed request can't empty the list.
        guard !failed, !accounts.isEmpty else { return }
        let stale = watched.filter { repo in
            guard let login = repoAccount[repo] else { return true }
            guard let list = reposByAccount[login] else { return false } // account expired: keep
            return !list.contains { $0.full_name == repo }
        }
        if !stale.isEmpty {
            watched.removeAll { stale.contains($0) }
            stale.forEach { repoAccount[$0] = nil }
        }
    }

    func start() {
        loop?.cancel()
        if locked && pauseWhenLocked { return }
        loop = Task {
            while !Task.isCancelled {
                await poll()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func observeLock() {
        let center = DistributedNotificationCenter.default()
        lockObservers = [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)].map { name, locked in
            center.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setLocked(locked) }
            }
        }
    }

    private func setLocked(_ locked: Bool) {
        self.locked = locked
        if signedIn && pauseWhenLocked { start() }
    }

    func poll() async {
        guard signedIn else { return }
        isPolling = true
        defer { isPolling = false }
        // ponytail: repos polled one after another; use a task group if the list gets long.
        for repo in watched {
            guard let (login, client) = client(for: repo) else {
                repoErrors[repo] = "Add the account for this repo again to update."
                continue
            }
            do {
                let response: RunsResponse = try await client.get("/repos/\(repo)/actions/runs?per_page=20")
                // Account removed or repo unwatched while the request was in flight: drop the result.
                guard clients[login] === client, watched.contains(repo) else { continue }
                for run in newlyCompleted(old: runs[repo], new: response.workflow_runs) {
                    notify(run)
                    if ["failure", "timed_out", "startup_failure"].contains(run.conclusion) {
                        unseenFailures.insert(run.id)
                    }
                }
                runs[repo] = response.workflow_runs
                repoErrors[repo] = nil
                lastUpdated = Date()
            } catch GHError.unauthorized {
                if clients[login] === client { expire(login) }
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                guard clients[login] === client, watched.contains(repo) else { continue }
                repoErrors[repo] = friendly(error)
            }
        }
        for run in runs.values.flatMap({ $0 }) where expanded.contains(run.id) {
            await loadJobs(run)
        }
        if canNotify, !watched.isEmpty {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notificationsDenied = settings.authorizationStatus == .denied
        }
    }

    func toggle(_ run: Run) {
        if expanded.contains(run.id) {
            expanded.remove(run.id)
        } else {
            expanded.insert(run.id)
            Task { await loadJobs(run) }
        }
    }

    func loadJobs(_ run: Run) async {
        guard let (login, client) = client(for: run.repository.full_name) else { return }
        let path = "/repos/\(run.repository.full_name)/actions/runs/\(run.id)/jobs?per_page=100"
        do {
            let response: JobsResponse = try await client.get(path)
            guard clients[login] === client else { return }
            jobs[run.id] = response.jobs
            jobErrors.remove(run.id)
        } catch {
            // Keep showing jobs we already have; only flag the error when there's nothing to show.
            if clients[login] === client, jobs[run.id] == nil { jobErrors.insert(run.id) }
        }
    }

    // MARK: Notifications

    /// Asked when there is first something to notify about, not at launch.
    private func askForNotifications() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(_ run: Run) {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(run.name ?? "Workflow") \(outcome(run.conclusion))"
        content.body = [run.repository.full_name, run.head_branch].compactMap { $0 }.joined(separator: " · ")
        content.userInfo = ["url": run.html_url.absoluteString]
        let id = "\(run.id)-\(run.updated_at.timeIntervalSince1970)"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}
