import SwiftUI
import AppKit
import UserNotifications
import ServiceManagement

struct Review: Decodable, Hashable { let id: String, state: String, author: String }

struct PR: Identifiable, Decodable, Hashable {
    let repo: String, number: Int, title: String, url: String, isDraft: Bool
    let base: String       // branch it merges into; CD runs are watched there
    let merge: String      // mergeStateStatus: CLEAN, BLOCKED, BEHIND, DIRTY, UNSTABLE, UNKNOWN...
    let checks: String     // SUCCESS, FAILURE, ERROR, PENDING, EXPECTED, NONE
    let failed: String?    // name of the first failing check
    let review: String?    // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or nil
    let author: String     // login; "ghost" if the account was deleted
    let created: String    // ISO 8601
    let unresolved: Int
    let mine: Bool  // authored by or assigned to me
    let method: String     // repo's default merge method for the viewer: MERGE, SQUASH, REBASE
    let newReview: Review?  // newest review by someone else
    var id: String { url }
    var ready: Bool { merge == "CLEAN" && !isDraft && unresolved == 0 }
    var blocker: String {
        if isDraft { return "draft" }
        if unresolved > 0 { return "comments" }
        switch merge {
        case "DIRTY": return "conflicts"
        case "BEHIND": return "behind"
        case "BLOCKED": return "blocked"
        case "UNSTABLE": return "unstable"
        case "UNKNOWN": return "checking…"
        default: return merge.lowercased()
        }
    }
}

// Latest push-triggered workflow run on a branch: what a merge kicks off (CI/CD).
struct Deploy: Decodable, Equatable {
    let name: String, status: String, conclusion: String?, url: String, created: String, updated: String
    let queued: Int  // newer runs waiting behind this one
    var running: Bool { status != "completed" }
}

// GraphQL flattened by gh's --jq into [PR]
let query = """
query($q: String!) { search(query: $q, type: ISSUE, first: 100) { nodes { ... on PullRequest {
  number title url isDraft mergeStateStatus viewerDidAuthor baseRefName reviewDecision createdAt author { login }
  assignees(first: 10) { nodes { isViewer } }
  repository { nameWithOwner viewerDefaultMergeMethod }
  commits(last: 1) { nodes { commit { statusCheckRollup { state
    contexts(first: 30) { nodes { ... on CheckRun { name conclusion } ... on StatusContext { context state } } } } } } }
  reviews(last: 10, states: [APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED]) { nodes { id state viewerDidAuthor author { login } } }
  reviewThreads(first: 100) { nodes { isResolved } } } } } }
"""
let flatten = """
[.data.search.nodes[] | {repo: .repository.nameWithOwner, number, title, url, isDraft,
  base: .baseRefName, review: .reviewDecision, created: .createdAt, author: (.author.login // "ghost"),
  merge: .mergeStateStatus, method: .repository.viewerDefaultMergeMethod,
  mine: (.viewerDidAuthor or any(.assignees.nodes[]; .isViewer)),
  checks: (.commits.nodes[0].commit.statusCheckRollup.state // "NONE"),
  failed: ([.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[]?
    | select((.conclusion // .state) | IN("FAILURE", "ERROR", "TIMED_OUT", "STARTUP_FAILURE")) | (.name // .context)][0]),
  newReview: ([.reviews.nodes[] | select(.viewerDidAuthor | not) | {id, state, author: (.author.login // "ghost")}][-1]),
  unresolved: ([.reviewThreads.nodes[] | select(.isResolved | not)] | length)}]
"""

func gh(_ args: [String]) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["gh"] + args
    var env = ProcessInfo.processInfo.environment  // GUI apps don't get the shell PATH
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
    p.environment = env
    let out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else {
        throw NSError(domain: "gh", code: Int(p.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: String(decoding: errData, as: UTF8.self)])
    }
    return data
}

