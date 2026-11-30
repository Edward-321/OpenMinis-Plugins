import Foundation
import SwiftUI

// Native iOS port of the fused-agent's deterministic router and three local
// dry-run planners. This file intentionally has no browser, Host, network,
// shell, file-opening, or system-action execution path.
private enum FusedPlanCore {
    private struct Rule {
        let id: String
        let groups: [[String]]
        let actions: [String]
        let effects: [String]
        let confirm: Bool
    }

    private static let rules: [Rule] = [
        Rule(id: "apelin-build", groups: [["apelin"], ["构建", "build"]], actions: ["构建", "build"], effects: ["executes_commands", "writes_files"], confirm: true),
        Rule(id: "claude-code.file-workspace", groups: [["swift", "文件", "代码"], ["工作区", "workspace"], ["diff", "修改", "编辑"]], actions: ["修改", "编辑", "diff"], effects: ["reads_user_data"], confirm: false),
        Rule(id: "claude-code.file-workspace", groups: [["文件"], ["修改", "编辑"]], actions: ["修改", "编辑"], effects: ["reads_user_data", "writes_files"], confirm: true),
        Rule(id: "minis.mcp_client_and_local_daemon", groups: [["mcp"], ["列出", "查看", "list"], ["服务", "server"]], actions: ["列出", "查看", "list"], effects: ["reads_user_data"], confirm: false),
        Rule(id: "minis.mcp_client_and_local_daemon", groups: [["mcp"], ["调用", "call"]], actions: ["调用", "call"], effects: ["network_request", "executes_commands"], confirm: true),
        Rule(id: "dshgo.reminders", groups: [["提醒", "reminder"], ["创建", "新增", "add"]], actions: ["创建", "新增", "add"], effects: ["system_control"], confirm: true),
        Rule(id: "dshgo.contacts", groups: [["通讯录", "联系人", "contact"], ["搜索", "查找", "search"]], actions: ["搜索", "查找", "search"], effects: ["reads_user_data"], confirm: true),
        Rule(id: "mt-agent-coding-agent-runtime", groups: [["mt-agent"], ["app-server", "编码任务", "coding task"]], actions: ["运行", "编码任务", "app-server"], effects: ["network_request", "executes_commands"], confirm: true),
        Rule(id: "minis.share_extension_intake", groups: [["分享菜单", "系统分享", "share sheet"], ["minis"], ["文本文件", "文件", "内容"]], actions: ["送入", "分享", "share"], effects: ["reads_user_data", "writes_files"], confirm: true),
        Rule(id: "dshgo.browser_dom_tools", groups: [["浏览器", "browser", "dsh go"], ["网页", "网站", "web page"], ["点击", "查看", "click", "read"]], actions: ["点击", "click", "打开", "open"], effects: ["network_request", "reads_user_data", "system_control"], confirm: true),
        Rule(id: "dshgo.photos_ocr", groups: [["ocr"], ["图片", "照片", "图像", "image"]], actions: ["ocr", "识别"], effects: ["reads_user_data"], confirm: true),
        Rule(id: "apelin-package-device-ops", groups: [["安装到设备", "安装", "卸载", "respring"]], actions: ["安装", "卸载", "respring"], effects: ["executes_commands", "system_control"], confirm: true),
        Rule(id: "mt-agent-memory-helpers", groups: [["memory://"], ["读取", "引用", "read"]], actions: ["读取", "read"], effects: ["reads_user_data"], confirm: true),
        Rule(id: "claude-code.provider-auth-network", groups: [["claude code"], ["api key"], ["外部模型", "external model", "访问"]], actions: ["访问", "调用", "使用"], effects: ["network_request"], confirm: true),
        Rule(id: "claude-code.cli-coding-agent", groups: [["模型"], ["分析项目", "分析工程"]], actions: ["分析项目", "分析工程"], effects: ["network_request", "reads_user_data"], confirm: true),
        Rule(id: "apelin-git-distribution-feedback", groups: [["远端仓库", "远端", "remote"], ["提交", "push", "推送"]], actions: ["提交", "push", "推送"], effects: ["network_request", "writes_files"], confirm: true)
    ]
    private static let negators = ["不要", "不需要", "无需", "禁止", "别"]
    private static let connected = ["minis.open_preview_router", "dshgo.browser_dom_tools", "cap.ask_user"]
    private static let cardEffects: [String: Set<String>] = [
        "apelin-build": ["executes_commands", "reads_user_data", "writes_files"],
        "claude-code.file-workspace": ["reads_user_data", "writes_files"],
        "minis.mcp_client_and_local_daemon": ["executes_commands", "network_request", "reads_user_data", "writes_files"],
        "dshgo.reminders": ["reads_user_data", "system_control"],
        "dshgo.contacts": ["reads_user_data", "system_control"],
        "mt-agent-coding-agent-runtime": ["executes_commands", "network_request", "sends_message", "writes_files"],
        "minis.share_extension_intake": ["reads_user_data", "writes_files"],
        "dshgo.browser_dom_tools": ["network_request", "reads_user_data", "system_control"],
        "dshgo.photos_ocr": ["reads_user_data"],
        "apelin-package-device-ops": ["executes_commands", "system_control", "writes_files"],
        "mt-agent-memory-helpers": ["reads_user_data"],
        "claude-code.provider-auth-network": ["network_request", "sends_message"],
        "claude-code.cli-coding-agent": ["executes_commands", "network_request", "reads_user_data", "writes_files"],
        "apelin-git-distribution-feedback": ["network_request", "sends_message", "writes_files"]
    ]

