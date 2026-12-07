import XCTest
@testable import OmniForge

/// Antigravity 限额取数器：命令行匹配、quota summary bucketId 映射、
/// GetUserStatus 模型族分组、日期解析、lsof 端口解析与取数编排降级。
final class AntigravityLimitsFetcherTests: XCTestCase {
    // MARK: - 进程命令行匹配

    func test_processMatches_agyExecutableBasename() {
        XCTAssertTrue(AntigravityProcessProbe.matches("/usr/local/bin/agy --csrf_token abc"))
        XCTAssertTrue(AntigravityProcessProbe.matches("agy"))
        XCTAssertFalse(AntigravityProcessProbe.matches("vim /tmp/agy"), "参数中的 agy 不误判")
        XCTAssertFalse(AntigravityProcessProbe.matches("/bin/echo agy"))
    }

    func test_processMatches_languageServerRequiresAntigravityMarker() {
        XCTAssertTrue(AntigravityProcessProbe.matches(
            "/Applications/Antigravity.app/Contents/exa/codeium/language_server_macos --app_data_dir /Users/x/.antigravity --csrf_token tok-1 --extension_server_port 54321"
        ))
        XCTAssertTrue(AntigravityProcessProbe.matches(
            "language_server --override_ide_name antigravity"
        ))
        XCTAssertTrue(AntigravityProcessProbe.matches(
            "/opt/windsurf/language_server --app_data_dir /Users/x/.codeium\\antigravity\\x"
        ))
        XCTAssertFalse(AntigravityProcessProbe.matches(
            "/opt/windsurf/language_server --app_data_dir /Users/x/.codeium"
        ), "language_server 无 antigravity 标记 → 不匹配（Windsurf 兄弟产品）")
        XCTAssertFalse(AntigravityProcessProbe.matches("/Applications/Safari.app/Contents/MacOS/Safari"))
    }

    func test_firstMatch_extractsPIDCSRFAndExtensionPort() {
        let output = """
          100 /sbin/launchd
          234 /Applications/Antigravity.app/Contents/exa/codeium/language_server_macos --csrf_token sec-9 --extension_server_port 54321
          999 agy
        """
        let match = AntigravityProcessProbe.firstMatch(in: output)
        XCTAssertEqual(match?.pid, 234)
        XCTAssertEqual(match?.csrfToken, "sec-9")
        XCTAssertEqual(match?.extensionPort, 54321)
    }

    func test_extractFlag_supportsEqualsAndSpaceForms() {
        XCTAssertEqual(AntigravityProcessProbe.extractFlag("cmd --csrf_token=tok1", "--csrf_token"), "tok1")
        XCTAssertEqual(AntigravityProcessProbe.extractFlag("cmd --csrf_token tok2", "--csrf_token"), "tok2")
        XCTAssertNil(AntigravityProcessProbe.extractFlag("cmd", "--csrf_token"))
    }

    // MARK: - quota summary 解码（bucketId 四窗）

    private func summaryBody(_ buckets: [[String: Any]]) -> [String: Any] {
        ["response": ["groups": [["buckets": buckets]]]]
    }

    private func bucket(_ id: String, remaining: Double, reset: Any? = 1_800_000_000) -> [String: Any] {
        var b: [String: Any] = ["bucketId": id, "remainingFraction": remaining]
        if let reset { b["resetTime"] = reset }
        return b
    }