// shortcut: login/orgs are looked up once per launch; restart the app after joining a new org
func searchQuery() throws -> String {
    let me = String(decoding: try gh(["api", "user", "--jq", ".login"]), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let orgs = String(decoding: try gh(["api", "user/orgs", "--jq", ".[].login"]), as: UTF8.self)
        .split(separator: "\n").map { "org:\($0)" }.joined(separator: " ")
    return "is:pr is:open archived:false user:\(me) \(orgs)"
}

// Costs ~5 GraphQL points; nesting thread comments here made it ~102, too much to poll.
// shortcut: first 100 results only, paginate if you ever have >100 open PRs
func fetchPRs(_ q: String) throws -> [PR] {
    let data = try gh(["api", "graphql", "-f", "query=\(query)", "-f", "q=\(q)", "--jq", flatten])
    return try JSONDecoder().decode([PR].self, from: data).sorted { ($0.repo, $0.number) < ($1.repo, $1.number) }
}

// Fetched on click only, so the poll stays cheap.
func firstUnresolvedCommentURL(_ prURL: String) throws -> String? {
    let q = "query($u: URI!) { resource(url: $u) { ... on PullRequest { reviewThreads(first: 100) { nodes { isResolved comments(first: 1) { nodes { url } } } } } } }"
    let out = try gh(["api", "graphql", "-f", "query=\(q)", "-f", "u=\(prURL)", "--jq",
                      "[.data.resource.reviewThreads.nodes[] | select(.isResolved | not) | .comments.nodes[0].url][0] // empty"])
    let url = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return url.isEmpty ? nil : url
}

// target is "owner/repo|branch". One REST call.
// Shows the run in progress (oldest one, if several) so a queued run waiting behind it doesn't hide it; otherwise the newest.
// shortcut: looks at the last 10 push runs; if a merge starts CI and CD separately, whichever started last wins
func fetchDeploy(_ target: String) throws -> Deploy? {
    let parts = target.split(separator: "|", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { return nil }
    let branch = parts[1].addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? parts[1]
    let out = try gh(["api", "repos/\(parts[0])/actions/runs?event=push&per_page=10&branch=\(branch)", "--jq",
                      ".workflow_runs as $r | ([$r[] | select(.status == \"in_progress\")] | last) // $r[0] // empty"
                      + " | {name, status, conclusion, url: .html_url, created: .created_at, updated: .updated_at,"
                      + " queued: [$r[] | select(.status | IN(\"queued\", \"pending\", \"waiting\", \"requested\"))] | length}"])
    return out.isEmpty ? nil : try JSONDecoder().decode(Deploy.self, from: out)
}

// Only for my PRs: reviews on everyone else's would be noise.
func reviewNotice(old: PR, new: PR) -> String? {
    guard new.mine, let r = new.newReview, r.id != old.newReview?.id else { return nil }
    switch r.state {
    case "APPROVED": return "\(r.author) approved"
    case "CHANGES_REQUESTED": return "\(r.author) requested changes"
    case "DISMISSED": return nil  // still fetched, so dismissing one doesn't make an older review look new
    default: return "\(r.author) commented"
    }
}

func visiblePRs(_ prs: [PR], hidden: String, onlyMine: Bool) -> [PR] {
    let h = Set(lines(hidden))
    return prs.filter { !h.contains($0.repo) && (!onlyMine || $0.mine) }
}

// Percentages are padded with a digit-width space so the item doesn't jump at 9% → 10%.
func barText(_ parts: [(name: String, value: String?)]) -> String {
    parts.compactMap { p in p.value.map { p.name + " " + (p.name != "PR" && $0.count < 3 ? "\u{2007}" : "") + $0 } }.joined(separator: "  ")
}

func ago(_ iso: String, now: Date = Date()) -> String {
    guard let d = ISO8601DateFormatter().date(from: iso) else { return "" }
    let s = max(0, Int(now.timeIntervalSince(d)))
    switch s {
    case ..<60: return "\(s)s"
    case ..<3600: return "\(s / 60)m"
    case ..<86400: return "\(s / 3600)h"
    default: return "\(s / 86400)d"
    }
}

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    func start() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    func send(_ title: String, _ body: String, url: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.userInfo = ["url": url]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
    // show banners even while the app is frontmost
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let u = response.notification.request.content.userInfo["url"] as? String {
            DispatchQueue.main.async { openInChrome(u) }
        }
        done()
    }
}

@MainActor final class Store: ObservableObject {
    static let shared = Store()  // one store for the window and the menu bar panel, so polling never doubles
    @Published var prs: [PR] = []
    @Published var error: String?
    @Published var loading = false
    @Published var deploys: [String: Deploy] = [:]
    // repos|branches to watch for CD; added when one of their PRs leaves the open list (merged or closed)
    @Published var targets: [String] = UserDefaults.standard.stringArray(forKey: "deployTargets") ?? [] {
        didSet { UserDefaults.standard.set(targets, forKey: "deployTargets") }
    }
    var q: String?
    var loaded = false
    var deployLoading = false
    var lastMerge = Date.distantPast
    // poll deploys every 10s while one runs or right after a merge (its run may not exist yet), else every 5 min
    var deployFast: Bool { deploys.values.contains(where: \.running) || Date().timeIntervalSince(lastMerge) < 180 }

    // Polling lives here, not in a view: in menu bar mode no view exists while the panel is closed,
    // and notifications/deploy tracking must keep running.
    func start() {
        refresh()
        Task {
            var lastPR = Date(), lastDeploy = Date.distantPast
            while true {
                let s = UserDefaults.standard.integer(forKey: "refreshSeconds")
                if Date().timeIntervalSince(lastPR) >= Double(s == 0 ? 30 : s) { lastPR = Date(); refresh() }
                if Date().timeIntervalSince(lastDeploy) >= (deployFast ? 10 : 300) { lastDeploy = Date(); refreshDeploys() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        let cached = q
        Task.detached {
            let result = Result { () throws -> (String, [PR]) in
                let q = try cached ?? searchQuery()
                return (q, try fetchPRs(q))
            }
            await MainActor.run {
                self.loading = false
                switch result {
                case .success(let (q, prs)):
                    if self.loaded { self.diff(old: self.prs, new: prs) }
                    self.loaded = true
                    self.q = q; self.prs = prs; self.error = nil
                case .failure(let e): self.error = e.localizedDescription
                }
            }
        }
    }

    // Notifications and deploy tracking come from what changed between two refreshes.
    func diff(old: [PR], new: [PR]) {
        let d = UserDefaults.standard
        let hidden = Set(lines(d.string(forKey: "hiddenRepos") ?? "")), onlyMine = d.bool(forKey: "onlyMine")
        let byURL = Dictionary(new.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        for o in old where !hidden.contains(o.repo) && (!onlyMine || o.mine) {
            guard let n = byURL[o.url] else {
                let t = "\(o.repo)|\(o.base)"
                if !targets.contains(t) { targets.append(t) }
                lastMerge = Date()
                continue
            }
            let name = "\(n.repo) #\(n.number)"
            if n.checks != o.checks {
                if n.checks == "SUCCESS" { Notifier.shared.send("✅ Checks passed", "\(name): \(n.title)", url: n.url) }
                if n.checks == "FAILURE" || n.checks == "ERROR" {
                    Notifier.shared.send("❌ Checks failed" + (n.failed.map { ": \($0)" } ?? ""), "\(name): \(n.title)", url: n.url)
                }
            }
            if let title = reviewNotice(old: o, new: n) { Notifier.shared.send(title, "\(name): \(n.title)", url: n.url) }
            if n.ready && !o.ready { Notifier.shared.send("Ready to merge", "\(name): \(n.title)", url: n.url) }
        }
    }

    func refreshDeploys() {
        guard !deployLoading, !targets.isEmpty else { return }
        deployLoading = true
        let ts = targets
        Task.detached {
            var got: [String: Deploy] = [:]
            // shortcut: a failed lookup keeps the last known value for that repo
            for t in ts { if let d = try? fetchDeploy(t) { got[t] = d } }
            let fetched = got
            await MainActor.run {
                self.deployLoading = false
                for (t, d) in fetched {
                    if let o = self.deploys[t], o.running, !d.running {
                        let ok = d.conclusion == "success"
                        Notifier.shared.send(ok ? "🚀 Deployed" : "❌ Deploy \(d.conclusion ?? "failed")",
                                             "\(t.split(separator: "|")[0]): \(d.name)", url: d.url)
                    }
                    self.deploys[t] = d
                    // drop deploys finished over an hour ago; the 10-min merge window keeps a just-merged repo whose run hasn't started yet
                    if !d.running, Date().timeIntervalSince(self.lastMerge) > 600,
                       let u = ISO8601DateFormatter().date(from: d.updated), -u.timeIntervalSinceNow > 3600 { self.untrack(t) }
                }
            }
        }
    }

    func untrack(_ t: String) { targets.removeAll { $0 == t }; deploys[t] = nil }

    func run(_ args: [String], failure: String) {
        Task.detached {
            let result = Result { try gh(args) }
            await MainActor.run {
                if case .failure(let e) = result { self.error = "\(failure): \(e.localizedDescription)" }
                self.refresh()
            }
        }
    }
    func merge(_ pr: PR) { run(["pr", "merge", pr.url, "--\(pr.method.lowercased())"], failure: "Merge failed") }
    func updateBranch(_ pr: PR) { run(["pr", "update-branch", pr.url], failure: "Update failed") }
}

func openInChrome(_ s: String) {
    guard let url = URL(string: s) else { return }
    if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    } else {
        NSWorkspace.shared.open(url)
    }
}

// custom style: system prominent buttons go grey whenever the window isn't key
func pill(_ title: String, _ color: Color, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(color, in: Capsule())
    }.buttonStyle(.plain)
}

struct Row: View {
    let pr: PR
    let onMerge: () -> Void
    let onUpdate: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            checkIcon
            VStack(alignment: .leading, spacing: 1) {
                Text(pr.title).lineLimit(1).font(.system(size: 14))
                HStack(spacing: 4) {
                    Text("#\(pr.number) · \(ago(pr.created)) · \(pr.author)").foregroundStyle(.secondary)
                    if let f = pr.failed { Text("✗ \(f)").foregroundStyle(.red) }
                }.font(.system(size: 12)).lineLimit(1)
            }
            Spacer(minLength: 4)
            reviewIcon.font(.system(size: 12))
            if pr.unresolved > 0 {
                Button {
                    let url = pr.url
                    Task.detached {
                        let comment = (try? firstUnresolvedCommentURL(url)) ?? nil
                        await MainActor.run { openInChrome(comment ?? url) }
                    }
                } label: {
                    Label("\(pr.unresolved)", systemImage: "text.bubble.fill")
                        .font(.system(size: 12)).foregroundStyle(.orange)
                }.buttonStyle(.plain).help("Open first unresolved review thread")
            }
            if pr.ready {
                pill("Merge", .green, action: onMerge)
            } else if pr.blocker == "behind" {
                pill("Update", .blue, action: onUpdate).help("Merge the base branch into this PR")
            } else if pr.blocker != "comments" {  // the bubble already says it
                Text(pr.blocker).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { openInChrome(pr.url) }
    }

    @ViewBuilder var checkIcon: some View {
        switch pr.checks {
        case "SUCCESS": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Checks passed")
        case "FAILURE", "ERROR": Image(systemName: "xmark.circle.fill").foregroundStyle(.red).help("Checks failed")
        case "PENDING", "EXPECTED": Image(systemName: "clock.fill").foregroundStyle(.yellow).help("Checks running")
        default: Image(systemName: "minus.circle").foregroundStyle(.secondary).help("No checks")
        }
    }

    @ViewBuilder var reviewIcon: some View {
        switch pr.review {
        case "APPROVED": Image(systemName: "person.fill.checkmark").foregroundStyle(.green).help("Approved")
        case "CHANGES_REQUESTED": Image(systemName: "person.fill.xmark").foregroundStyle(.red).help("Changes requested")
        case "REVIEW_REQUIRED": Image(systemName: "person.fill.questionmark").foregroundStyle(.secondary).help("Review required")
        default: EmptyView()
        }
    }
}

struct DeployPanel: View {
    let targets: [String]
    let deploys: [String: Deploy]
    let untrack: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Deploys").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            // redraw every 10s so "deployed Xm ago" keeps counting between fetches
            TimelineView(.periodic(from: .now, by: 10)) { ctx in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(targets, id: \.self) { t in row(t, deploys[t], now: ctx.date) }
                    }
                }
            }
        }
        .padding(8).frame(width: 170)
    }

    func row(_ t: String, _ d: Deploy?, now: Date) -> some View {
        let repo = String(t.split(separator: "|")[0].split(separator: "/").last ?? "")
        let status: String = {
            guard let d else { return "no runs yet" }
            if d.running { return "running \(ago(d.created, now: now))" + (d.queued > 0 && d.status == "in_progress" ? " · \(d.queued) queued" : "") }
            return (d.conclusion == "success" ? "deployed " : "\(d.conclusion ?? "done") ") + "\(ago(d.updated, now: now)) ago"
        }()
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                if d?.running == true { ProgressView().controlSize(.mini) }
                else if d?.conclusion == "success" { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                else if d != nil { Image(systemName: "xmark.circle.fill").foregroundStyle(.red) }
                else { Image(systemName: "minus.circle").foregroundStyle(.secondary) }
                Text(repo).font(.system(size: 12, weight: .medium)).lineLimit(1)
            }
            Text(status).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture { if let d { openInChrome(d.url) } }
        .help(d.map { "\(t.replacingOccurrences(of: "|", with: " @ ")): \($0.name)" } ?? t)
        .contextMenu { Button("Stop tracking") { untrack(t) } }
    }
}

