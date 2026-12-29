import AppKit
import CefBridge
import Darwin
import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("Watch-Me-Once DSL Recorder & Zero-Code Web-to-MCP Registry Tests")
struct WorkflowRecorderTests {

    // MARK: - 1. Watch-Me-Once Recording -> Valid EBNF `prism-dsl` + Repeat Compression + Typing Coalescing

    @Test("Recording interactions compiles to strict EBNF prism-dsl with coalesced typing, bounded repeat 1..=5 compression, and <= 15 steps")
    @MainActor
    func recordingCompilesToValidEbnfDslWithRepeatCompression() throws {
        let engine = ActionRecorderEngine()
        try engine.startRecording(initialURL: "https://erp.example.com/inventory?tab=list")

        // Navigate, click search field, type incrementally (coalesced to single `type`), select warehouse,
        // repeat scroll down 3 times (compressed into `repeat 3`), press Enter, wait 400ms.
        try engine.record(kind: .navigate(url: "https://erp.example.com/inventory/search"))
        try engine.record(kind: .click(nodeId: 4, selector: "#sku-input", label: "SKU"))
        try engine.record(kind: .type(nodeId: 4, text: "S", fieldName: "sku", inputType: "text", isSensitive: false))
        try engine.record(kind: .type(nodeId: 4, text: "SKU", fieldName: "sku", inputType: "text", isSensitive: false))
        let finalType = try engine.record(kind: .type(nodeId: 4, text: "SKU-1001", fieldName: "sku", inputType: "text", isSensitive: false))
        try engine.record(kind: .select(nodeId: 7, value: "TW-North", label: "Warehouse"))
        try engine.record(kind: .scroll(direction: .down, amount: 300))
        try engine.record(kind: .scroll(direction: .down, amount: 300))
        try engine.record(kind: .scroll(direction: .down, amount: 300))
        try engine.record(kind: .pressKey(key: "Enter"))
        try engine.record(kind: .wait(durationMs: 400))

        // Consecutive typing on node #4 coalesced cleanly: 11 raw events -> 9 actions.
        #expect(engine.recordedActions.count == 9)
        if case .type(let nodeId, let text, _, _, _) = finalType.kind {
            #expect(nodeId == 4)
            #expect(text == "SKU-1001")
        } else {
            Issue.record("Expected coalesced .type action")
        }

        let compiled = try engine.compileCurrentSession(includeInitialAxTreeRead: true)
        #expect(compiled.allowOrigins == ["https://erp.example.com"])
        #expect(compiled.flattenedStepCount == 11) // 1 use @active_tab + 1 read axtree + 9 recorded steps
        #expect(compiled.maxSteps == 11)
        #expect(compiled.maxSteps <= 15)
        #expect(compiled.compressedRepeatCount == 1)

        // Verify strict EBNF structure including explicit `use @active_tab;`.
        #expect(compiled.concreteDsl.hasPrefix("policy {\n  allow_origins: [\"https://erp.example.com\"];\n  max_steps: 11;\n}\nuse @active_tab;"))
        #expect(compiled.concreteDsl.contains("use @active_tab;"))
        #expect(compiled.concreteDsl.contains("read axtree;"))
        #expect(compiled.concreteDsl.contains("navigate \"https://erp.example.com/inventory/search\";"))
        #expect(compiled.concreteDsl.contains("click #4;"))
        #expect(compiled.concreteDsl.contains("type #4 \"SKU-1001\";"))
        #expect(compiled.concreteDsl.contains("select #7 \"TW-North\";"))
        #expect(compiled.concreteDsl.contains("repeat 3 {\n  scroll down 300;\n}"))
        #expect(compiled.concreteDsl.contains("press \"Enter\";"))
        #expect(compiled.concreteDsl.contains("wait 400 ms;"))

        // Verify Rust `prism-dsl` parser & static AST verifier accept our generated script without syntax/policy errors.
        let core = PrismCoreService(dataDir: ":memory:")
        do {
            _ = try core.runDsl(source: compiled.concreteDsl, maxSteps: compiled.maxSteps)
        } catch {
            // In `:memory:` with no live tab attached, runtime target lookup may fail,
            // but parser/static verifier errors MUST NEVER occur on compiled output.
            let msg = error.localizedDescription.lowercased()
            #expect(!msg.contains("unexpected token"), "DSL parser rejected compiled script: \(msg)")
            #expect(!msg.contains("syntax"), "DSL syntax error in compiled script: \(msg)")
            #expect(!msg.contains("allow_origins"), "DSL origin policy rejected compiled script: \(msg)")
            #expect(!msg.contains("step budget"), "DSL step budget rejected compiled script: \(msg)")
        }
    }

    // MARK: - 2. Strict Step Budget Ceiling (<= 15) & Bounded Repeat Chunking (<= 5)

