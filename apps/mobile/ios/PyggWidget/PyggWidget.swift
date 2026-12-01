import SwiftUI
import WidgetKit

// Pygg Sync home-screen widgets for iOS.
//
// iOS widgets cannot page or scroll themselves, so instead of one widget with
// two pages there are two widgets, Tasks and Usage. Put both in a Smart Stack
// (drop one onto the other) and swipe between them, as on Android.
//
// Both read the snapshot the app saves (lib/core/home_widget_sync.dart) from
// the shared App Group, and mirror the Android widget's rules
// (android/.../widget/WidgetModel.kt): the snapshot's age is always shown, a
// snapshot older than 15 minutes no longer says what is running, and an old
// usage reading shows as unknown, never as a number.

let appGroup = "group.vn.inviv.pyggsync"
let snapshotKey = "pygg_widget_snapshot"
let staleAfter: TimeInterval = 15 * 60

// MARK: - Snapshot (written by the app)

struct Snapshot: Decodable {
    struct TaskItem: Decodable {
        let title: String
        let agentLabel: String?
        let status: String
        let activity: String?
        let pc: String?
    }
    struct Window: Decodable {
        let label: String
        let used: Int
        let resetsAt: Double?
    }
    struct Usage: Decodable {
        let label: String
        let observedAt: Double
        let windows: [Window]
    }
    let v: Int
    let state: String
    let at: Double
    let pcs: Int?
    let online: Int?
    let running: Int?
    let waiting: Int?
    let total: Int?
    let locked: Int?
    let tasks: [TaskItem]?
    let usage: [Usage]?

    var savedAt: Date { Date(timeIntervalSince1970: at / 1000) }

    static func load() -> Snapshot? {
        guard let raw = UserDefaults(suiteName: appGroup)?.string(forKey: snapshotKey),
              let data = raw.data(using: .utf8),
              let s = try? JSONDecoder().decode(Snapshot.self, from: data), s.v == 1 else { return nil }
        return s
    }
}

// MARK: - What a widget shows

enum Tone {
    case ink, muted, running, waiting, failed
    var color: Color {
        switch self {
        case .ink: return .primary
        case .muted: return .secondary
        case .running: return Color("Running")
        case .waiting: return Color("Waiting")
        case .failed: return Color("Failed")
        }
    }
}

struct Row: Identifiable {
    let id = UUID()
    let title: String
    let value: String
    let tone: Tone
    let detail: String
}

struct Card {
    let title: String
    let headline: String
    let tone: Tone
    let sub: String
    /// Usage bar: fill 0...1 and colour; nil when there is no current reading.
    let bar: (Double, Tone)?
    let rows: [Row]
    let extra: Int
    let link: String
}

private let statusLabel = [
    "running": "Running", "waiting_approval": "Needs approval", "waiting_input": "Needs input",
    "rate_limited": "Rate limited", "failed": "Failed", "interrupted": "Interrupted",
]

private func statusTone(_ s: String) -> Tone {
    switch s {
    case "running": return .running
    case "waiting_approval", "waiting_input", "rate_limited": return .waiting
    case "failed": return .failed
    default: return .muted
    }
}

func ago(_ date: Date, now: Date) -> String {
    let d = now.timeIntervalSince(date)
    if d < 60 { return "just now" }
    if d < 3600 { return "\(Int(d / 60))m ago" }
    if d < 86400 { return "\(Int(d / 3600))h ago" }
    return date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
}

private func notReady(_ s: Snapshot?, title: String, link: String) -> Card? {
    switch s?.state {
    case nil: return Card(title: title, headline: "Open Pygg Sync", tone: .ink, sub: "The widget fills in once the app has loaded.", bar: nil, rows: [], extra: 0, link: "/")
    case "not_paired": return Card(title: title, headline: "Not paired", tone: .ink, sub: "Pair this phone with a PC in the app.", bar: nil, rows: [], extra: 0, link: "/settings")
    case "error": return Card(title: title, headline: "Relay unreachable", tone: .muted, sub: "Check the connection in the app.", bar: nil, rows: [], extra: 0, link: link)
    case "ok": return nil
    default: return Card(title: title, headline: "Loading", tone: .muted, sub: "", bar: nil, rows: [], extra: 0, link: link)
    }
}