struct ContentView: View {
    @ObservedObject var store = Store.shared
    var inMenuBar = false
    @AppStorage("alwaysOnTop") var onTop = true
    @AppStorage("menuBarMode") var menuBarMode = false
    @AppStorage("hiddenRepos") var hiddenRaw = ""  // newline-separated owner/name
    @State var pending: PR?
    @AppStorage("onlyMine") var onlyMine = false
    @AppStorage("showStats") var showStats = false
    var visible: [PR] { visiblePRs(store.prs, hidden: hiddenRaw, onlyMine: onlyMine) }
    var visibleTargets: [String] {
        let h = Set(lines(hiddenRaw)); return store.targets.filter { !h.contains(String($0.split(separator: "|")[0])) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(visible.count) open PRs" + (visible.count < store.prs.count ? " (\(store.prs.count - visible.count) hidden)" : ""))
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer()
                Toggle("Mine", isOn: $onlyMine).toggleStyle(.button).controlSize(.small)
                    .help("Only PRs you authored or are assigned to")
                if store.loading { ProgressView().controlSize(.small) }
                Button { store.refresh(); store.refreshDeploys() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).keyboardShortcut("r")
                // the menu bar app has no main menu, so the same settings live here too
                Menu {
                    AppMenuItems()
                    if inMenuBar { Divider(); Button("Quit Git-R-Done") { NSApp.terminate(nil) } }
                } label: { Image(systemName: "gearshape") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            if showStats { StatsStrip() }
            if let e = store.error {
                Text(e).font(.system(size: 13)).foregroundStyle(.red).lineLimit(3).padding(.horizontal, 8)
            }
            HStack(spacing: 0) {
                List {
                    ForEach(Dictionary(grouping: visible, by: \.repo).sorted { $0.key < $1.key }, id: \.key) { repo, prs in
                        Section {
                            ForEach(prs) { pr in
                                Row(pr: pr, onMerge: { pending = pr }, onUpdate: { store.updateBranch(pr) })
                                    .contextMenu { hideButton(repo) }
                            }
                        } header: {
                            Text(repo).contextMenu { hideButton(repo) }
                        }
                    }
                }
                .listStyle(.plain)
                if !visibleTargets.isEmpty {
                    Divider()
                    DeployPanel(targets: visibleTargets, deploys: store.deploys, untrack: store.untrack)
                }
            }
        }
        .frame(minWidth: 280, minHeight: 120)
        .onAppear {
            guard !inMenuBar else { return }
            // launched in menu bar mode; later appearances are the user reopening the app, so keep those
            if menuBarMode, !AppDelegate.windowSeen { DispatchQueue.main.async { mainWindows().forEach { $0.orderOut(nil) } } }
            AppDelegate.windowSeen = true
            applyLevel()
        }
        .onChange(of: onTop) { applyLevel() }
        .confirmationDialog("Merge \(pending?.repo ?? "") #\(pending?.number ?? 0)?",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Merge (\(pending?.method.lowercased() ?? ""))") { if let pr = pending { store.merge(pr) } }
        } message: { Text(pending?.title ?? "") }
    }

    func hideButton(_ repo: String) -> some View {
        Button("Hide \(repo)") { hiddenRaw = (lines(hiddenRaw) + [repo]).joined(separator: "\n") }
    }

    func applyLevel() {
        DispatchQueue.main.async { mainWindows().forEach { $0.level = onTop ? .floating : .normal } }
    }
}

// The floating window only; the menu bar panel is an NSPanel and must keep its own level.
@MainActor func mainWindows() -> [NSWindow] { NSApp.windows.filter { !($0 is NSPanel) && $0.title == "Git-R-Done" } }

@MainActor final class LoginItem: ObservableObject {
    static let shared = LoginItem()
    // a build folder is not a stable login path: the next build deletes it
    let installed = Bundle.main.bundleURL.deletingLastPathComponent().lastPathComponent == "Applications"
    @Published var on = SMAppService.mainApp.status == .enabled