    @Test("Compiler enforces <= 15 flattened step budget and splits 7 identical steps into repeat 5 + repeat 2")
    @MainActor
    func compilerEnforcesStepBudgetAndRepeatChunking() throws {
        let engine = ActionRecorderEngine()
        try engine.startRecording(initialURL: "https://docs.example.com/list")

        for _ in 0..<7 {
            try engine.record(kind: .scroll(direction: .down, amount: 250))
        }
        let sevenCompiled = try engine.compileCurrentSession()
        #expect(sevenCompiled.flattenedStepCount == 8) // 1 use @active_tab + 7 scrolls
        #expect(sevenCompiled.compressedRepeatCount == 2)
        #expect(sevenCompiled.concreteDsl.contains("use @active_tab;"))
        #expect(sevenCompiled.concreteDsl.contains("repeat 5 {\n  scroll down 250;\n}"))
        #expect(sevenCompiled.concreteDsl.contains("repeat 2 {\n  scroll down 250;\n}"))

        // Exceeding 15 flattened steps MUST fail deterministically with `.stepBudgetExceeded`.
        for i in 1...8 {
            try engine.record(kind: .click(nodeId: UInt32(i), selector: nil, label: "Btn \(i)"))
        }
        #expect(engine.recordedActions.count == 15) // + 1 `use @active_tab;` = 16 flattened steps

        do {
            _ = try engine.compileCurrentSession()
            Issue.record("Expected stepBudgetExceeded for 16 flattened steps")
        } catch let error as ActionRecorderError {
            #expect(error == .stepBudgetExceeded(recordedSteps: 16, maxAllowed: 15))
        }
    }

    // MARK: - 3. Sensitive Field Redaction (Zero Plaintext Passwords / Credit Cards)

    @Test("Password, credit card, and OTP inputs are automatically scrubbed to [REDACTED] and blocked from publishing or replay")
    @MainActor
    func sensitiveFieldsRedactedAndBlockedFromPublishing() async throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let engine = ActionRecorderEngine()
        try engine.startRecording(initialURL: "https://shop.example.com/checkout")

        let secretPassword = "SuperSecretPassword!999"
        let secretCard = "4111-2222-3333-4444"
        let secretChineseField = "882910"

        let pwAction = try engine.record(
            kind: .type(nodeId: 2, text: secretPassword, fieldName: "user_pass", inputType: "password", isSensitive: false)
        )
        let cardAction = try engine.record(
            kind: .type(nodeId: 3, text: secretCard, fieldName: "credit_card_number", inputType: "text", isSensitive: false)
        )
        let otpAction = try engine.record(
            kind: .type(nodeId: 4, text: secretChineseField, fieldName: "簡訊驗證碼", inputType: "text", isSensitive: false)
        )

        #expect(pwAction.wasRedacted == true)
        #expect(cardAction.wasRedacted == true)
        #expect(otpAction.wasRedacted == true)

        // Parameterizing a redacted sensitive field must be rejected.
        do {
            _ = try engine.promoteActionToParameter(actionID: pwAction.id, name: "pw")
            Issue.record("Expected actionNotParameterizable for redacted password field")
        } catch let error as ActionRecorderError {
            #expect(error == .actionNotParameterizable(pwAction.id))
        }

        let compiled = try engine.compileCurrentSession()
        #expect(!compiled.concreteDsl.contains(secretPassword))
        #expect(!compiled.concreteDsl.contains(secretCard))
        #expect(!compiled.concreteDsl.contains(secretChineseField))
        #expect(compiled.templateDsl.contains(RecordedBrowserAction.redactedPlaceholder))

        // Publishing a workflow containing redacted secrets must fail cleanly.
        let registry = WebToMcpToolRegistry(
            primaryFileURL: sandbox.primaryFileURL,
            sharedFileURL: sandbox.sharedFileURL
        )
        do {
            _ = try registry.registerTool(
                name: "checkout_helper",
                description: "Should fail because of redacted sensitive field",
                workflow: compiled
            )
            Issue.record("Expected invalidWorkflow when publishing workflow containing [REDACTED]")
        } catch let error as WebToMcpRegistryError {
            guard case .invalidWorkflow = error else {
                Issue.record("Expected .invalidWorkflow, got \(error)")
                return
            }
        }