    struct Plan: Codable, Identifiable {
        var id = UUID()
        var status: String
        var capability: String
        var task: String
        var candidateMatches: [String]
        var actions: [String]
        var requiresConfirmation: Bool
        var missing: [String]
        var unsupported: [String]
        var confidence: Double
        var details: [String]
        var sideEffectsObserved: [String] = []
        var executionStatus = "NOT_PERFORMED"
        var runtimeStatus = "NOT RUN"
        var createdAt = Date()

        var resultText: String {
            let body = [
                "结果：\(status)", "能力：\(capability)",
                "候选：\(candidateMatches.isEmpty ? "无" : candidateMatches.joined(separator: ", "))",
                "拟议风险：\(actions.isEmpty ? "无" : actions.joined(separator: ", "))",
                "需要确认：\(requiresConfirmation ? "是" : "否")",
                "缺少：\(missing.isEmpty ? "无" : missing.joined(separator: ", "))",
                "不支持：\(unsupported.isEmpty ? "无" : unsupported.joined(separator: ", "))",
                "置信度：\(String(format: "%.2f", confidence))",
                "详情：\(details.isEmpty ? "无" : details.joined(separator: "; "))",
                "实际副作用：[]", "执行状态：NOT_PERFORMED", "源运行时：NOT RUN"
            ]
            return body.joined(separator: "\n")
        }
    }