    func set(_ enable: Bool) {
        let app = SMAppService.mainApp
        do { if enable { try app.register() } else { try app.unregister() } }
        catch { if app.status != .requiresApproval { NSAlert(error: error).runModal() } }
        on = app.status == .enabled
        if enable, app.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

// Settings shared by the View menu and the gear menu.
struct AppMenuItems: View {
    @AppStorage("alwaysOnTop") var onTop = true
    @AppStorage("menuBarMode") var menuBarMode = false
    @AppStorage("hiddenRepos") var hiddenRaw = ""
    @AppStorage("refreshSeconds") var refreshSeconds = 30
    @AppStorage("showStats") var showStats = false
    @AppStorage("barCPU") var barCPU = false
    @AppStorage("barGPU") var barGPU = false
    @AppStorage("barMemory") var barMemory = false
    @AppStorage("barPRs") var barPRs = false
    @ObservedObject var login = LoginItem.shared
    @Environment(\.openWindow) var openWindow

    var body: some View {
        Toggle("Show in Menu Bar", isOn: Binding(get: { menuBarMode }, set: { on in
            menuBarMode = on
            AppDelegate.shared?.setMenuBar(on)
            if on {
                mainWindows().forEach { $0.orderOut(nil) }
                NSApp.setActivationPolicy(.accessory)
            } else {
                NSApp.setActivationPolicy(.regular)
                let windows = mainWindows()
                if windows.isEmpty { openWindow(id: "main") }  // only if the user closed it earlier
                windows.forEach { $0.makeKeyAndOrderFront(nil) }
                NSApp.activate(ignoringOtherApps: true)
            }
        }))
        Menu("Menu Bar Text") {
            Toggle("CPU", isOn: $barCPU)
            Toggle("GPU", isOn: $barGPU)
            Toggle("Memory", isOn: $barMemory)
            Toggle("Open PRs", isOn: $barPRs)
        }.disabled(!menuBarMode)
        Toggle("Always on Top", isOn: $onTop).disabled(menuBarMode)
        Toggle("Show System Stats", isOn: $showStats)
        Toggle(login.installed ? "Start at Login" : "Start at Login (install to Applications first)",
               isOn: Binding(get: { login.on }, set: { login.set($0) })).disabled(!login.installed)
        Picker("Refresh Every", selection: $refreshSeconds) {
            ForEach([5, 30, 60], id: \.self) { Text("\($0) sec").tag($0) }
        }
        Menu("Hidden Repos") {
            let hidden = lines(hiddenRaw).sorted()
            if hidden.isEmpty { Text("None (right-click a repo to hide it)") }
            ForEach(hidden, id: \.self) { repo in
                Button("Show \(repo)") { hiddenRaw = lines(hiddenRaw).filter { $0 != repo }.joined(separator: "\n") }
            }
            if !hidden.isEmpty { Divider(); Button("Show All") { hiddenRaw = "" } }
        }
    }
}

// Menu bar mode uses a plain AppKit status item + popover: SwiftUI's MenuBarExtra left its
// status button with no action, so clicks did nothing.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?
    @MainActor static var windowSeen = false
    var item: NSStatusItem?
    let popover = NSPopover()

    override init() { super.init(); AppDelegate.shared = self }

    // keep running with no window: menu bar mode hides it, and the user may close it
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ note: Notification) {
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ContentView(inMenuBar: true).frame(width: 580, height: 420))
        setMenuBar(UserDefaults.standard.bool(forKey: "menuBarMode"))
    }