func tasksCard(_ s: Snapshot?, now: Date) -> Card {
    if let c = notReady(s, title: "Tasks", link: "/sessions") { return c }
    let s = s!
    let stale = now.timeIntervalSince(s.savedAt) >= staleAfter
    let pcs = s.pcs ?? 0, online = s.online ?? 0, running = s.running ?? 0, waiting = s.waiting ?? 0, locked = s.locked ?? 0
    let rows = (s.tasks ?? []).map { t -> Row in
        let detail = [t.agentLabel, t.activity.map { "Using \($0)" } ?? (pcs > 1 ? t.pc : nil)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return Row(title: t.title, value: statusLabel[t.status] ?? t.status, tone: stale ? .muted : statusTone(t.status), detail: detail)
    }
    let headline: String, tone: Tone
    if stale { (headline, tone) = ("Status unknown", .muted) }
    else if waiting > 0 { (headline, tone) = ("\(waiting) need\(waiting == 1 ? "s" : "") you", .waiting) }
    else if running > 0 { (headline, tone) = ("\(running) running", .running) }
    else if pcs == 0 { (headline, tone) = ("No PC yet", .ink) }
    else if locked > 0 && rows.isEmpty { (headline, tone) = ("Locked", .muted) }
    else { (headline, tone) = (rows.isEmpty ? "No active tasks" : "Nothing running", .ink) }
    let sub: String
    if stale { sub = "Last seen: " + (waiting > 0 ? "\(waiting) needed you" : running > 0 ? "\(running) running" : "nothing running") }
    else if pcs == 0 { sub = "Install Pygg Sync on a PC." }
    else if locked > 0 && rows.isEmpty { sub = "Verify this phone in the app to see tasks." }
    else if online < pcs { sub = online == 0 ? (pcs == 1 ? "PC offline" : "Every PC offline") : "\(pcs - online) of \(pcs) PCs offline" }
    else { sub = rows.first.map { "\($0.title) · \($0.value)" } ?? "On \(pcs == 1 ? "1 PC" : "\(pcs) PCs")" }
    return Card(title: "Tasks", headline: headline, tone: tone, sub: sub, bar: nil, rows: rows,
                extra: max(0, (s.total ?? rows.count) - rows.count), link: "/sessions")
}

private func usedTone(_ used: Int) -> Tone { used >= 90 ? .failed : used >= 70 ? .waiting : .ink }

private func resetText(_ used: Int, _ resetsAt: Double?, now: Date) -> String {
    let at = resetsAt.map { Date(timeIntervalSince1970: $0 / 1000) }
    if used > 100 { return at.map { "over · resets \(clock($0, now: now))" } ?? "over the limit" }
    guard let at else { return "\(100 - used)% left" }
    if at < now { return "reset time passed" }
    return "resets \(clock(at, now: now))"
}

private func clock(_ at: Date, now: Date) -> String {
    if Calendar.current.isDate(at, inSameDayAs: now) { return at.formatted(.dateTime.hour().minute()) }
    if at.timeIntervalSince(now) < 6 * 86400 { return at.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
    return at.formatted(.dateTime.day().month(.abbreviated))
}

/// The headline is the main provider's fullest current window. The main
/// provider is the first in the snapshot (Claude Code, then Codex, then the
/// rest, as on the Usage page), so a fresh Cursor reading never stands in
/// for a stale Claude Code one.
func usageCard(_ s: Snapshot?, now: Date) -> Card {
    if let c = notReady(s, title: "Usage", link: "/usage") { return c }
    struct Reading { let provider, window: String; let used: Int; let resetsAt: Double?; let observedAt: Date; let fresh: Bool }
    let byProvider: [[Reading]] = (s!.usage ?? []).map { p in
        let observed = Date(timeIntervalSince1970: p.observedAt / 1000)
        let age = now.timeIntervalSince(observed)
        let fresh = age >= -30 && age < staleAfter
        return p.windows.map { Reading(provider: p.label, window: $0.label, used: $0.used, resetsAt: $0.resetsAt, observedAt: observed, fresh: fresh) }
            .sorted { ($0.used, -($0.resetsAt ?? .greatestFiniteMagnitude)) > ($1.used, -($1.resetsAt ?? .greatestFiniteMagnitude)) }
    }.filter { !$0.isEmpty }
    guard let primary = byProvider.first, let top = primary.first else {
        return Card(title: "Usage", headline: "No usage yet", tone: .ink, sub: "Use Claude Code or Codex on a PC.", bar: nil, rows: [], extra: 0, link: "/usage")
    }
    let others = Array(primary.dropFirst()) + byProvider.dropFirst().flatMap { $0 }
    let rows = others.map { r in
        Row(title: "\(r.provider) · \(r.window)", value: r.fresh ? "\(r.used)%" : "Unknown", tone: r.fresh ? usedTone(r.used) : .muted,
            detail: r.fresh ? resetText(r.used, r.resetsAt, now: now) : "Reading \(ago(r.observedAt, now: now))")
    }
    let id = "\(top.provider) · \(top.window)"
    if !top.fresh {
        return Card(title: "Usage", headline: "Usage unknown", tone: .muted, sub: "Last \(top.used)% · \(id) · \(ago(top.observedAt, now: now))", bar: nil, rows: rows, extra: 0, link: "/usage")
    }
    let barTone: Tone = top.used >= 90 ? .failed : top.used >= 70 ? .waiting : .muted
    return Card(title: "Usage", headline: "\(top.used)%", tone: usedTone(top.used),
                sub: "\(id) · \(resetText(top.used, top.resetsAt, now: now))",
                bar: (min(1, max(0, Double(top.used) / 100)), barTone), rows: rows, extra: 0, link: "/usage")
}

// MARK: - Timeline

struct Entry: TimelineEntry {
    let date: Date
    let snapshot: Snapshot?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), snapshot: nil) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: Date(), snapshot: Snapshot.load()))
    }
    /// The data only changes when the app saves a snapshot (which reloads the
    /// timelines); the entries just re-age the labels and turn the card to
    /// "unknown" once the snapshot passes 15 minutes.
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let snapshot = Snapshot.load()
        let now = Date()
        // Re-age every few minutes, plus exactly when the snapshot and each
        // usage reading pass 15 minutes, so nothing looks live for too long.
        var dates = [0, 5, 10, 20, 30, 45, 60].map { now.addingTimeInterval(Double($0) * 60) }
        if let s = snapshot {
            dates.append(s.savedAt.addingTimeInterval(staleAfter))
            dates += (s.usage ?? []).map { Date(timeIntervalSince1970: $0.observedAt / 1000).addingTimeInterval(staleAfter) }
        }
        let entries = Set(dates.filter { $0 >= now && $0 <= now.addingTimeInterval(3600) }).sorted()
            .map { Entry(date: $0, snapshot: snapshot) }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600))))
    }
}