    func test_quotaSummary_mapsKnownBucketIdsToLabeledWindows() throws {
        let labeled = try XCTUnwrap(AntigravityUsageDecoder.decodeQuotaSummary(summaryBody([
            bucket("3p-weekly", remaining: 0.7),
            bucket("3p-5h", remaining: 0.4),
            bucket("gemini-weekly", remaining: 0.9),
            bucket("gemini-5h", remaining: 0.2),
            bucket("unknown-bucket", remaining: 0.5),
        ])))
        XCTAssertEqual(labeled.map(\.label), ["Cl 7d", "Cl 5h", "Gm 7d", "Gm 5h"])
        XCTAssertEqual(labeled.map { $0.window.usedPercent }, [30, 60, 10, 80], "used = 100 − remaining×100")
        XCTAssertEqual(labeled.first?.window.resetAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func test_quotaSummary_argonBucketMapsToSeparateWeeklyWindow() throws {
        let labeled = try XCTUnwrap(AntigravityUsageDecoder.decodeQuotaSummary(summaryBody([
            bucket("gemini-weekly", remaining: 0.9),
            bucket("gemini-argon-wtu-weekly", remaining: 0.25),
        ])))
        XCTAssertEqual(labeled.map(\.label), ["Gm 7d", "Ar 7d"], "Argon 独立于 Gemini 主配额")
        XCTAssertEqual(labeled.last?.window.usedPercent, 75, "Argon 25% remaining -> 75% used")
        XCTAssertEqual(labeled.last?.window.resetAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func test_quotaSummary_noKnownBucketsReturnsNil() {
        XCTAssertNil(AntigravityUsageDecoder.decodeQuotaSummary(summaryBody([
            bucket("renamed-weekly", remaining: 0.5),
        ])), "上游改名 → nil 触发降级，不渲染空卡")
        XCTAssertNil(AntigravityUsageDecoder.decodeQuotaSummary(["response": ["groups": []]]))
        XCTAssertNil(AntigravityUsageDecoder.decodeQuotaSummary(["code": "error"]))
    }

    // MARK: - userStatus 模型族分组

    private func modelConfig(label: String, model: String, remaining: Double?) -> [String: Any] {
        var quota: [String: Any] = [:]
        if let remaining { quota["remainingFraction"] = remaining }
        return [
            "label": label,
            "modelOrAlias": ["model": model],
            "quotaInfo": quota,
        ]
    }

    func test_userStatus_groupsByFamilyAndPicksMinAndMax() throws {
        let body: [String: Any] = [
            "userStatus": [
                "email": "dev@example.com",
                "cascadeModelConfigData": [
                    "clientModelConfigs": [
                        modelConfig(label: "Claude Sonnet", model: "claude-sonnet", remaining: 0.6),
                        modelConfig(label: "Claude Opus", model: "claude-opus", remaining: 0.2),
                        modelConfig(label: "Gemini 3 Pro", model: "gemini-3-pro", remaining: 0.8),
                        modelConfig(label: "Gemini Flash", model: "gemini-flash", remaining: 0.3),
                        modelConfig(label: "Tab Autocomplete", model: "tab-model", remaining: 0.01),
                    ],
                ],
            ],
        ]
        let result = try XCTUnwrap(AntigravityUsageDecoder.decodeModelConfigBody(body))
        XCTAssertEqual(result.email, "dev@example.com")
        XCTAssertEqual(result.windows.map(\.label), ["Cl 7d", "Cl 5h", "Gm 7d", "Gm 5h"])
        XCTAssertEqual(result.windows[0].window.usedPercent, 80, "claude 族最低剩余(0.2) → 已用 80 → Cl 7d")
        XCTAssertEqual(result.windows[1].window.usedPercent, 40, "claude 族最高剩余(0.6) → 已用 40 → Cl 5h")
        XCTAssertEqual(result.windows[2].window.usedPercent, 70, "gemini 族最低剩余(0.3) → 已用 70 → Gm 7d")
        XCTAssertEqual(result.windows[3].window.usedPercent, 20, "gemini 族最高剩余(0.8) → 已用 20 → Gm 5h")
    }

    func test_userStatus_filtersNonChatModelsOnlyWhenChatExists() throws {
        let allNonChat: [String: Any] = [
            "userStatus": [
                "cascadeModelConfigData": [
                    "clientModelConfigs": [modelConfig(label: "Tab Lite", model: "tab_lite", remaining: 0.1)],
                ],
            ],
        ]
        let result = try XCTUnwrap(AntigravityUsageDecoder.decodeModelConfigBody(allNonChat))
        XCTAssertEqual(result.windows.count, 1, "全是非聊天模型 → 回退全集单窗兜底")
        XCTAssertEqual(result.windows.first?.label, "Cl 7d")
    }

    func test_userStatus_planLabelNormalization() {
        func status(_ plan: [String: Any]) -> [String: Any] {
            ["planStatus": ["planInfo": plan]]
        }
        XCTAssertEqual(
            AntigravityUsageDecoder.planLabel(from: status(["planDisplayName": "Antigravity Pro"])),
            "Pro", "剥前导品牌词"
        )
        XCTAssertEqual(
            AntigravityUsageDecoder.planLabel(from: status(["planDisplayName": "Team"])),
            "Team"
        )
        XCTAssertNil(AntigravityUsageDecoder.planLabel(from: status(["planDisplayName": "free"])))
        XCTAssertNil(AntigravityUsageDecoder.planLabel(from: status([:])))
        XCTAssertNil(AntigravityUsageDecoder.planLabel(from: nil))
    }

    func test_modelConfigBody_fallbackToConfigsReadsTopLevelArray() throws {
        let body: [String: Any] = [
            "clientModelConfigs": [modelConfig(label: "Claude", model: "claude-x", remaining: 0.25)],
        ]
        XCTAssertNil(AntigravityUsageDecoder.decodeModelConfigBody(body), "默认路径读不到顶层配置")
        let result = try XCTUnwrap(AntigravityUsageDecoder.decodeModelConfigBody(body, fallbackToConfigs: true))
        XCTAssertEqual(result.windows.first?.window.usedPercent, 75)
    }

    // MARK: - 日期解析

    func test_parseDate_numericSecondsAndISOStrings() {
        XCTAssertEqual(AntigravityUsageDecoder.parseDate(1_800_000_000), Date(timeIntervalSince1970: 1_800_000_000), "数字按 unix 秒")
        XCTAssertEqual(AntigravityUsageDecoder.parseDate("1800000000"), Date(timeIntervalSince1970: 1_800_000_000), "数字串按 unix 秒")
        XCTAssertEqual(
            AntigravityUsageDecoder.parseDate("2027-01-15T08:00:00.000Z"),
            ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")
        )
        XCTAssertNil(AntigravityUsageDecoder.parseDate(nil))
        XCTAssertNil(AntigravityUsageDecoder.parseDate(0))
        XCTAssertNil(AntigravityUsageDecoder.parseDate("garbage"))
    }

    func test_codeIsOk_variants() {
        XCTAssertTrue(AntigravityUsageDecoder.antigravityCodeIsOk(nil))
        XCTAssertTrue(AntigravityUsageDecoder.antigravityCodeIsOk(0))
        XCTAssertTrue(AntigravityUsageDecoder.antigravityCodeIsOk("ok"))
        XCTAssertTrue(AntigravityUsageDecoder.antigravityCodeIsOk("success"))
        XCTAssertFalse(AntigravityUsageDecoder.antigravityCodeIsOk(1))
        XCTAssertFalse(AntigravityUsageDecoder.antigravityCodeIsOk("permission_denied"))
    }

    // MARK: - lsof 端口解析

    func test_listeningPorts_deduplicatedSorted() {
        let output = """
        COMMAND   PID USER  FD  TYPE DEVICE SIZE/OFF NODE NAME
        agy     50001 seam  12u  IPv4  0xabcd      0t0  TCP *:8080 (LISTEN)
        agy     50001 seam  13u  IPv6  0xabce      0t0  TCP *:8080 (LISTEN)
        agy     50001 seam  14u  IPv4  0xabcf      0t0  TCP *:9443 (LISTEN)
        """
        XCTAssertEqual(AntigravityLimitsFetcher.parseListeningPorts(output), [8080, 9443])
        XCTAssertEqual(AntigravityLimitsFetcher.parseListeningPorts(""), [])
    }

    func test_listeningPorts_supportsLoopbackAddresses() {
        let output = """
        COMMAND     PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        language_ 56539 seam    7u  IPv4  0xf382a7dcb07a5a1      0t0  TCP 127.0.0.1:52203 (LISTEN)
        language_ 56539 seam    8u  IPv4 0x9c5ab5c537dfaa2e      0t0  TCP 127.0.0.1:52204 (LISTEN)
        language_ 56539 seam    9u  IPv6 0x9c5ab5c537dfaa2f      0t0  TCP [::1]:52205 (LISTEN)
        """
        XCTAssertEqual(AntigravityLimitsFetcher.parseListeningPorts(output), [52203, 52204, 52205])
    }

    // MARK: - 取数编排

    /// 可编排的 shell 替身。
    private final class FakeShellRunner: @unchecked Sendable {
        struct Call {
            var launchPath: String
            var arguments: [String]
        }
        private let lock = NSLock()
        private var callsStorage: [Call] = []
        var calls: [Call] { lock.withLock { callsStorage } }
        var psOutput: String = ""
        var lsofOutput: String = ""
        var agyOutput: String = ""
        /// 按 launchPath 注入失败，模拟真实 shell 对非零退出的映射（network 错误）。
        var failuresByLaunchPath: [String: LimitError] = [:]

        func run(_ launchPath: String, _ arguments: [String], timeout: TimeInterval) async throws -> String {
            lock.withLock {
                callsStorage.append(Call(launchPath: launchPath, arguments: arguments))
            }
            if let error = failuresByLaunchPath[launchPath] {
                throw error
            }
            if launchPath.hasSuffix("ps") { return psOutput }
            if launchPath.hasSuffix("lsof") { return lsofOutput }
            if launchPath.hasSuffix("agy") { return agyOutput }
            return ""
        }
    }

    private final class FakeLocalClient: AntigravityLocalJSONPosting {
        var responses: [(pathSuffix: String, result: Result<[String: Any], Error>)] = []
        private(set) var probes: [(scheme: String, port: Int)] = []

        func postJSON(scheme: String, port: Int, path: String, body: [String: Any], csrfToken: String?) async throws -> [String: Any] {
            for entry in responses where path.hasSuffix(entry.pathSuffix) {
                return try entry.result.get()
            }
            throw LimitError.network("no stub for \(path)")
        }

        func probePort(scheme: String, port: Int, csrfToken: String?) async -> Bool {
            probes.append((scheme, port))
            return true
        }
    }

    private func makeFetcher(
        shell: FakeShellRunner,
        client: FakeLocalClient,
        hasInstall: Bool = false,
        fileExists: @escaping (String) -> Bool = { _ in false }
    ) -> AntigravityLimitsFetcher {
        AntigravityLimitsFetcher(
            processRunner: { path, args, timeout in try await shell.run(path, args, timeout: timeout) },
            client: client,
            homeDirectory: { "/Users/tester" },
            installEvidence: { _ in hasInstall },
            fileExists: fileExists
        )
    }

    private let languageServerLine =
        "  234 /Applications/Antigravity.app/Contents/exa/codeium/language_server_macos --csrf_token tok --extension_server_port 54321"

    func test_fetchLimits_noProcessNoInstallEvidence_returnsNotConfigured() async {
        let shell = FakeShellRunner()
        shell.psOutput = "  100 /sbin/launchd\n"
        let fetcher = makeFetcher(shell: shell, client: FakeLocalClient())
        do {
            let result = try await fetcher.fetchLimits(force: false)
            XCTAssertNil(result, "无进程且 ~/.gemini 无 antigravity 目录 → 未配置")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func test_fetchLimits_noProcessWithInstallEvidence_reportsErrorState() async {
        let shell = FakeShellRunner()
        shell.psOutput = "  100 /sbin/launchd\n"
        let fetcher = makeFetcher(shell: shell, client: FakeLocalClient(), hasInstall: true)
        do {
            let result = try await fetcher.fetchLimits(force: false)
            XCTAssertEqual(result?.issue, .notRunning, "有安装证据但进程不在 → 未运行错误态（last-good 已先行兜底）")
            XCTAssertEqual(result?.configured, true)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func test_fetchLimits_quotaSummaryPrimaryPath() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = languageServerLine
        shell.lsofOutput = "agy 50001 seam 12u IPv4 0x0 0t0 TCP *:9443 (LISTEN)"
        let client = FakeLocalClient()
        client.responses = [
            ("RetrieveUserQuotaSummary", .success(summaryBody([
                bucket("3p-weekly", remaining: 0.7),
                bucket("3p-5h", remaining: 0.4),
                bucket("gemini-weekly", remaining: 0.9),
            ]))),
            // 一级命中后补发取套餐：planName 与真机响应一致（无 planDisplayName 等前置字段）。
            ("GetUserStatus", .success([
                "userStatus": [
                    "email": "dev@example.com",
                    "planStatus": ["planInfo": ["planName": "Pro"]],
                ],
            ])),
        ]
        let limits = try await makeFetcher(shell: shell, client: client).fetchLimits(force: false)

        XCTAssertEqual(limits?.provider, .antigravity)
        XCTAssertNil(limits?.issue)
        XCTAssertEqual(limits?.windows[.session]?.usedPercent, 60, "Cl 5h → session 槽")
        XCTAssertEqual(limits?.windows[.weekly]?.usedPercent, 30, "Cl 7d → weekly 槽")
        XCTAssertEqual(limits?.labeledWindows?.map(\.label), ["Gm 7d"], "Gm 双窗保持带标签")
        XCTAssertEqual(limits?.planLabel, "Pro", "一级命中也补发 GetUserStatus 取套餐")
        XCTAssertEqual(limits?.subscriptionStatus, .active)
        XCTAssertTrue(client.probes.contains(where: { $0.scheme == "https" && $0.port == 9443 }))
    }

    func test_fetchLimits_quotaSummaryArgonWindowStaysLabeled() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = languageServerLine
        shell.lsofOutput = "agy 50001 seam 12u IPv4 0x0 0t0 TCP *:9443 (LISTEN)"
        let client = FakeLocalClient()
        client.responses = [
            ("RetrieveUserQuotaSummary", .success(summaryBody([
                bucket("3p-weekly", remaining: 0.7),
                bucket("3p-5h", remaining: 0.4),
                bucket("gemini-weekly", remaining: 0.9),
                bucket("gemini-argon-wtu-weekly", remaining: 0.25),
            ]))),
            ("GetUserStatus", .success(["userStatus": ["planStatus": ["planInfo": ["planName": "Pro"]]]])),
        ]
        let limits = try await makeFetcher(shell: shell, client: client).fetchLimits(force: false)

        XCTAssertEqual(limits?.windows[.weekly]?.usedPercent, 30, "weekly 槽仍是 Claude 7d")
        XCTAssertEqual(limits?.labeledWindows?.map(\.label), ["Gm 7d", "Ar 7d"])
        XCTAssertEqual(limits?.labeledWindows?.last?.window.usedPercent, 75, "Argon 进 labeled 行")
    }

    func test_fetchLimits_quotaSummarySucceedsButAccountLookupFails_degradesPlanToNil() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = languageServerLine
        shell.lsofOutput = "agy 50001 seam 12u IPv4 0x0 0t0 TCP *:9443 (LISTEN)"
        let client = FakeLocalClient()
        client.responses = [
            ("RetrieveUserQuotaSummary", .success(summaryBody([
                bucket("3p-weekly", remaining: 0.7),
                bucket("3p-5h", remaining: 0.4),
            ]))),
            // GetUserStatus 失败 → 套餐静默降级为 nil，窗口数据不受影响。
            ("GetUserStatus", .failure(LimitError.network("HTTP 500"))),
        ]
        let limits = try await makeFetcher(shell: shell, client: client).fetchLimits(force: false)

        XCTAssertNil(limits?.issue)
        XCTAssertEqual(limits?.windows[.session]?.usedPercent, 60)
        XCTAssertEqual(limits?.windows[.weekly]?.usedPercent, 30)
        XCTAssertNil(limits?.planLabel, "补发失败不放大失败面")
        XCTAssertEqual(limits?.subscriptionStatus, .unknown)
    }

    func test_fetchLimits_fallsBackToUserStatusWhenSummaryUnavailable() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = languageServerLine
        shell.lsofOutput = "agy 50001 seam 12u IPv4 0x0 0t0 TCP *:9443 (LISTEN)"
        let client = FakeLocalClient()
        client.responses = [
            ("RetrieveUserQuotaSummary", .failure(LimitError.network("HTTP 404"))),
            ("GetUserStatus", .success([
                "userStatus": [
                    "email": "dev@example.com",
                    "planStatus": ["planInfo": ["planDisplayName": "Antigravity Pro"]],
                    "cascadeModelConfigData": [
                        "clientModelConfigs": [
                            modelConfig(label: "Claude Sonnet", model: "claude-sonnet", remaining: 0.6),
                            modelConfig(label: "Claude Opus", model: "claude-opus", remaining: 0.2),
                        ],
                    ],
                ],
            ])),
        ]
        let limits = try await makeFetcher(shell: shell, client: client).fetchLimits(force: false)

        XCTAssertEqual(limits?.windows[.weekly]?.usedPercent, 80, "降级 GetUserStatus：族最低剩余(0.2) → Cl 7d/weekly")
        XCTAssertEqual(limits?.windows[.session]?.usedPercent, 40, "族最高剩余(0.6) → Cl 5h/session")
        XCTAssertEqual(limits?.planLabel, "Pro")
        XCTAssertEqual(limits?.subscriptionStatus, .active)
    }

    func test_fetchLimits_allSourcesFail_throwsDecoding() async {
        let shell = FakeShellRunner()
        shell.psOutput = languageServerLine
        shell.lsofOutput = "agy 50001 seam 12u IPv4 0x0 0t0 TCP *:9443 (LISTEN)"
        let client = FakeLocalClient()
        client.responses = [
            ("RetrieveUserQuotaSummary", .failure(LimitError.network("HTTP 404"))),
            ("GetUserStatus", .failure(LimitError.network("HTTP 500"))),
            ("GetCommandModelConfigs", .failure(LimitError.network("HTTP 500"))),
        ]
        do {
            _ = try await makeFetcher(shell: shell, client: client).fetchLimits(force: false)
            XCTFail("expected decoding error")
        } catch let error as LimitError {
            guard case .decoding = error else {
                XCTFail("expected decoding, got \(error)")
                return
            }
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func test_fetchLimits_noListeningPorts_reportsErrorState() async {
        let shell = FakeShellRunner()
        shell.psOutput = languageServerLine
        shell.lsofOutput = ""
        let fetcher = makeFetcher(shell: shell, client: FakeLocalClient())
        do {
            let result = try await fetcher.fetchLimits(force: false)
            XCTAssertEqual(result?.issue, .notRunning, "进程在但无监听端口 → 未运行错误态不崩")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: - CLI 回退与配额解码测试

    func test_decodeCliQuotaOutput_jsonOutputFormat() throws {
        let json = """
        {
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "remaining_fraction": 0.9358937740325928,
                      "reset_time": "2026-09-23T05:55:03Z"
                    },
                    {
                      "id": "gemini-5h",
                      "remaining_fraction": 0.6187726855278015,
                      "reset_time": "2026-09-16T10:55:03Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "remaining_fraction": 1.0,
                      "reset_time": "2026-09-23T06:36:58Z"
                    },
                    {
                      "id": "3p-5h",
                      "remaining_fraction": 0.8,
                      "reset_time": "2026-09-16T11:36:58Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """
        let windows = try XCTUnwrap(AntigravityUsageDecoder.decodeCliQuotaOutput(json))
        XCTAssertEqual(windows.map(\.label), ["Cl 7d", "Cl 5h", "Gm 7d", "Gm 5h"])
        XCTAssertEqual(windows[0].window.usedPercent, 0, "3p-weekly 1.0 remaining -> 0% used")
        XCTAssertEqual(windows[1].window.usedPercent, 20, "3p-5h 0.8 remaining -> 20% used")
        XCTAssertEqual(windows[2].window.usedPercent, 100 - (0.9358937740325928 * 100))
        XCTAssertEqual(windows[3].window.usedPercent, 100 - (0.6187726855278015 * 100))
    }

    func test_decodeCliQuotaOutput_tsvFormat() throws {
        let tsv = """
        Gemini Models\tWeekly Limit Remaining\t94%\t2026-09-23T05:55:03Z
        Gemini Models\tFive Hour Limit Remaining\t62%\t2026-09-16T10:55:03Z
        Claude and GPT models\tWeekly Limit Remaining\t100%\t2026-09-23T06:36:40Z
        Claude and GPT models\tFive Hour Limit Remaining\t80%\t2026-09-16T11:36:40Z
        """
        let windows = try XCTUnwrap(AntigravityUsageDecoder.decodeCliQuotaOutput(tsv))
        XCTAssertEqual(windows.map(\.label), ["Cl 7d", "Cl 5h", "Gm 7d", "Gm 5h"])
        XCTAssertEqual(windows[0].window.usedPercent, 0, "Cl 7d 100% remaining -> 0% used")
        XCTAssertEqual(windows[1].window.usedPercent, 20, "Cl 5h 80% remaining -> 20% used")
        XCTAssertEqual(windows[2].window.usedPercent, 6, "Gm 7d 94% remaining -> 6% used")
        XCTAssertEqual(windows[3].window.usedPercent, 38, "Gm 5h 62% remaining -> 38% used")
        XCTAssertEqual(windows[0].window.resetAt, ISO8601DateFormatter().date(from: "2026-09-23T06:36:40Z"))
    }

    func test_decodeCliQuotaOutput_jsonArgonBucket() throws {
        // agy /quota 真实结构：Argon 组只有 weekly 一个 bucket，字段为 id（非 bucketId）。
        let json = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini 4 Argon",
                  "buckets": [
                    {
                      "id": "gemini-argon-wtu-weekly",
                      "name": "Gemini 4 Argon Weekly Limit",
                      "window": "weekly",
                      "remaining_fraction": 0.75,
                      "reset_time": "2026-11-18T06:41:08Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """
        let windows = try XCTUnwrap(AntigravityUsageDecoder.decodeCliQuotaOutput(json))
        XCTAssertEqual(windows.map(\.label), ["Ar 7d"])
        XCTAssertEqual(windows.first?.window.usedPercent, 25)
    }

    func test_decodeCliQuotaOutput_tsvArgonGroupDoesNotOverwriteGeminiWeekly() throws {
        // Argon 组名含 "Gemini"，若匹配顺序错误会覆盖 Gm 7d 的真实数值。
        let tsv = """
        Gemini Models\tWeekly Limit Remaining\t94%\t2026-09-23T05:55:03Z
        Gemini Models\tFive Hour Limit Remaining\t62%\t2026-09-16T10:55:03Z
        Claude and GPT models\tWeekly Limit Remaining\t100%\t2026-09-23T06:36:40Z
        Claude and GPT models\tFive Hour Limit Remaining\t80%\t2026-09-16T11:36:40Z
        Gemini 4 Argon\tGemini 4 Argon Weekly Limit\t40%\t2026-09-25T06:41:08Z
        """
        let windows = try XCTUnwrap(AntigravityUsageDecoder.decodeCliQuotaOutput(tsv))
        XCTAssertEqual(windows.map(\.label), ["Cl 7d", "Cl 5h", "Gm 7d", "Gm 5h", "Ar 7d"])
        XCTAssertEqual(windows[2].window.usedPercent, 6, "Gm 7d 仍来自 Gemini 组")
        XCTAssertEqual(windows[4].window.usedPercent, 60, "Argon 40% remaining -> 60% used")
    }

    func test_decodeCliQuotaOutput_invalidOrEmpty_returnsNil() {
        XCTAssertNil(AntigravityUsageDecoder.decodeCliQuotaOutput(""))
        XCTAssertNil(AntigravityUsageDecoder.decodeCliQuotaOutput("   \n\t  "))
        XCTAssertNil(AntigravityUsageDecoder.decodeCliQuotaOutput("random garbage not matching format"))
    }

    func test_fetchLimits_agyCliRunningWithoutCsrf_fetchesViaCli() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = "  50001 /Users/tester/.local/bin/agy\n"
        shell.agyOutput = """
        Gemini Models\tWeekly Limit Remaining\t94%\t2026-09-23T05:55:03Z
        Gemini Models\tFive Hour Limit Remaining\t62%\t2026-09-16T10:55:03Z
        Claude and GPT models\tWeekly Limit Remaining\t100%\t2026-09-23T06:36:40Z
        Claude and GPT models\tFive Hour Limit Remaining\t100%\t2026-09-16T11:36:40Z
        """
        let fetcher = makeFetcher(shell: shell, client: FakeLocalClient(), fileExists: { $0.hasSuffix("/agy") })
        let limits = try await fetcher.fetchLimits(force: false)

        XCTAssertEqual(limits?.provider, .antigravity)
        XCTAssertNil(limits?.issue)
        XCTAssertEqual(limits?.windows[.session]?.usedPercent, 0, "Claude 5h: 100% remaining -> 0% used")
        XCTAssertEqual(limits?.windows[.weekly]?.usedPercent, 0, "Claude 7d: 100% remaining -> 0% used")
        XCTAssertEqual(limits?.labeledWindows?.map(\.label), ["Gm 7d", "Gm 5h"])
        XCTAssertEqual(limits?.labeledWindows?[0].window.usedPercent, 6, "Gm 7d: 94% remaining -> 6% used")
        XCTAssertEqual(limits?.labeledWindows?[1].window.usedPercent, 38, "Gm 5h: 62% remaining -> 38% used")
        XCTAssertEqual(limits?.confidence, .official)
        XCTAssertFalse(limits?.stale ?? true)
    }

    func test_fetchLimits_noProcess_forceRefresh_fetchesViaCli() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = "  100 /sbin/launchd\n"
        shell.agyOutput = """
        Claude and GPT models\tWeekly Limit Remaining\t90%\t2026-09-23T06:36:40Z
        Claude and GPT models\tFive Hour Limit Remaining\t75%\t2026-09-16T11:36:40Z
        """
        let fetcher = makeFetcher(shell: shell, client: FakeLocalClient(), hasInstall: true, fileExists: { $0.hasSuffix("/agy") })
        let limits = try await fetcher.fetchLimits(force: true)

        XCTAssertEqual(limits?.provider, .antigravity)
        XCTAssertNil(limits?.issue)
        XCTAssertEqual(limits?.windows[.session]?.usedPercent, 25)
        XCTAssertEqual(limits?.windows[.weekly]?.usedPercent, 10)
    }

    func test_fetchLimits_agyCliRunning_binaryNotFound_reportsErrorState() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = "  50001 agy\n"
        let fetcher = makeFetcher(shell: shell, client: FakeLocalClient(), fileExists: { _ in false })
        let limits = try await fetcher.fetchLimits(force: false)
        XCTAssertEqual(limits?.issue, .notRunning)
    }

    // MARK: - IDE 2.38+ 后台进程不带 CSRF（回归）

    private static let ideLanguageServerPath = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"

    /// Antigravity 2.38.0 的 IDE 后台进程：不再有 --csrf_token / --extension_server_port，
    /// 改为 --host_bridge_url + --read_host_bridge_token_from_stdin（令牌走 stdin，命令行拿不到）。
    private var ideLanguageServerLine: String {
        "  52428 \(Self.ideLanguageServerPath) --standalone --override_ide_name antigravity --subclient_type hub"
            + " --override_ide_version 2.38.0 --override_user_agent_name antigravity --https_server_port 0"
            + " --app_data_dir antigravity --api_server_url https://generativelanguage.googleapis.com"
            + " --enable_sidecars --host_bridge_url=http://127.0.0.1:60618 --read_host_bridge_token_from_stdin"
    }

    /// 真实 `agy --print /quota` 输出：从未使用的 Claude 桶 reset_time 为 1970-01-01T00:00:00Z 占位。
    private let cliQuotaTsv = """
    Gemini Models\tWeekly Limit Remaining\t98%\t2026-12-14T00:59:19Z
    Gemini Models\tFive Hour Limit Remaining\t97%\t2026-12-07T05:59:19Z
    Claude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z
    Claude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z
    """

    func test_firstMatch_ide238LanguageServer_isDetectedWithoutCsrfToken() {
        let match = AntigravityProcessProbe.firstMatch(in: "  100 /sbin/launchd\n\(ideLanguageServerLine)")
        XCTAssertEqual(match?.pid, 52428, "IDE 后台进程带 antigravity 标记 → 判定为运行中")
        XCTAssertNil(match?.csrfToken, "2.38.0 起命令行不再暴露 CSRF 令牌")
        XCTAssertNil(match?.extensionPort)
    }

    func test_fetchLimits_ideLanguageServerWithoutCsrf_runsRealCliInsteadOfLanguageServer() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = ideLanguageServerLine
        shell.agyOutput = cliQuotaTsv
        // 真实 shell：language_server 不认识 --print /quota，退出码 2。
        shell.failuresByLaunchPath[Self.ideLanguageServerPath] = .network("\(Self.ideLanguageServerPath) exited 2")
        let fetcher = makeFetcher(
            shell: shell,
            client: FakeLocalClient(),
            fileExists: { $0 == Self.ideLanguageServerPath || $0 == "/Users/tester/.local/bin/agy" }
        )

        let limits = try await fetcher.fetchLimits(force: false)

        XCTAssertEqual(limits?.provider, .antigravity)
        XCTAssertEqual(limits?.issue, nil)
        XCTAssertEqual(limits?.windows[.session]?.usedPercent, 0, "Cl 5h：从未使用 → 0% 已用")
        XCTAssertEqual(limits?.windows[.weekly]?.usedPercent, 0, "Cl 7d：从未使用 → 0% 已用")
        XCTAssertEqual(limits?.labeledWindows?.map(\.label), ["Gm 7d", "Gm 5h"])
        XCTAssertEqual(limits?.labeledWindows?.first?.window.usedPercent ?? -1, 2, accuracy: 0.5, "Gm 7d：98% 剩余 → 2% 已用")
        let launched = shell.calls
            .filter { !$0.launchPath.hasSuffix("ps") && !$0.launchPath.hasSuffix("lsof") }
            .map(\.launchPath)
        XCTAssertEqual(launched, ["/Users/tester/.local/bin/agy"], "改用常规位置的 agy 取数")
    }

    /// 守卫：运行中的进程就是 agy CLI 本身（任意安装位置）时，仍复用其路径。
    func test_fetchLimits_runningCliAtCustomPath_reusesThatPathAsBinary() async throws {
        let shell = FakeShellRunner()
        shell.psOutput = "  50001 /opt/custom/tools/agy\n"
        shell.agyOutput = cliQuotaTsv
        let fetcher = makeFetcher(shell: shell, client: FakeLocalClient(), fileExists: { $0 == "/opt/custom/tools/agy" })

        let limits = try await fetcher.fetchLimits(force: false)

        XCTAssertEqual(limits?.issue, nil)
        XCTAssertEqual(shell.calls.map(\.launchPath).filter { $0.hasSuffix("agy") }, ["/opt/custom/tools/agy"])
    }

    func test_parseDate_epochPlaceholderString_isTreatedAsNoResetTime() {
        XCTAssertNil(
            AntigravityUsageDecoder.parseDate("1970-01-01T00:00:00Z"),
            "agy 对「从未使用」窗口给出的 1970 占位 → 无重置时间（与数字 0 同口径）"
        )
    }

    func test_decodeCliQuotaOutput_untouchedWindowsHaveNoResetTime() throws {
        let windows = try XCTUnwrap(AntigravityUsageDecoder.decodeCliQuotaOutput(cliQuotaTsv))
        XCTAssertEqual(windows.map(\.label), ["Cl 7d", "Cl 5h", "Gm 7d", "Gm 5h"])
        XCTAssertNil(windows[0].window.resetAt, "Cl 7d 100% 剩余：1970 占位不是真实重置时间")
        XCTAssertNil(windows[1].window.resetAt, "Cl 5h 100% 剩余：同上")
        XCTAssertEqual(windows[2].window.resetAt, ISO8601DateFormatter().date(from: "2026-12-14T00:59:19Z"))
    }

    /// 端到端：CLI 取数成功 → 随后 agy 失败 → 回退 last-good 时，未使用的 Claude 窗口
    /// 不得因 1970 占位被缓存层当成「已过期」丢弃（否则卡片只剩错误行）。
    func test_cachedCliSnapshot_keepsUntouchedWindowsOnFallback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("omniforge-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TokenUsageLimitsCache(applicationSupportRoot: root)
        let shell = FakeShellRunner()
        shell.psOutput = ideLanguageServerLine
        shell.agyOutput = cliQuotaTsv
        let inner = makeFetcher(shell: shell, client: FakeLocalClient(), fileExists: { $0 == "/Users/tester/.local/bin/agy" })
        let fetcher = LimitsCachingFetcher(inner: inner, cache: cache)

        let fresh = try await fetcher.fetchLimits(force: false)
        XCTAssertEqual(fresh?.issue, nil)
        XCTAssertEqual(fresh?.windows[.session]?.usedPercent, 0)

        // agy 偶发非零退出（真机可见退出码 1）→ 取数失败 → 回退 last-good。
        shell.failuresByLaunchPath["/Users/tester/.local/bin/agy"] = .network("agy exited 1")
        let fallback = try await fetcher.fetchLimits(force: true)

        XCTAssertEqual(fallback?.stale, true)
        XCTAssertEqual(fallback?.issue, .network("agy exited 1"))
        XCTAssertEqual(fallback?.windows[.session]?.usedPercent, 0, "未使用的 Claude 5h 窗口保留在回退快照中")
        XCTAssertEqual(fallback?.windows[.weekly]?.usedPercent, 0, "未使用的 Claude 7d 窗口保留在回退快照中")
    }
}