    // the login item can be approved or removed in System Settings while the app runs
    func applicationDidBecomeActive(_ note: Notification) {
        LoginItem.shared.on = SMAppService.mainApp.status == .enabled
    }

    @MainActor func setMenuBar(_ on: Bool) {
        if on, item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            i.button?.image = NSImage(systemSymbolName: "checkmark.rectangle.stack", accessibilityDescription: "Git-R-Done")
            i.button?.target = self
            i.button?.action = #selector(togglePopover)
            i.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])  // default is left click only
            i.button?.imagePosition = .imageLeading
            i.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
            item = i
            updateBar()
        } else if !on, let i = item {
            popover.performClose(nil)
            NSStatusBar.system.removeStatusItem(i)
            item = nil
        }
    }

    // Called every 2s by Stats. Sets the title only when it changed: redrawing a menu bar item is costly.
    @MainActor func updateBar() {
        guard let button = item?.button else { return }
        let d = UserDefaults.standard, last = Stats.shared.samples.last, store = Store.shared
        let count = visiblePRs(store.prs, hidden: d.string(forKey: "hiddenRepos") ?? "", onlyMine: d.bool(forKey: "onlyMine")).count
        let text = barText([
            ("CPU", d.bool(forKey: "barCPU") ? percent(last?.cpu) : nil),
            ("GPU", d.bool(forKey: "barGPU") ? percent(last?.gpu) : nil),
            ("MEM", d.bool(forKey: "barMemory") ? percent(last?.memory) : nil),
            // "3!" means the last refresh failed, so the count may be out of date
            ("PR", d.bool(forKey: "barPRs") ? (store.loaded ? "\(count)" : "–") + (store.error == nil ? "" : "!") : nil),
        ])
        if button.title != text { button.title = text }
    }

    @objc func togglePopover() {
        guard let button = item?.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        NSApp.activate(ignoringOtherApps: true)  // accessory apps aren't active; the popover needs key focus
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
}