// MARK: - Views

struct CardView: View {
    let card: Card
    let entry: Entry
    @Environment(\.widgetFamily) var family

    var body: some View {
        let small = family == .systemSmall
        let maxRows = small ? 0 : (card.bar == nil ? 2 : 1)
        let shown = Array(card.rows.prefix(maxRows))
        let more = card.rows.count - shown.count + card.extra
        VStack(alignment: .leading, spacing: 0) {
            Text(card.title.uppercased())
                .font(.system(size: 11, weight: .semibold)).tracking(0.8)
                .foregroundStyle(.secondary)
            Text(card.headline)
                .font(.system(size: card.headline.count > 12 ? 20 : 26, weight: .bold, design: card.headline.hasSuffix("%") ? .monospaced : .default))
                .foregroundStyle(card.tone.color)
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(.top, 2)
            if !card.sub.isEmpty && !(shown.first.map { card.sub == "\($0.title) · \($0.value)" } ?? false) {
                Text(card.sub).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(small ? 2 : 1)
            }
            if let bar = card.bar {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.2))
                        Capsule().fill(bar.1.color).frame(width: g.size.width * bar.0)
                    }
                }
                .frame(height: 6).padding(.top, 8)
                .accessibilityLabel("\(card.headline) used")
            }
            ForEach(shown) { row in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        Text(row.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                        Text(row.value).font(.system(size: 12, weight: .semibold)).foregroundStyle(row.tone.color).lineLimit(1)
                    }
                    if !row.detail.isEmpty {
                        Text(row.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.top, 8)
            }
            Spacer(minLength: 0)
            HStack {
                Text(entry.snapshot.map { (small ? "" : "Updated ") + ago($0.savedAt, now: entry.date) } ?? "")
                Spacer(minLength: 4)
                if more > 0 && !small { Text("+\(more) more") }
            }
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // `?homeWidget` lets the home_widget plugin hand the link to the app.
        .widgetURL(URL(string: "pyggsync://widget\(card.link)?homeWidget"))
        .widgetBackground(Color("WidgetBackground"))
    }
}

extension View {
    /// iOS 17 wants the background as a container background (and pads for
    /// us); earlier versions draw it and pad by hand.
    @ViewBuilder func widgetBackground(_ color: Color) -> some View {
        if #available(iOS 17.0, *) {
            containerBackground(color, for: .widget)
        } else {
            padding(16).background(color)
        }
    }
}

// MARK: - Widgets

struct TasksWidget: Widget {
    // Must match iosTasksKind in lib/core/home_widget_sync.dart.
    let kind = "PyggTasksWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: Provider()) { entry in
            CardView(card: tasksCard(entry.snapshot, now: entry.date), entry: entry)
        }
        .configurationDisplayName("Pygg tasks")
        .description("What needs you and what is running. Stack it with Pygg usage to swipe between them.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct UsageWidget: Widget {
    // Must match iosUsageKind in lib/core/home_widget_sync.dart.
    let kind = "PyggUsageWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: Provider()) { entry in
            CardView(card: usageCard(entry.snapshot, now: entry.date), entry: entry)
        }
        .configurationDisplayName("Pygg usage")
        .description("How full your agents' usage limits are. Stack it with Pygg tasks to swipe between them.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct PyggWidgets: WidgetBundle {
    var body: some Widget {
        TasksWidget()
        UsageWidget()
    }
}