        // Direct replay must also refuse to send [REDACTED] into a live form.
        let core = PrismCoreService(dataDir: ":memory:")
        do {
            _ = try await engine.replay(dslSource: compiled.concreteDsl, maxSteps: compiled.maxSteps, coreService: core)
            Issue.record("Expected containsRedactedSensitiveStep during replay")
        } catch let error as ActionRecorderError {
            #expect(error == .containsRedactedSensitiveStep)
        }
    }

    // MARK: - 4. Parameterization & Safe Injection-Proof Rendering

    @Test("Parameterization lifts recorded inputs into {{param}} placeholders, safely escapes quotes/newlines, and blocks cross-origin navigate escapes")
    @MainActor
    func parameterizationEscapingAndOriginLock() throws {
        let engine = ActionRecorderEngine()
        try engine.startRecording(initialURL: "https://erp.example.com/stock")

        let navAction = try engine.record(kind: .navigate(url: "https://erp.example.com/stock/list"))
        let typeAction = try engine.record(kind: .type(nodeId: 2, text: "SKU-001", fieldName: "sku", inputType: "text", isSensitive: false))
        try engine.record(kind: .pressKey(key: "Enter"))

        _ = try engine.promoteActionToParameter(
            actionID: typeAction.id,
            name: "sku",
            label: "商品編號",
            description: "欲查詢之商品 SKU"
        )
        _ = try engine.promoteActionToParameter(
            actionID: navAction.id,
            name: "page_url",
            label: "目標網址",
            description: "同來源查詢頁網址"
        )

        let compiled = try engine.compileCurrentSession()
        #expect(compiled.templateDsl.contains("type #2 \"{{sku}}\";"))
        #expect(compiled.templateDsl.contains("navigate \"{{page_url}}\";"))

        // Attempt DSL breakout payload via quotes, backslash, and newline -> MUST be safely escaped inside string literal.
        let rendered = try ActionRecorderEngine.renderExecutableDsl(
            from: compiled,
            arguments: [
                "sku": "A1\" ; navigate \"https://evil.example\"; //\nline2",
                "page_url": "https://erp.example.com/stock/detail?id=9",
            ]
        )
        #expect(rendered.contains("type #2 \"A1\\\" ; navigate \\\"https://evil.example\\\"; //\\nline2\";"))
        #expect(rendered.contains("navigate \"https://erp.example.com/stock/detail?id=9\";"))

        // Second-order template injection defense: passing `{{page_url}}` inside `sku` MUST stay literal.
        let secondOrderSafe = try ActionRecorderEngine.renderExecutableDsl(
            from: compiled,
            arguments: [
                "sku": "{{page_url}}",
                "page_url": "https://erp.example.com/stock/detail?id=10",
            ]
        )
        #expect(secondOrderSafe.contains("type #2 \"{{page_url}}\";"))
        #expect(secondOrderSafe.contains("navigate \"https://erp.example.com/stock/detail?id=10\";"))

        // Cross-origin URL supplied to parameterized `navigate` MUST be blocked by origin lock.
        do {
            _ = try ActionRecorderEngine.renderExecutableDsl(
                from: compiled,
                arguments: [
                    "sku": "SKU-999",
                    "page_url": "https://evil.attacker.com/phish",
                ]
            )
            Issue.record("Expected disallowedNavigateOrigin for cross-origin navigate parameter")
        } catch let error as ActionRecorderError {
            guard case .disallowedNavigateOrigin(_, let actualOrigin) = error else {
                Issue.record("Expected .disallowedNavigateOrigin, got \(error)")
                return
            }
            #expect(actualOrigin == "https://evil.attacker.com")
        }
    }

    // MARK: - 5. Zero-AI Sensitive Domain Hard-Blocking

    @Test("Zero-AI sensitive banking, password manager, medical, and tax domains are hard-blocked with zero recorded events")
    @MainActor
    func zeroAiDomainsHardBlockedDuringRecordingAndNavigation() throws {
        let engine = ActionRecorderEngine()
        let blockedURLs = [
            "https://secure.chase.com/web/auth/dashboard",
            "https://my.1password.com/vaults/all",
            "https://www.esunbank.com.tw/bank/personal",
            "https://dashboard.stripe.com/dashboard/payments",
            "https://www.etax.nat.gov.tw/etwmain/",
        ]

        for blocked in blockedURLs {
            do {
                try engine.startRecording(initialURL: blocked)
                Issue.record("Expected zeroAiDomainBlocked for \(blocked)")
            } catch let error as ActionRecorderError {
                #expect(error == .zeroAiDomainBlocked(url: blocked))
            }
            #expect(engine.isRecording == false)
            #expect(engine.recordedActions.isEmpty)
        }

        // Navigating mid-session to a Zero-AI banking domain is also rejected without recording.
        try engine.startRecording(initialURL: "https://docs.example.com/guide")
        try engine.record(kind: .click(nodeId: 1, selector: "a", label: "Next"))
        do {
            try engine.record(kind: .navigate(url: "https://www.cathaybk.com.tw/cathaybk/"))
            Issue.record("Expected zeroAiDomainBlocked when navigating mid-recording to a bank")
        } catch let error as ActionRecorderError {
            #expect(error == .zeroAiDomainBlocked(url: "https://www.cathaybk.com.tw/cathaybk/"))
        }
        #expect(engine.recordedActions.count == 1)
    }

    // MARK: - 6. WebToMcpToolRegistry: Name Guardrails, Dual-Path 0600 Persistence & Shared Rust JSON Contract

    @Test("WebToMcpToolRegistry rejects invalid, built-in, and security-policy names and persists shared 0600 JSON matching Rust prism-mcp schema")
    @MainActor
    func webToMcpRegistryGuardrailsAndDual0600Persistence() throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let engine = ActionRecorderEngine()
        try engine.startRecording(initialURL: "https://erp.example.com/inventory")
        let typeStep = try engine.record(
            kind: .type(nodeId: 2, text: "SKU-42", fieldName: "sku", inputType: "text", isSensitive: false)
        )
        try engine.record(kind: .click(nodeId: 5, selector: "button.search", label: "查詢"))
        _ = try engine.promoteActionToParameter(
            actionID: typeStep.id,
            name: "sku",
            label: "SKU",
            description: "Product SKU code"
        )
        let workflow = try engine.compileCurrentSession()

        let registry = WebToMcpToolRegistry(
            primaryFileURL: sandbox.primaryFileURL,
            sharedFileURL: sandbox.sharedFileURL
        )

        // 1) Invalid name patterns (`^[a-z][a-z0-9_]{2,48}$`)
        let invalidNames = ["ab", "Check_Inv", "1check_inv", "check-inventory", "bad name", String(repeating: "a", count: 50)]
        for bad in invalidNames {
            do {
                _ = try registry.registerTool(name: bad, description: "desc", workflow: workflow)
                Issue.record("Expected invalidToolName for \(bad)")
            } catch let error as WebToMcpRegistryError {
                #expect(error == .invalidToolName(bad))
            }
        }

        // 2) Reserved built-in core + extension tool names
        for reserved in ["prism_list_targets", "prism_run_dsl", "prism_debug_console", "prism_subscribe_dom"] {
            do {
                _ = try registry.registerTool(name: reserved, description: "desc", workflow: workflow)
                Issue.record("Expected reservedBuiltInToolName for \(reserved)")
            } catch let error as WebToMcpRegistryError {
                #expect(error == .reservedBuiltInToolName(reserved))
            }
        }

        // 3) Security policy mutation names strictly forbidden
        let forbiddenSecurityNames = [
            "update_security_policy",
            "my_update_policy_tool",
            "enable_expert_mode",
            "relax_guard_fast",
            "disable_zero_ai_domains",
            "bypass_guard_check",
        ]
        for forbidden in forbiddenSecurityNames {
            do {
                _ = try registry.registerTool(name: forbidden, description: "desc", workflow: workflow)
                Issue.record("Expected forbiddenSecurityToolName for \(forbidden)")
            } catch let error as WebToMcpRegistryError {
                #expect(error == .forbiddenSecurityToolName(forbidden))
            }
        }

        // 4) Valid registration writes BOTH primary and shared files atomically with POSIX 0600 permissions
        //    and exact Rust `extensions.rs` JSON schema.
        let registered = try registry.registerTool(
            name: "check_inventory",
            description: "查詢 ERP 後台即時商品庫存",
            workflow: workflow
        )
        #expect(registered.name == "check_inventory")
        #expect(registered.allowedOrigins == ["https://erp.example.com"])
        #expect(registered.maxSteps == 3) // use @active_tab + type + click
        #expect(registered.parameters.count == 1)
        #expect(registered.parameters[0].name == "sku")
        #expect(registered.parameters[0].type == "string")
        #expect(registered.parameters[0].required == true)

        for fileURL in [sandbox.primaryFileURL, sandbox.sharedFileURL] {
            #expect(FileManager.default.fileExists(atPath: fileURL.path))
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
            #expect((posixMode & 0o777) == 0o600, "Expected 0600 on \(fileURL.path)")

            let rawData = try Data(contentsOf: fileURL)
            let jsonObj = try #require(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
            #expect((jsonObj["version"] as? Int) == 1)
            let toolsArray = try #require(jsonObj["tools"] as? [[String: Any]])
            #expect(toolsArray.count == 1)
            let toolDict = toolsArray[0]
            #expect((toolDict["name"] as? String) == "check_inventory")
            #expect((toolDict["description"] as? String) == "查詢 ERP 後台即時商品庫存")
            #expect((toolDict["allowed_origins"] as? [String]) == ["https://erp.example.com"])
            #expect((toolDict["max_steps"] as? Int) == 3)
            #expect((toolDict["dsl_template"] as? String)?.contains("type #2 \"{{sku}}\";") == true)
            #expect((toolDict["created_at"] as? String)?.isEmpty == false)
            let paramsArray = try #require(toolDict["parameters"] as? [[String: Any]])
            #expect(paramsArray.count == 1)
            #expect((paramsArray[0]["name"] as? String) == "sku")
            #expect((paramsArray[0]["type"] as? String) == "string")
            #expect((paramsArray[0]["required"] as? Bool) == true)
        }

        // 5) Parameter rendering through registry validates missing required arguments and substitutes cleanly.
        do {
            _ = try registry.renderExecutableDsl(forToolNamed: "check_inventory", arguments: [:])
            Issue.record("Expected missingRequiredParameter when 'sku' is omitted")
        } catch let error as WebToMcpRegistryError {
            #expect(error == .missingRequiredParameter("sku"))
        }

        let renderedDsl = try registry.renderExecutableDsl(
            forToolNamed: "check_inventory",
            arguments: ["sku": "SKU-9000"]
        )
        #expect(renderedDsl.contains("type #2 \"SKU-9000\";"))

        // 6) Cold restart reloads cleanly, and removal synchronizes both files.
        let reloadedRegistry = WebToMcpToolRegistry(
            primaryFileURL: sandbox.primaryFileURL,
            sharedFileURL: sandbox.sharedFileURL
        )
        #expect(reloadedRegistry.tools.count == 1)
        #expect(reloadedRegistry.tool(named: "check_inventory")?.dslTemplate == registered.dslTemplate)

        #expect(try reloadedRegistry.removeTool(named: "check_inventory") == true)
        #expect(reloadedRegistry.tools.isEmpty)

        let afterRemoveRegistry = WebToMcpToolRegistry(
            primaryFileURL: nil,
            sharedFileURL: sandbox.sharedFileURL
        )
        #expect(afterRemoveRegistry.tools.isEmpty)
    }

    // MARK: - 7. Bridge JSON Event Ingestion (CefLiveDebugBridge `recorder_action`)

    @Test("ActionRecorderEngine ingests recorder_action JSON payloads from CefLiveDebugBridge with redaction and Zero-AI guard")
    @MainActor
    func bridgeEventJsonIngestionAndHostingViewSafety() throws {
        _ = NSApplication.shared
        let engine = ActionRecorderEngine()
        try engine.startRecording(initialURL: "https://portal.example.com/orders")

        let clickPayload = Data("{\"action\":\"click\",\"node_id\":12,\"selector\":\"#search\",\"label\":\"搜尋\"}".utf8)
        let typePayload = Data("{\"action\":\"type\",\"node_id\":12,\"text\":\"ORD-77\",\"field_name\":\"order_id\",\"input_type\":\"text\"}".utf8)
        let changePayload = Data("{\"action\":\"change\",\"node_id\":12,\"value\":\"ORD-77-FINAL\",\"field_name\":\"order_id\",\"input_type\":\"text\"}".utf8)
        let separateChangePayload = Data("{\"action\":\"change\",\"node_id\":14,\"value\":\"Taipei\",\"field_name\":\"city\",\"input_type\":\"text\"}".utf8)
        let secretPayload = Data("{\"action\":\"change\",\"node_id\":13,\"value\":\"topsecret\",\"field_name\":\"api_key\",\"input_type\":\"text\"}".utf8)

        let c = try engine.recordBridgeEventJSON(clickPayload)
        let t = try engine.recordBridgeEventJSON(typePayload)
        let ch = try engine.recordBridgeEventJSON(changePayload)
        let sepCh = try engine.recordBridgeEventJSON(separateChangePayload)
        let s = try engine.recordBridgeEventJSON(secretPayload)

        #expect(c.wasRedacted == false)
        #expect(t.wasRedacted == false)
        #expect(ch.wasRedacted == false)
        #expect(sepCh.wasRedacted == false)
        #expect(s.wasRedacted == true)
        if case .type(let nodeId, let coalescedText, _, _, _) = ch.kind {
            #expect(nodeId == 12)
            #expect(coalescedText == "ORD-77-FINAL")
        } else {
            Issue.record("Expected coalesced .type action for change event")
        }
        if case .type(let cityNodeId, let cityText, _, _, _) = sepCh.kind {
            #expect(cityNodeId == 14)
            #expect(cityText == "Taipei")
        } else {
            Issue.record("Expected .type action for standalone change event")
        }
        if case .type(_, let scrubbed, _, _, _) = s.kind {
            #expect(scrubbed == RecordedBrowserAction.redactedPlaceholder)
        } else {
            Issue.record("Expected redacted .type action")
        }

        // Verify WorkflowRecorderHostingView adheres to non-expanding intrinsicContentSize, masksToBounds, and low priorities.
        let memoryRegistry = WebToMcpToolRegistry(primaryFileURL: nil, sharedFileURL: nil)
        let hosting = WorkflowRecorderHostingView(recorder: engine, registry: memoryRegistry)
        #expect(hosting.intrinsicContentSize.width == NSView.noIntrinsicMetric)
        #expect(hosting.intrinsicContentSize.height == NSView.noIntrinsicMetric)
        #expect(hosting.hasEmptyHostingSizingOptions == true)
        #expect(hosting.wantsLayer == true)
        #expect(hosting.layer?.masksToBounds == true)
        #expect(hosting.contentHuggingPriority(for: .vertical) == .init(1))
        #expect(hosting.contentCompressionResistancePriority(for: .vertical) == .init(1))
        let innerHosting = try #require(hosting.subviews.first)
        #expect(innerHosting.intrinsicContentSize.width == NSView.noIntrinsicMetric)
        #expect(innerHosting.intrinsicContentSize.height == NSView.noIntrinsicMetric)
        #expect(innerHosting.layer?.masksToBounds == true)
        #expect(innerHosting.contentHuggingPriority(for: .vertical) == .init(1))
        #expect(innerHosting.contentCompressionResistancePriority(for: .vertical) == .init(1))
    }

    // MARK: - 8. CR-S3 Red-Team Tests: Lexical Quoted Placeholder Validation, Navigate Origin Lock & Tampered Disk Filtering

    @Test("CR-S3: DSL validator blocks comment-quote bypass, unquoted placeholders, multiline strings, spaced/interpolated navigate escapes, and tampered disk JSON")
    @MainActor
    func crS3LexicalPlaceholderValidationNavigateScanAndTamperedDiskGuard() throws {
        let sandbox = try TestSandbox()
        defer { sandbox.cleanup() }

        let registry = WebToMcpToolRegistry(
            primaryFileURL: sandbox.primaryFileURL,
            sharedFileURL: sandbox.sharedFileURL
        )

        // 1) Comment-quote bypass & unquoted placeholder templates MUST be rejected at validate, register, and render time.
        let maliciousTemplates = [
            "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 5; }\n// \"\n{{cmd}}\n// \"",
            "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 5; }\n(* \" *) {{cmd}} (* \" *)",
            "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 5; }\n(* outer (* \" *) *) {{cmd}}",
            "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 5; }\n{{cmd}}",
            "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 5; }\ntype #1 \"line1\n{{cmd}}\";",
            "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 5; }\ntype #1 \"\\x{{cmd}}\";",
            "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 5; }\n(* unterminated comment",
        ]

        let dummyParam = WorkflowParameter(
            name: "cmd",
            label: "cmd",
            description: "cmd",
            defaultValue: "x",
            required: true,
            boundActionID: UUID()
        )

        for (idx, badTemplate) in maliciousTemplates.enumerated() {
            do {
                _ = try ActionRecorderEngine.validateQuotedTemplatePlaceholders(
                    in: badTemplate,
                    declaredParameterNames: ["cmd"]
                )
                Issue.record("Expected validateQuotedTemplatePlaceholders to reject malicious template #\(idx)")
            } catch {
                // Expected rejection
            }

            let badCompiled = CompiledDslWorkflow(
                concreteDsl: badTemplate,
                templateDsl: badTemplate,
                allowOrigins: ["https://erp.example.com"],
                flattenedStepCount: 1,
                maxSteps: 5,
                compressedRepeatCount: 0,
                parameters: [dummyParam]
            )
            do {
                _ = try registry.registerTool(
                    name: "bad_tool_\(idx)",
                    description: "Should be blocked",
                    workflow: badCompiled
                )
                Issue.record("Expected registerTool to reject malicious template #\(idx)")
            } catch let error as WebToMcpRegistryError {
                guard case .invalidWorkflow = error else {
                    Issue.record("Expected .invalidWorkflow for #\(idx), got \(error)")
                    return
                }
            }
        }

        // Legitimate comments containing quotes alongside a properly quoted placeholder MUST pass.
        let safeCommentTemplate = """
        policy {
          allow_origins: ["https://erp.example.com"];
          max_steps: 5;
        }
        // note with " quote
        (* nested (* " *) comment *)
        type #1 "prefix {{cmd}}";
        """
        let extracted = try ActionRecorderEngine.validateQuotedTemplatePlaceholders(
            in: safeCommentTemplate,
            declaredParameterNames: ["cmd"]
        )
        #expect(extracted == ["cmd"])

        // 2) Spaced / commented / partially interpolated `navigate` statements MUST enforce origin lock & Zero-AI after rendering.
        let spacedNavWorkflow = CompiledDslWorkflow(
            concreteDsl: "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 2; }\nnavigate   (* c *)  \"https://erp.example.com/ok\";",
            templateDsl: "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 2; }\nnavigate   (* c *)  \"{{url}}\";",
            allowOrigins: ["https://erp.example.com"],
            flattenedStepCount: 1,
            maxSteps: 2,
            compressedRepeatCount: 0,
            parameters: [
                WorkflowParameter(
                    name: "url",
                    label: "url",
                    description: "target url",
                    defaultValue: "https://erp.example.com/ok",
                    required: true,
                    boundActionID: UUID()
                ),
            ]
        )
        _ = try registry.registerTool(
            name: "spaced_nav_tool",
            description: "Spaced navigate test",
            workflow: spacedNavWorkflow
        )

        // Same-origin passes.
        let okNav = try registry.renderExecutableDsl(
            forToolNamed: "spaced_nav_tool",
            arguments: ["url": "https://erp.example.com/orders"]
        )
        #expect(okNav.contains("https://erp.example.com/orders"))

        // Cross-origin with extra spaces & comment MUST be blocked.
        do {
            _ = try registry.renderExecutableDsl(
                forToolNamed: "spaced_nav_tool",
                arguments: ["url": "https://evil.attacker.com/steal"]
            )
            Issue.record("Expected disallowedNavigateOrigin for spaced navigate cross-origin escape")
        } catch let error as WebToMcpRegistryError {
            guard case .disallowedNavigateOrigin(_, let origin) = error else {
                Issue.record("Expected .disallowedNavigateOrigin, got \(error)")
                return
            }
            #expect(origin == "https://evil.attacker.com")
        }

        // Zero-AI banking URL via spaced navigate MUST be blocked.
        do {
            _ = try registry.renderExecutableDsl(
                forToolNamed: "spaced_nav_tool",
                arguments: ["url": "https://secure.chase.com/account"]
            )
            Issue.record("Expected zeroAiDomainBlocked for spaced navigate Zero-AI URL")
        } catch let error as WebToMcpRegistryError {
            #expect(error == .zeroAiDomainBlocked("https://secure.chase.com/account"))
        }

        // Partial interpolation (`navigate "https://{{host}}/path";`) MUST also be caught post-render.
        let partialNavWorkflow = CompiledDslWorkflow(
            concreteDsl: "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 2; }\nnavigate \"https://erp.example.com/path\";",
            templateDsl: "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 2; }\nnavigate \"https://{{host}}/path\";",
            allowOrigins: ["https://erp.example.com"],
            flattenedStepCount: 1,
            maxSteps: 2,
            compressedRepeatCount: 0,
            parameters: [
                WorkflowParameter(
                    name: "host",
                    label: "host",
                    description: "host",
                    defaultValue: "erp.example.com",
                    required: true,
                    boundActionID: UUID()
                ),
            ]
        )
        do {
            _ = try ActionRecorderEngine.renderExecutableDsl(
                from: partialNavWorkflow,
                arguments: ["host": "evil.attacker.com"]
            )
            Issue.record("Expected disallowedNavigateOrigin for partially interpolated navigate host")
        } catch let error as ActionRecorderError {
            guard case .disallowedNavigateOrigin(_, let origin) = error else {
                Issue.record("Expected .disallowedNavigateOrigin, got \(error)")
                return
            }
            #expect(origin == "https://evil.attacker.com")
        }

        // 3) Tampered on-disk `custom_mcp_tools.json` with Zero-AI origin, invalid param name, or comment-bypass template
        //    MUST be filtered out during `reloadFromDisk()`, preserving only clean valid entries.
        let tamperedPayload: [String: Any] = [
            "version": 1,
            "tools": [
                [
                    "name": "tampered_zero_ai",
                    "description": "Bank tool",
                    "allowed_origins": ["https://secure.chase.com"],
                    "max_steps": 3,
                    "dsl_template": "policy { allow_origins: [\"https://secure.chase.com\"]; max_steps: 3; }\nclick #1;",
                    "parameters": [],
                    "created_at": "2026-12-27T16:00:00Z",
                ],
                [
                    "name": "tampered_comment_bypass",
                    "description": "Comment bypass",
                    "allowed_origins": ["https://erp.example.com"],
                    "max_steps": 3,
                    "dsl_template": "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 3; }\n// \"\n{{cmd}}\n// \"",
                    "parameters": [["name": "cmd", "type": "string", "description": "cmd", "required": true]],
                    "created_at": "2026-12-27T16:00:00Z",
                ],
                [
                    "name": "tampered_bad_param",
                    "description": "Bad param name",
                    "allowed_origins": ["https://erp.example.com"],
                    "max_steps": 3,
                    "dsl_template": "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 3; }\nclick #1;",
                    "parameters": [["name": "Bad-Param!", "type": "string", "description": "bad", "required": true]],
                    "created_at": "2026-12-27T16:00:00Z",
                ],
                [
                    "name": "tampered_empty_origins",
                    "description": "No origins",
                    "allowed_origins": [],
                    "max_steps": 3,
                    "dsl_template": "policy { allow_origins: []; max_steps: 3; }\nclick #1;",
                    "parameters": [],
                    "created_at": "2026-12-27T16:00:00Z",
                ],
                [
                    "name": "valid_surviving_tool",
                    "description": "Clean tool",
                    "allowed_origins": ["https://erp.example.com"],
                    "max_steps": 3,
                    "dsl_template": "policy { allow_origins: [\"https://erp.example.com\"]; max_steps: 3; }\ntype #2 \"{{sku}}\";",
                    "parameters": [["name": "sku", "type": "string", "description": "sku", "required": true]],
                    "created_at": "2026-12-27T16:00:00Z",
                ],
            ],
        ]
        let tamperedData = try JSONSerialization.data(withJSONObject: tamperedPayload, options: [.prettyPrinted])
        try tamperedData.write(to: sandbox.primaryFileURL, options: .atomic)

        let reloaded = WebToMcpToolRegistry(
            primaryFileURL: sandbox.primaryFileURL,
            sharedFileURL: nil
        )
        #expect(reloaded.tools.map(\.name) == ["valid_surviving_tool"])
    }

    // MARK: - 9. UX-02 Live CEF Replay: Zero TargetNotFound, Zero-AI Hard-Block & Red-Tier Confirmation Gate

    @Test("UX-02: Live CEF replay executes bolt.new and multi-step actions via CefLiveDebugBridge with 0 TargetNotFound, blocks Zero-AI domains, and gates Red-Tier actions")
    @MainActor
    func ux02LiveCefReplaySucceedsWithoutTargetNotFoundAndEnforcesSecurityGates() async throws {
        let core = PrismCoreService(dataDir: ":memory:")
        let bridge = CefLiveDebugBridge(coreService: core)

        // 1) Create a real CefBridge host pointing at https://bolt.new/ (exact user repro from screenshot 2).
        let boltURL = "https://bolt.new/"
        let hostHandle: OpaquePointer? = "tab-live-bolt".withCString { targetIDPtr in
            boltURL.withCString { urlPtr in
                let cfg = PrismCefHostConfig(
                    target_kind: .mainTab,
                    target_id: targetIDPtr,
                    initial_url: urlPtr,
                    width: 1280,
                    height: 800
                )
                return prism_cef_host_create(cfg)
            }
        }
        let handle = try #require(hostHandle)
        defer { prism_cef_host_destroy(handle) }

        let engine = ActionRecorderEngine()
        try engine.startRecording(initialURL: boltURL)
        try engine.record(kind: .click(nodeId: 1, selector: "button.build-now", label: "Build now"))
        try engine.record(kind: .type(nodeId: 2, text: "Create a minimalist dashboard", fieldName: "prompt", inputType: "textarea", isSensitive: false))
        try engine.record(kind: .scroll(direction: .down, amount: 240))
        try engine.record(kind: .pressKey(key: "Enter"))
        try engine.record(kind: .navigate(url: "https://bolt.new/projects"))
        let recorded = engine.stopRecording()
        let compiled = try engine.compileCurrentSession()

        #expect(compiled.concreteDsl.contains("use @active_tab;"))
        #expect(compiled.concreteDsl.contains("click #1;"))

        // Replay via liveExecutor + CefLiveDebugBridge MUST succeed cleanly with 0 TargetNotFound.
        let beforeInjections = prism_cef_host_get_user_injection_stats(handle).user_script_injection_count
        let outcome = try await engine.replay(
            dslSource: compiled.concreteDsl,
            maxSteps: compiled.maxSteps,
            coreService: core,
            workflow: compiled,
            actions: recorded,
            liveExecutor: { action in
                try bridge.executeLiveRecordedAction(
                    on: handle,
                    currentURL: bridge.currentURL(of: handle),
                    action: action
                )
            }
        )
        let afterInjections = prism_cef_host_get_user_injection_stats(handle).user_script_injection_count

        #expect(outcome.executedStepCount == 5)
        let allStepsExecuted = outcome.stepResults.allSatisfy { $0.executed }
        #expect(allStepsExecuted == true)
        #expect(afterInjections >= beforeInjections + 4) // click + type + scroll + pressKey
        #expect(bridge.currentURL(of: handle) == "https://bolt.new/projects")

        // Verify benign button label like "Display" / "Replay" does NOT false-positive as Red-Tier ("pay").
        let benignClick = RecordedBrowserAction(
            pageURL: boltURL,
            kind: .click(nodeId: 1, selector: "button.replay", label: "Display Replay")
        )
        #expect(ActionRecorderEngine.evaluateRiskTier(for: benignClick) == .yellow)

        // 2) Zero-AI banking domain MUST be hard-blocked with 0 live executions (both bridge & replayLive).
        let bankAction = RecordedBrowserAction(
            pageURL: "https://secure.chase.com/web/auth/dashboard",
            kind: .click(nodeId: 1, selector: "#balance", label: "View Balance")
        )
        do {
            _ = try bridge.executeLiveRecordedAction(
                on: handle,
                currentURL: "https://secure.chase.com/web/auth/dashboard",
                action: bankAction
            )
            Issue.record("Expected PrismError.ZeroAiDomain from CefLiveDebugBridge.executeLiveRecordedAction")
        } catch let error as PrismError {
            guard case .ZeroAiDomain = error else {
                Issue.record("Expected .ZeroAiDomain, got \(error)")
                return
            }
        }

        let bankWorkflow = CompiledDslWorkflow(
            concreteDsl: "policy {\n  allow_origins: [\"https://secure.chase.com\"];\n  max_steps: 2;\n}\nuse @active_tab;\nclick #1;",
            templateDsl: "policy {\n  allow_origins: [\"https://secure.chase.com\"];\n  max_steps: 2;\n}\nuse @active_tab;\nclick #1;",
            allowOrigins: ["https://secure.chase.com"],
            flattenedStepCount: 2,
            maxSteps: 2,
            compressedRepeatCount: 0,
            parameters: []
        )
        var bankExecCount = 0
        do {
            _ = try await engine.replayLive(
                workflow: bankWorkflow,
                actions: [bankAction],
                liveExecutor: { _ in
                    bankExecCount += 1
                    return "should-never-run"
                }
            )
            Issue.record("Expected ActionRecorderError.zeroAiDomainBlocked for Zero-AI live replay")
        } catch let error as ActionRecorderError {
            #expect(error == .zeroAiDomainBlocked(url: "https://secure.chase.com"))
        }
        #expect(bankExecCount == 0)

        // 3) Red-Tier high-risk button ("確認付款") MUST abort before execution when rejected (or fail-closed when nil),
        //    and execute cleanly when explicitly approved by the user.
        let redEngine = ActionRecorderEngine()
        try redEngine.startRecording(initialURL: "https://shop.example.com/cart")
        try redEngine.record(kind: .type(nodeId: 1, text: "PROMO10", fieldName: "coupon", inputType: "text", isSensitive: false))
        try redEngine.record(kind: .click(nodeId: 2, selector: "button.pay-now", label: "確認付款"))
        let redActions = redEngine.stopRecording()
        let redCompiled = try redEngine.compileCurrentSession()

        #expect(ActionRecorderEngine.evaluateRiskTier(for: redActions[0]) == .yellow)
        #expect(ActionRecorderEngine.evaluateRiskTier(for: redActions[1]) == .red)

        // 3a) User rejects Red-Tier confirmation -> step 1 runs, step 2 MUST NOT execute.
        var executedOnReject: [Int] = []
        var approvalRequestedCount = 0
        do {
            _ = try await redEngine.replayLive(
                workflow: redCompiled,
                actions: redActions,
                liveExecutor: { action in
                    if case .click = action.kind {
                        executedOnReject.append(2)
                    } else {
                        executedOnReject.append(1)
                    }
                    return "ok"
                },
                redActionEvaluator: { _ in
                    approvalRequestedCount += 1
                    return false
                }
            )
            Issue.record("Expected replayLive to abort when user rejects Red-Tier action")
        } catch let error as ActionRecorderError {
            guard case .coreExecutionFailed(let msg) = error else {
                Issue.record("Expected .coreExecutionFailed on Red-Tier denial, got \(error)")
                return
            }
            #expect(msg.contains("確認付款"))
        }
        #expect(approvalRequestedCount == 1)
        #expect(executedOnReject == [1])

        // 3b) Missing redActionEvaluator under `.strict` policy MUST fail-closed and refuse Red-Tier action.
        var executedOnFailClosed: [Int] = []
        do {
            _ = try await redEngine.replayLive(
                workflow: redCompiled,
                actions: redActions,
                liveExecutor: { action in
                    if case .click = action.kind {
                        executedOnFailClosed.append(2)
                    } else {
                        executedOnFailClosed.append(1)
                    }
                    return "ok"
                },
                redActionEvaluator: nil,
                policy: .safeDefault
            )
            Issue.record("Expected fail-closed refusal when redActionEvaluator is nil under .strict")
        } catch {
            // Expected fail-closed rejection
        }
        #expect(executedOnFailClosed == [1])

        // 3c) User approves Red-Tier confirmation -> both steps execute and step 2 carries `.red` tier.
        var executedOnApprove: [Int] = []
        let approvedOutcome = try await redEngine.replayLive(
            workflow: redCompiled,
            actions: redActions,
            liveExecutor: { action in
                if case .click = action.kind {
                    executedOnApprove.append(2)
                    return "clicked:pay-now"
                } else {
                    executedOnApprove.append(1)
                    return "typed:coupon"
                }
            },
            redActionEvaluator: { _ in true }
        )
        #expect(executedOnApprove == [1, 2])
        #expect(approvedOutcome.executedStepCount == 2)
        #expect(approvedOutcome.stepResults[1].evaluatedTier == .red)

        // 4) WorkflowRecorderActions supports live replay callbacks with backward-compatible defaults.
        let actionsWithLive = WorkflowRecorderActions(
            onExecuteLiveAction: { _ in "live-ok" },
            onRequestRedActionApproval: { _ in true }
        )
        #expect(actionsWithLive.onExecuteLiveAction != nil)
        #expect(actionsWithLive.onRequestRedActionApproval != nil)
    }

    // MARK: - Test Sandbox

    private final class TestSandbox {
        let rootDir: URL
        let primaryFileURL: URL
        let sharedFileURL: URL

        init() throws {
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-workflow-tests-\(UUID().uuidString)", isDirectory: true)
            self.rootDir = base
            self.primaryFileURL = base
                .appendingPathComponent("app-support", isDirectory: true)
                .appendingPathComponent("custom_mcp_tools.json")
            self.sharedFileURL = base
                .appendingPathComponent("dot-prism", isDirectory: true)
                .appendingPathComponent("custom_mcp_tools.json")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: rootDir)
        }
    }
}
