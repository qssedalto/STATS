import SwiftUI
import AppKit
import ServiceManagement

private struct BackupDay: Decodable, Identifiable {
    let day: String
    let bytes: Int64
    var id: String { day }
}

private struct Category: Decodable, Identifiable {
    let category: String
    let records: Int
    let total: Int64
    var id: String { category }
}

private struct DaySummary: Decodable {
    let categories: [Category]
    let saved_at: String
}

private enum InputNames {
    private static let mappings: [String: [String: String]] = {
        guard let url = Bundle.main.url(forResource: "InputNames", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: [String: String]].self, from: data)) ?? [:]
    }()

    static func category(_ raw: String) -> String {
        let extra = ["trackpad_contact_ms":"触控板接触时长", "pointer_click":"未识别设备点击", "pointer_scroll":"未识别设备滚动", "app_duration_ms":"应用使用时长", "app_event_activate":"应用切换", "char_daily_keypad":"数字小键盘", "physical_distance_um":"校准物理距离", "physical_distance_estimated_um":"估算物理距离", "raw_distance_mcount":"鼠标 HID 距离", "pointer_distance_mpt":"指针距离", "scroll_distance_mpt":"连续滚动距离", "scroll_distance_mline":"离散滚动距离"]
        if let title = extra[raw] { return title }
        return mappings["categoryLabels"]?[raw] ?? raw
    }

    static func name(_ raw: String, category: String) -> String {
        if category == "controller_button" { return raw }
        guard category == "shortcut" else { return mappings["nameLabels"]?[raw] ?? raw }
        let symbols = mappings["symbols"] ?? [:]
        var key = raw[...]
        var prefix = ""
        while let separator = key.firstIndex(of: "+"),
              let symbol = symbols[String(key[..<separator])] {
            prefix += symbol
            key = key[key.index(after: separator)...]
        }
        return prefix + (mappings["specialKeys"]?[String(key)] ?? String(key))
    }
}

private struct NameRanking: Decodable, Identifiable {
    let name: String
    let source: String
    let records: Int64
    let total: Int64
    var id: [String] { [name, source] }
}

private struct RecordDetail: Decodable {
    let recent: [StatisticRecord]
    let ranking: [NameRanking]
}

private struct StatisticRecord: Decodable {
    let time_ms: Int64
    let name: String
    let source: String
    let count: Int64
    let precision_ms: Int

    var timestamp: String {
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: Date(timeIntervalSince1970: Double(time_ms) / 1000))
    }
}

private struct RecordRequest: Identifiable {
    let day: String
    let category: String
    let live: Bool
    var id: String { day + "/" + category + "/" + String(live) }
}

private enum StatisticsTool {
    static func run(_ arguments: [String]) async throws -> Data {
        let script = Bundle.main.resourceURL!.appendingPathComponent("stats.py")
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/python3")
            process.arguments = [script.path] + arguments
            let output = Pipe()
            process.standardOutput = output
            let errors = Pipe()
            process.standardError = errors
            // Successful backup diagnostics must never contaminate JSON output.
            let errorTask = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let errorData = await errorTask.value
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "KeyCatStats", code: Int(process.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: String(decoding: errorData.isEmpty ? data : errorData, as: UTF8.self)])
            }
            return data
        }.value
    }

    static func decode<T: Decodable>(_ type: T.Type, _ arguments: [String]) async throws -> T {
        let data = try await run(arguments)
        return try JSONDecoder().decode(type, from: data)
    }
}

@main
struct KeyCatStatsApp: App {
    @NSApplicationDelegateAdaptor(StatsLifecycle.self) private var lifecycle
    var body: some Scene {
        WindowGroup("STATS 独立统计") {
            StatisticsView()
                .frame(minWidth: 760, minHeight: 460)
        }
    }
}

