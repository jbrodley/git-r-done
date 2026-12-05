import SwiftUI
import AppKit

struct PR: Identifiable, Decodable, Hashable {
    let repo: String, number: Int, title: String, url: String, isDraft: Bool
    let merge: String      // mergeStateStatus: CLEAN, BLOCKED, BEHIND, DIRTY, UNSTABLE, UNKNOWN...
    let checks: String     // SUCCESS, FAILURE, ERROR, PENDING, EXPECTED, NONE
    let unresolved: Int
    let mine: Bool  // authored by or assigned to me
    let method: String     // repo's default merge method for the viewer: MERGE, SQUASH, REBASE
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

// GraphQL flattened by gh's --jq into [PR]
let query = """
query($q: String!) { search(query: $q, type: ISSUE, first: 100) { nodes { ... on PullRequest {
  number title url isDraft mergeStateStatus viewerDidAuthor
  assignees(first: 10) { nodes { isViewer } }
  repository { nameWithOwner viewerDefaultMergeMethod }
  commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
  reviewThreads(first: 100) { nodes { isResolved } } } } } }
"""
let flatten = """
[.data.search.nodes[] | {repo: .repository.nameWithOwner, number, title, url, isDraft,
  merge: .mergeStateStatus, method: .repository.viewerDefaultMergeMethod,
  mine: (.viewerDidAuthor or any(.assignees.nodes[]; .isViewer)),
  checks: (.commits.nodes[0].commit.statusCheckRollup.state // "NONE"),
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

// Costs ~2 GraphQL points; nesting thread comments here made it ~102, too much to poll.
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

@MainActor final class Store: ObservableObject {
    @Published var prs: [PR] = []
    @Published var error: String?
    @Published var loading = false
    var q: String?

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
                case .success(let (q, prs)): self.q = q; self.prs = prs; self.error = nil
                case .failure(let e): self.error = e.localizedDescription
                }
            }
        }
    }

    func merge(_ pr: PR) {
        Task.detached {
            let result = Result { try gh(["pr", "merge", pr.url, "--\(pr.method.lowercased())"]) }
            await MainActor.run {
                if case .failure(let e) = result { self.error = "Merge failed: \(e.localizedDescription)" }
                self.refresh()
            }
        }
    }
}

func openInChrome(_ s: String) {
    guard let url = URL(string: s) else { return }
    if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    } else {
        NSWorkspace.shared.open(url)
    }
}

struct Row: View {
    let pr: PR
    let onMerge: () -> Void
    var body: some View {
        HStack(spacing: 6) {
            checkIcon
            VStack(alignment: .leading, spacing: 1) {
                Text(pr.title).lineLimit(1).font(.system(size: 14))
                Text("#\(pr.number)").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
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
                // custom style: system prominent buttons go grey whenever the window isn't key
                Button(action: onMerge) {
                    Text("Merge").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(Color.green, in: Capsule())
                }.buttonStyle(.plain)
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
}

struct ContentView: View {
    @StateObject var store = Store()
    @AppStorage("alwaysOnTop") var onTop = true
    @AppStorage("hiddenRepos") var hiddenRaw = ""  // newline-separated owner/name
    @State var pending: PR?
    @AppStorage("onlyMine") var onlyMine = false
    var visible: [PR] { let h = Set(lines(hiddenRaw)); return store.prs.filter { !h.contains($0.repo) && (!onlyMine || $0.mine) } }
    @AppStorage("refreshSeconds") var refreshSeconds = 30

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(visible.count) open PRs" + (visible.count < store.prs.count ? " (\(store.prs.count - visible.count) hidden)" : ""))
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer()
                Toggle("Mine", isOn: $onlyMine).toggleStyle(.button).controlSize(.small)
                    .help("Only PRs you authored or are assigned to")
                if store.loading { ProgressView().controlSize(.small) }
                Button { store.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).keyboardShortcut("r")
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            if let e = store.error {
                Text(e).font(.system(size: 13)).foregroundStyle(.red).lineLimit(3).padding(.horizontal, 8)
            }
            List {
                ForEach(Dictionary(grouping: visible, by: \.repo).sorted { $0.key < $1.key }, id: \.key) { repo, prs in
                    Section {
                        ForEach(prs) { pr in Row(pr: pr) { pending = pr }.contextMenu { hideButton(repo) } }
                    } header: {
                        Text(repo).contextMenu { hideButton(repo) }
                    }
                }
            }
                .listStyle(.plain)
        }
        .frame(minWidth: 280, minHeight: 120)
        .onAppear { store.refresh(); applyLevel() }
        .onChange(of: onTop) { applyLevel() }
        .task(id: refreshSeconds) {  // restarts when the interval changes
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(refreshSeconds))
                if !Task.isCancelled { store.refresh() }
            }
        }
        .confirmationDialog("Merge \(pending?.repo ?? "") #\(pending?.number ?? 0)?",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Merge (\(pending?.method.lowercased() ?? ""))") { if let pr = pending { store.merge(pr) } }
        } message: { Text(pending?.title ?? "") }
    }

    func hideButton(_ repo: String) -> some View {
        Button("Hide \(repo)") { hiddenRaw = (lines(hiddenRaw) + [repo]).joined(separator: "\n") }
    }

    func applyLevel() {
        DispatchQueue.main.async {
            NSApp.windows.forEach { $0.level = onTop ? .floating : .normal }
        }
    }
}

@main struct GitRDoneApp: App {
    @AppStorage("alwaysOnTop") var onTop = true
    @AppStorage("hiddenRepos") var hiddenRaw = ""
    @AppStorage("refreshSeconds") var refreshSeconds = 30

    init() {
        if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
    }

    var body: some Scene {
        Window("Git-R-Done", id: "main") { ContentView() }
            .defaultSize(width: 400, height: 300)
            .defaultPosition(.bottomTrailing)
            .commands {
                CommandGroup(after: .toolbar) {
                    Toggle("Always on Top", isOn: $onTop)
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
    }
}

func lines(_ s: String) -> [String] { s.split(separator: "\n").map(String.init) }

func selfTest() {
    let json = """
    [{"repo":"a/b","number":1,"title":"t","url":"u1","isDraft":false,"merge":"CLEAN","checks":"SUCCESS","unresolved":0,"mine":true,"method":"SQUASH"},
     {"repo":"a/b","number":2,"title":"t","url":"u2","isDraft":false,"merge":"CLEAN","checks":"SUCCESS","unresolved":2,"mine":false,"method":"MERGE"},
     {"repo":"a/b","number":3,"title":"t","url":"u3","isDraft":true,"merge":"CLEAN","checks":"NONE","unresolved":0,"mine":false,"method":"MERGE"}]
    """
    let prs = try! JSONDecoder().decode([PR].self, from: Data(json.utf8))
    assert(prs[0].ready)
    assert(!prs[1].ready && prs[1].blocker == "comments")
    assert(!prs[2].ready && prs[2].blocker == "draft")
    let live = try! fetchPRs(try! searchQuery())  // exercises gh + jq + decode end to end
    print("selftest ok; live PRs: \(live.count), ready: \(live.filter(\.ready).count), mine: \(live.filter(\.mine).count)")
}