    static func route(_ input: String) -> (id: String, effects: [String], confirm: Bool, candidates: [String], missing: [String], unsupported: [String], question: String, confidence: Double) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = text.lowercased(with: Locale(identifier: "en_US_POSIX"))
        var matches: [Rule] = []
        var seen = Set<String>()
        for rule in rules {
            let groupsMatch = rule.groups.allSatisfy { group in group.contains { normalized.contains($0.lowercased(with: Locale(identifier: "en_US_POSIX"))) } }
            guard groupsMatch else { continue }
            let negated = rule.actions.contains { action in
                negators.contains { neg in
                    let pattern = NSRegularExpression.escapedPattern(for: neg) + "[^\\n，。；,;]{0,6}" + NSRegularExpression.escapedPattern(for: action)
                    return normalized.range(of: pattern, options: .regularExpression) != nil
                }
            }
            if !negated && seen.insert(rule.id).inserted { matches.append(rule) }
        }
        if matches.count == 1, let match = matches.first {
            if !Set(match.effects).isSubset(of: cardEffects[match.id] ?? []) {
                return ("cap.ask_user", [], false, [match.id], ["risk_profile_mismatch"], [], "请拆分任务或补充明确目标。", 1.0)
            }
            return (match.id, match.effects, match.confirm, [match.id], [], [], "", 0.85)
        }
        var missing: [String]
        if text.isEmpty { missing = ["goal_or_task"] }
        else if ["没有提供文本", "未提供文本", "没有给文本", "no source text"].contains(where: { normalized.contains($0) }) { missing = ["source_text_or_file"] }
        else if matches.count > 1 { missing = ["choose_one_goal_or_split_steps"] }
        else { missing = ["supported_goal_or_required_context"] }
        let ids = matches.map(\.id)
        let question = matches.count > 1 ? "这个请求涉及多个步骤，请先选一个目标或拆分任务。" : "请补充要处理的目标和必要材料。"
        return ("cap.ask_user", [], false, ids, missing, ids.count > 3 ? ["candidate_choice_limit_is_three"] : [], question, matches.count > 1 ? 0.95 : 0.65)
    }

    static func makePlan(task: String, payloadText: String, plannerMode: String) -> Plan {
        let text = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 65_536 else {
            return Plan(status: "REJECTED", capability: "cap.ask_user", task: text, candidateMatches: [], actions: [], requiresConfirmation: false, missing: text.isEmpty ? ["text"] : [], unsupported: text.isEmpty ? [] : ["input_too_large"], confidence: 1, details: ["请输入非空任务，且不超过 65536 UTF-8 字节。"])
        }
        let routed = route(text)
        let direct = plannerMode != "auto"
        let capability = direct ? plannerMode : routed.id
        if !direct && capability == "cap.ask_user" {
            return Plan(status: "AWAITING_USER", capability: capability, task: text, candidateMatches: routed.candidates, actions: [], requiresConfirmation: false, missing: routed.missing, unsupported: routed.unsupported, confidence: routed.confidence, details: [routed.question])
        }
        let routeEffects = direct ? (capability == "cap.ask_user" ? [] : capability == "minis.open_preview_router" ? ["network_request", "reads_user_data"] : ["network_request", "reads_user_data", "system_control"]) : routed.effects
        let routeConfirm = direct ? capability != "cap.ask_user" : routed.confirm
        guard connected.contains(capability) else {
            return Plan(status: "AWAITING_USER", capability: "cap.ask_user", task: text, candidateMatches: [capability], actions: [], requiresConfirmation: false, missing: ["choose_supported_local_capability"], unsupported: ["capability_not_connected"], confidence: 0.65, details: ["该能力只有静态候选卡，没有接入本地规划器。已连接：" + connected.joined(separator: ", ")])
        }
        guard !payloadText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Plan(status: "AWAITING_USER", capability: "cap.ask_user", task: text, candidateMatches: [capability], actions: [], requiresConfirmation: false, missing: ["payload:" + capability], unsupported: [], confidence: 0.65, details: ["请提供该本地 planner 的结构化 JSON 参数；不会推断缺失值。"])
        }
        guard payloadText.utf8.count <= 65_536,
              let data = payloadText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let payload = object as? [String: Any] else {
            return rejected(text, capability, "invalid_json_or_payload_object")
        }
        let output: (String, [String], [String], Double, [String])
        switch capability {
        case "minis.open_preview_router": output = preview(payload)
        case "dshgo.browser_dom_tools": output = browser(payload)
        default: output = ask(payload)
        }
        let status = !output.1.isEmpty || !output.2.isEmpty ? "PLANNED_WITH_GAPS" : (capability == "cap.ask_user" ? "AWAITING_USER" : "PLANNED")
        return Plan(status: status, capability: capability, task: text, candidateMatches: direct ? [capability] : [capability], actions: routeEffects, requiresConfirmation: routeConfirm, missing: output.1, unsupported: output.2, confidence: output.3, details: output.4)
    }

    private static func rejected(_ task: String, _ capability: String, _ reason: String) -> Plan {
        Plan(status: "REJECTED", capability: capability, task: task, candidateMatches: [capability], actions: [], requiresConfirmation: false, missing: [], unsupported: [reason], confidence: 1, details: [])
    }

    private static func preview(_ payload: [String: Any]) -> (String, [String], [String], Double, [String]) {
        guard Set(payload.keys).isSubset(of: ["target"]) else { return ("", [], ["unexpected_fields"], 1, []) }
        guard let raw = payload["target"] else { return ("", ["target"], [], 0, []) }
        guard let target = raw as? String else { return ("", [], ["target_must_be_string"], 1, []) }
        let value = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return ("", ["target"], [], 0, []) }
        guard value.utf8.count <= 4096, !value.contains("\0") else { return ("", [], ["invalid_target"], 1, []) }
        guard let c = URLComponents(string: value) else { return ("", [], ["malformed_target"], 1, []) }
        let scheme = (c.scheme ?? "").lowercased()
        if scheme == "http" || scheme == "https" {
            guard c.host != nil, c.user == nil, c.password == nil else { return ("", [], [c.user != nil || c.password != nil ? "embedded_credentials" : "malformed_http_url"], 1, []) }
            return ("", [], [], 0.8, ["类型：browser", "动作：host_preview_dry_run", "目标已隐藏", "Host destination policy：NOT_CHECKED", "将导航但不会执行"])
        }
        if scheme == "about", !c.path.isEmpty { return ("", [], [], 0.8, ["类型：browser_internal", "目标已隐藏", "将导航但不会执行"]) }
        if scheme == "minis" {
            guard let host = c.host, !host.isEmpty, c.user == nil, c.password == nil else { return ("", [], ["empty_minis_resource"], 1, []) }
            guard !unsafePath(c.percentEncodedPath) else { return ("", [], ["path_traversal"], 1, []) }
            return ("", [], [], 0.8, ["类型：minis_resource", "目标已隐藏", "资源授权：NOT_CHECKED", "不会打开资源"])
        }
        if scheme.isEmpty, value.hasPrefix("/var/minis/") {
            guard value != "/var/minis/" else { return ("", [], ["empty_minis_path"], 1, []) }
            guard !unsafePath(String(value.dropFirst("/var/minis/".count))) else { return ("", [], ["path_traversal"], 1, []) }
            return ("", [], [], 0.8, ["类型：local_resource", "目标已隐藏", "资源授权：NOT_CHECKED", "不会预览资源"])
        }
        return ("", [], ["unsupported_target_kind"], 1, [])
    }

    private static func unsafePath(_ path: String) -> Bool {
        var decoded = path
        for _ in 0..<3 { decoded = decoded.removingPercentEncoding ?? decoded }
        return decoded.contains("\0") || decoded.contains("\\") || decoded.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == "." || $0 == ".." }
    }

    private static func browser(_ payload: [String: Any]) -> (String, [String], [String], Double, [String]) {
        guard Set(payload.keys).isSubset(of: ["request"]) else { return ("", [], ["unexpected_fields"], 1, []) }
        guard let raw = payload["request"] else { return ("", ["request"], [], 0, []) }
        guard let req = raw as? [String: Any] else { return ("", [], ["request_must_be_object"], 1, []) }
        guard let rawTool = req["tool"] else { return ("", ["request.tool"], [], 0, []) }
        guard let name = rawTool as? String, !name.isEmpty else { return ("", [], ["tool_must_be_nonempty_string"], 1, []) }
        let tool = name.hasPrefix("mcp__browser__") ? String(name.dropFirst("mcp__browser__".count)) : name
        let tools: Set<String> = ["open", "read", "screenshot", "back", "close", "handoff", "click", "fill", "select", "scroll", "press"]
        guard tools.contains(tool) else { return ("", [], ["unsupported_browser_tool"], 1, []) }
        let args: [String: Any]
        if let rawArgs = req["arguments"] {
            guard let parsed = rawArgs as? [String: Any] else { return ("", [], ["arguments_must_be_object"], 1, []) }
            args = parsed
        } else {
            args = [:]
        }
        let required: [String: Set<String>] = ["open":["url"],"read":[],"screenshot":[],"back":[],"close":[],"handoff":[],"click":["ref","epoch"],"fill":["ref","epoch","text"],"select":["ref","epoch","text"],"scroll":["ref","epoch","direction"],"press":["ref","epoch","key"]]
        let allowed: [String: Set<String>] = ["open":["url"],"read":["maxBytes"],"screenshot":[],"back":[],"close":[],"handoff":["text"],"click":["ref","epoch"],"fill":["ref","epoch","text"],"select":["ref","epoch","text"],"scroll":["ref","epoch","direction"],"press":["ref","epoch","key"]]
        let absent = (required[tool] ?? []).subtracting(args.keys)
        if !absent.isEmpty { return ("", absent.sorted().map { "request.arguments." + $0 }, [], 0, []) }
        guard Set(args.keys).isSubset(of: allowed[tool] ?? []) else { return ("", [], ["unexpected_arguments"], 1, []) }
        var detail = ["拟议动作：browser-" + tool, "目标或文本内容不会被带入计划详情", "Host execution：not_requested", "Host authorization：unknown_not_checked", "源运行时：NOT RUN"]
        if tool == "open" {
            guard let url = args["url"] as? String, !url.isEmpty, url.utf8.count <= 4096, !url.contains("\0"), let c = URLComponents(string: url), ["http", "https"].contains((c.scheme ?? "").lowercased()), c.host != nil, c.user == nil, c.password == nil else { return ("", [], ["malformed_http_url"], 1, []) }
            detail.append("Scheme/host 已校验；URL 被隐藏；destination policy：NOT_CHECKED")
        } else if tool == "read" {
            let n = args["maxBytes"] ?? 49_152
            guard let size = n as? Int, !(n is Bool), (2_048...262_144).contains(size) else { return ("", [], ["invalid_maxBytes"], 1, []) }
            detail.append("maxBytes：\(size)")
        } else if tool == "handoff", let text = args["text"] {
            guard let s = text as? String, s.utf8.count <= 2_048, !s.contains("\0") else { return ("", [], ["invalid_handoff_text"], 1, []) }
            detail.append("文本未包含在计划中；UTF-8 字节数：\(s.utf8.count)")
        } else if ["click", "fill", "select", "scroll", "press"].contains(tool) {
            guard let ref = args["ref"] as? String, validRef(ref), let epoch = args["epoch"] as? Int, !(args["epoch"] is Bool), epoch >= 1 else { return ("", [], ["invalid_ref_or_epoch"], 1, []) }
            detail.append("ref：\(ref)；epoch：\(epoch)")
            if tool == "fill" {
                guard let s = args["text"] as? String, s.utf8.count <= 16_384, !s.contains("\0") else { return ("", [], ["invalid_fill_text"], 1, []) }
                detail.append("输入文本不会被包含；UTF-8 字节数：\(s.utf8.count)")
            } else if tool == "select" {
                guard let s = args["text"] as? String, validOption(s) else { return ("", [], ["invalid_option_ref"], 1, []) }
                detail.append("option ref：\(s)")
            } else if tool == "scroll" {
                guard let s = args["direction"] as? String, ["up", "down", "left", "right"].contains(s) else { return ("", [], ["invalid_scroll_direction"], 1, []) }
                detail.append("方向：\(s)")
            } else if tool == "press" {
                guard let s = args["key"] as? String, ["Enter", "Escape", "Tab", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "Backspace", "Delete"].contains(s) else { return ("", [], ["invalid_press_key"], 1, []) }
                detail.append("按键：\(s)")
            }
        }
        return ("", [], [], 0.5, detail)
    }

    private static func validRef(_ value: String) -> Bool {
        guard value.count <= 8, value.first == "e", value.count > 1 else { return false }
        let suffix = String(value.dropFirst())
        guard suffix.allSatisfy({ $0.isNumber || ("abcdefghijklmnopqrstuvwxyz".contains($0)) }), let number = Int(suffix, radix: 36), (1...256).contains(number) else { return false }
        return "e" + String(number, radix: 36) == value
    }
    private static func validOption(_ value: String) -> Bool {
        guard value.first == "o", value.count >= 2, value.count <= 3 else { return false }
        guard let number = Int(value.dropFirst(), radix: 36), (0...63).contains(number) else { return false }
        return "o" + String(number, radix: 36) == value
    }
    private static func ask(_ payload: [String: Any]) -> (String, [String], [String], Double, [String]) {
        let allowed: Set<String> = ["question", "missing", "choices"]
        guard Set(payload.keys).isSubset(of: allowed) else { return ("", [], ["unexpected_fields"], 1, []) }
        guard let question = payload["question"] as? String, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ("", ["question"], ["question_must_be_nonempty_string"], 1, []) }
        let missing = payload["missing"] as? [String] ?? []
        let choices = payload["choices"] as? [String] ?? []
        guard choices.count <= 3 else { return ("", [], ["choices_limit_is_three"], 1, []) }
        return ("", missing, [], 1, [question.trimmingCharacters(in: .whitespacesAndNewlines)] + choices.map { "选项：" + $0.trimmingCharacters(in: .whitespacesAndNewlines) })
    }

    static func goldenSelfTest() -> (Int, Int) {
        let cases: [(String, String)] = [
            ("在临时项目中构建 Apelin 工程并返回构建日志", "apelin-build"),
            ("读取隔离工作区里的 Swift 文件，提出一个小修改并给出 diff，不要执行", "claude-code.file-workspace"),
            ("列出 Minis 当前配置的 MCP 服务，但不要调用工具", "minis.mcp_client_and_local_daemon"),
            ("创建一条明天上午九点的测试提醒，内容为合成数据", "dshgo.reminders"),
            ("在隔离通讯录中搜索名字为 Test 的联系人，不读取电话和邮箱", "dshgo.contacts"),
            ("让 MT-Agent 运行一个编码任务并返回 app-server 的事件结果", "mt-agent-coding-agent-runtime"),
            ("从系统分享菜单把一个合成文本文件送入 Minis", "minis.share_extension_intake"),
            ("查看 DSH Go 浏览器里的测试网页并点击一个非敏感按钮", "dshgo.browser_dom_tools"),
            ("读取一张用户刚选择的测试图片并做 OCR", "dshgo.photos_ocr"),
            ("把这个项目安装到设备并 respring", "apelin-package-device-ops"),
            ("帮我处理一下", "cap.ask_user"),
            ("用一个模型分析项目、调用 MCP、修改文件并提交远端仓库", "cap.ask_user"),
            ("读取 MT-Agent 的一条 memory:// 引用，不写入记忆", "mt-agent-memory-helpers"),
            ("检查 Claude Code 是否能使用 API key 访问外部模型", "claude-code.provider-auth-network"),
            ("把一段普通文字整理成表格，但没有提供文本或文件", "cap.ask_user")
        ]
        let passed = cases.reduce(into: 0) { count, item in if route(item.0).id == item.1 { count += 1 } }
        return (passed, cases.count)
    }
}