@MainActor
final class StatsLifecycle: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { StandaloneCapture.shared.start() }
    func applicationWillTerminate(_ notification: Notification) { StandaloneCapture.shared.stop() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct StatisticsView: View {
    @ObservedObject private var capture = StandaloneCapture.shared
    @State private var live = true
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var days: [BackupDay] = []
    @State private var selectedDay: String?
    @State private var summary: DaySummary?
    @State private var query = ""
    @State private var issue: String?
    @State private var isBackingUp = false
    @State private var recordRequest: RecordRequest?

    private var categories: [Category] {
        (summary?.categories ?? []).filter {
            query.isEmpty || $0.category.localizedCaseInsensitiveContains(query) ||
            InputNames.category($0.category).localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationSplitView {
            List(days, selection: $selectedDay) { day in
                VStack(alignment: .leading, spacing: 3) {
                    Text(day.day).font(.body.monospacedDigit())
                    Text(ByteCountFormatter.string(fromByteCount: day.bytes, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
                .tag(day.day)
            }
            .navigationTitle("统计日期")
            .navigationSplitViewColumnWidth(min: 160, ideal: 200)
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Toggle("独立采集", isOn: Binding(get: { capture.enabled }, set: { capture.setEnabled($0) }))
                    Text(capture.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Picker("数据来源", selection: $live) {
                        Text("本机实时库").tag(true)
                        Text("历史归档").tag(false)
                    }.pickerStyle(.segmented).frame(maxWidth: 240)
                }.padding(.horizontal)
                HStack {
                    Toggle("高级触控板采集", isOn: Binding(get: { capture.rawPadEnabled }, set: { capture.setRawPadEnabled($0) }))
                        .help("使用 macOS 私有多点触控接口；仅保存累计距离和手势，不保存触点坐标。")
                    Text(capture.rawPadStatus).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Toggle("登录时启动", isOn: Binding(get: { loginStatus == .enabled }, set: { value in
                        do {
                            if value { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch { issue = error.localizedDescription }
                        loginStatus = SMAppService.mainApp.status
                    }))
                    if loginStatus == .requiresApproval {
                        Button("系统设置") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }.padding(.horizontal)
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .padding(.horizontal)
                }
                if let selectedDay, let summary {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(selectedDay).font(.largeTitle.bold()).monospacedDigit()
                        Text((live ? "查询时间 " : "备份时间 ") + summary.saved_at)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)
                    Table(categories) {
                        TableColumn("类别") { row in
                            Button(InputNames.category(row.category)) {
                                recordRequest = RecordRequest(day: selectedDay, category: row.category, live: live)
                            }
                            .buttonStyle(.link)
                        }
                        TableColumn("记录数") { row in Text(row.records.formatted()).monospacedDigit() }
                        TableColumn("类别累计值") { row in Text(row.total.formatted()).monospacedDigit() }
                    }
                    .searchable(text: $query, prompt: "筛选统计类别")
                } else if selectedDay != nil && issue == nil {
                    ProgressView("正在读取当日摘要").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("没有可显示的统计", systemImage: "calendar",
                                           description: Text("选择一个备份日期，或点击「立即备份」。"))
                }
            }
            .padding(.top)
        }
        .toolbar {
            Button("刷新", systemImage: "arrow.clockwise") {
                Task { await refresh(); await loadDay() }
            }
            .disabled(isBackingUp)
            Button(isBackingUp ? "正在备份…" : "立即备份", systemImage: "externaldrive.badge.plus") {
                isBackingUp = true
                issue = nil
                Task {
                    do {
                        _ = try await StatisticsTool.run(["backup"])
                        await refresh()
                        await loadDay()
                    } catch {
                        issue = error.localizedDescription
                    }
                    isBackingUp = false
                }
            }
            .disabled(isBackingUp)
        }
        .sheet(item: $recordRequest) { RecordView(request: $0) }
        .task(id: live) { selectedDay = nil; summary = nil; await refresh(); await loadDay() }
        .task(id: selectedDay) { await loadDay() }
    }

    private func refresh() async {
        issue = nil
        do {
            let mode = live
            let result = try await StatisticsTool.decode([BackupDay].self, (mode ? ["--live"] : []) + ["days"])
            guard mode == live, !Task.isCancelled else { return }
            days = result
            if !days.contains(where: { $0.day == selectedDay }) {
                selectedDay = days.first?.day
            }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func loadDay() async {
        summary = nil
        guard let day = selectedDay else { return }
        do {
            let mode = live
            let result = try await StatisticsTool.decode(DaySummary.self, (mode ? ["--live"] : []) + ["summary", day])
            if selectedDay == day && mode == live && !Task.isCancelled { summary = result }
        } catch {
            if selectedDay == day && !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

private struct RecordView: View {
    @Environment(\.dismiss) private var dismiss
    let request: RecordRequest
    @State private var detail: RecordDetail?
    @State private var tab = "ranking"
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(InputNames.category(request.category)).font(.title2.bold())
                    Text(request.day + " · 上海时间").foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let detail {
                Picker("视图", selection: $tab) {
                    Text("当日排行").tag("ranking")
                    Text("最近 100 条").tag("recent")
                }
                .pickerStyle(.segmented)
                if tab == "ranking" {
                    Table(detail.ranking) {
                        TableColumn("按键或操作") { row in
                            Text(InputNames.name(row.name, category: request.category)).help(row.name)
                        }
                        TableColumn("原始名称", value: \.name)
                        TableColumn("来源", value: \.source)
                        TableColumn("累计值") { Text($0.total.formatted()).monospacedDigit() }.width(85)
                    }
                } else {
                    Table(Array(detail.recent.enumerated()).map { RecordRow(id: $0.offset, record: $0.element) }) {
                        TableColumn("时间") { Text($0.record.timestamp).monospacedDigit() }.width(100)
                        TableColumn("名称") {
                            Text(InputNames.name($0.record.name, category: request.category)).help($0.record.name)
                        }
                        TableColumn("来源") { Text($0.record.source) }
                        TableColumn("计数") { Text($0.record.count.formatted()).monospacedDigit() }.width(65)
                        TableColumn("精度 (ms)") { Text($0.record.precision_ms.formatted()) }.width(85)
                    }
                }
            } else if let issue {
                ContentUnavailableView("无法读取记录", systemImage: "exclamationmark.triangle",
                                       description: Text(issue))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding()
        .frame(width: 780, height: 480)
        .task {
            do {
                detail = try await StatisticsTool.decode(RecordDetail.self,
                    (request.live ? ["--live"] : []) + ["records", request.day, "--", request.category])
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

private struct RecordRow: Identifiable {
    let id: Int
    let record: StatisticRecord
}