@main struct GitRDoneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
        if UserDefaults.standard.bool(forKey: "menuBarMode") { NSApplication.shared.setActivationPolicy(.accessory) }
        Notifier.shared.start()
        Store.shared.start()
        Stats.shared.start()
    }

    var body: some Scene {
        Window("Git-R-Done", id: "main") { ContentView() }
            .defaultSize(width: 580, height: 300)
            .defaultPosition(.bottomTrailing)
            .commands { CommandGroup(after: .toolbar) { AppMenuItems() } }
    }
}

func lines(_ s: String) -> [String] { s.split(separator: "\n").map(String.init) }

// precondition, not assert: assert is compiled out of the -O build
func selfTest() {
    let json = """
    [{"repo":"a/b","number":1,"title":"t","url":"u1","isDraft":false,"base":"main","author":"me","created":"2026-01-01T00:00:00Z","merge":"CLEAN","checks":"SUCCESS","unresolved":0,"mine":true,"method":"SQUASH"},
     {"repo":"a/b","number":2,"title":"t","url":"u2","isDraft":false,"base":"main","author":"me","created":"2026-01-01T00:00:00Z","merge":"CLEAN","checks":"FAILURE","failed":"test","review":"APPROVED","unresolved":2,"mine":false,"method":"MERGE"},
     {"repo":"a/b","number":3,"title":"t","url":"u3","isDraft":true,"base":"main","author":"me","created":"2026-01-01T00:00:00Z","merge":"CLEAN","checks":"NONE","unresolved":0,"mine":false,"method":"MERGE"},
     {"repo":"a/b","number":4,"title":"t","url":"u4","isDraft":false,"base":"main","author":"me","created":"2026-01-01T00:00:00Z","merge":"BEHIND","checks":"SUCCESS","unresolved":0,"mine":false,"method":"MERGE"}]
    """
    let prs = try! JSONDecoder().decode([PR].self, from: Data(json.utf8))
    precondition(prs[0].ready)
    precondition(!prs[1].ready && prs[1].blocker == "comments" && prs[1].failed == "test")
    precondition(!prs[2].ready && prs[2].blocker == "draft")
    precondition(!prs[3].ready && prs[3].blocker == "behind")
    let t0 = ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z")!
    precondition(ago("2026-01-01T00:00:00Z", now: t0.addingTimeInterval(90)) == "1m")
    precondition(ago("2026-01-01T00:00:00Z", now: t0.addingTimeInterval(3 * 86400)) == "3d")
    let review = { (id: String, state: String, mine: Bool) in
        try! JSONDecoder().decode(PR.self, from: Data(json.split(separator: "\n")[0].dropFirst().dropLast(2).appending(
            ",\"newReview\":{\"id\":\"\(id)\",\"state\":\"\(state)\",\"author\":\"bob\"}}").replacingOccurrences(of: "\"mine\":true", with: "\"mine\":\(mine)").utf8))
    }
    precondition(reviewNotice(old: prs[0], new: review("r1", "APPROVED", true)) == "bob approved")
    precondition(reviewNotice(old: review("r1", "APPROVED", true), new: review("r2", "CHANGES_REQUESTED", true)) == "bob requested changes")
    precondition(reviewNotice(old: review("r1", "APPROVED", true), new: review("r1", "APPROVED", true)) == nil)
    precondition(reviewNotice(old: prs[0], new: review("r1", "APPROVED", false)) == nil)
    precondition(reviewNotice(old: prs[0], new: review("r1", "DISMISSED", true)) == nil)
    precondition(visiblePRs(prs, hidden: "", onlyMine: true).count == 1 && visiblePRs(prs, hidden: "a/b", onlyMine: false).isEmpty)
    precondition(barText([("CPU", "9%"), ("GPU", "10%"), ("MEM", nil), ("PR", "3")]) == "CPU \u{2007}9%  GPU 10%  PR 3")
    let ticks = SystemReader.CPUTicks(busy: 100, total: 1000)
    precondition(cpuUsage(from: ticks, to: .init(busy: 150, total: 1100)) == 0.5)
    precondition(cpuUsage(from: ticks, to: ticks) == nil && cpuUsage(from: ticks, to: .init(busy: 5, total: 50)) == nil)
    precondition(chartSegments([(0, 0.1), (2, nil), (4, 0.2), (6, 0.3)]).map(\.count) == [1, 2])  // missing reading
    precondition(chartSegments([(0, 0.1), (2, 0.1), (60, 0.2), (62, 0.2)]).map(\.count) == [2, 2])  // sleep
    print("stats: cpu ticks \(SystemReader.cpuTicks() != nil), gpu \(percent(SystemReader.gpuUsage())), memory \(percent(Sample(time: 0, memoryUsed: SystemReader.memoryUsed()).memory))")
    let live = try! fetchPRs(try! searchQuery())  // exercises gh + jq + decode end to end
    print("selftest ok; live PRs: \(live.count), ready: \(live.filter(\.ready).count), mine: \(live.filter(\.mine).count), failing: \(live.compactMap(\.failed)), authors: \(Set(live.map(\.author)).sorted())")
    if let pr = live.first {
        let d = try! fetchDeploy("\(pr.repo)|\(pr.base)")
        print("deploy \(pr.repo)@\(pr.base): \(d.map { "\($0.name) \($0.status)/\($0.conclusion ?? "-") \(ago($0.updated)) ago" } ?? "none")")
    }
}