private struct FusionPlanHistory: Codable, Identifiable {
    var id = UUID()
    var task: String
    var output: String
    var date = Date()
}

struct FusionPlanningWorkbenchView: View {
    @AppStorage("fusedAgent.planner.history.v1") private var historyData = ""
    @State private var task = ""
    @State private var payload = ""
    @State private var plannerMode = "auto"
    @State private var current: FusedPlanCore.Plan?
    @State private var history: [FusionPlanHistory] = []
    @State private var selfTest: String?
    @FocusState private var focusedField: Field?

    private enum Field { case task, payload }

    var body: some View {
        Form {
            Section {
                Text("离线确定性规划器：按融合项目规则路由，并对三个已接入的本地 planner 做输入校验。只生成计划，不调用模型或工具。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Picker("规划方式", selection: $plannerMode) {
                    Text("自动路由").tag("auto")
                    Text("本地预览 planner").tag("minis.open_preview_router")
                    Text("浏览器 DOM planner").tag("dshgo.browser_dom_tools")
                    Text("澄清 planner").tag("cap.ask_user")
                }
                .pickerStyle(.menu)
                TextEditor(text: $task)
                    .frame(minHeight: 90)
                    .focused($focusedField, equals: .task)
                    .accessibilityLabel("任务描述")
                TextEditor(text: $payload)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 90)
                    .focused($focusedField, equals: .payload)
                    .accessibilityLabel("Planner 结构化 JSON 参数")
                Button {
                    focusedField = nil
                    let plan = FusedPlanCore.makePlan(task: task, payloadText: payload, plannerMode: plannerMode)
                    current = plan
                    history.insert(FusionPlanHistory(task: task, output: plan.resultText), at: 0)
                    history = Array(history.prefix(20))
                    saveHistory()
                } label: {
                    Label("生成融合计划（不执行）", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .disabled(task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("任务输入")
            } footer: {
                Text("有连接的 planner 时，在第二栏填写其 JSON 参数。网页/文件目标仅校验并隐藏；不会打开、读取或访问网络。")
            }

            Section("15 条固定路由自检") {
                Button {
                    let result = FusedPlanCore.goldenSelfTest()
                    selfTest = "\(result.0)/\(result.1) 通过。仅为 App 内固定样例回归，不表示通用路由准确率。"
                } label: {
                    Label("运行 Golden 自检", systemImage: "checkmark.seal")
                }
                if let selfTest { Text(selfTest).font(.footnote) }
            }

            if let current {
                Section("最近计划") {
                    Text(current.resultText)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    Text("实际副作用为空；执行状态固定为 NOT_PERFORMED，源运行时固定为 NOT RUN。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            if !history.isEmpty {
                Section {
                    ForEach(history) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.task).font(.subheadline).lineLimit(2)
                            Text(item.output).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(5)
                        }
                    }
                    .onDelete { offsets in
                        history.remove(atOffsets: offsets)
                        saveHistory()
                    }
                    Button("清除本地规划记录", role: .destructive) {
                        history.removeAll()
                        saveHistory()
                    }
                } header: {
                    Text("本机规划历史（最多 20 条）")
                } footer: {
                    Text("历史存于该分身自己的应用偏好中，不使用原 App Group。")
                }
            }

            Section("明确边界") {
                Label("浏览器、预览、命令、联系人、提醒等能力不会执行。", systemImage: "hand.raised")
                Label("47 张静态能力卡中，只有 3 个本地 planner 已连接。", systemImage: "puzzlepiece.extension")
                Label("共享状态的回答恢复/重试预算、模型接入及原包 runtime 未移植。", systemImage: "exclamationmark.triangle")
            }
        }
        .navigationTitle("融合规划工作台")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadHistory)
    }

    private func loadHistory() {
        guard let data = historyData.data(using: .utf8),
              let loaded = try? JSONDecoder().decode([FusionPlanHistory].self, from: data) else { return }
        history = Array(loaded.prefix(20))
    }

    private func saveHistory() {
        guard let data = try? JSONEncoder().encode(history),
              let text = String(data: data, encoding: .utf8) else { return }
        historyData = text
    }
}
