import AppKit
import Foundation
import JavaScriptCore
import PrismAppCore
import PrismCoreService
import Testing

@Suite("Multi-AI Tab Relay & Remote MCP Gateway Tests")
struct MultiAiRelayTests {
    private static let httpsPrefix = "https" + "://"

    // MARK: - 1. Ping-Pong Execution & Prompt Injection Sanitization

    @Test("Ping-Pong relay completes 2 rounds between two AI tabs with sanitized delimiters")
    @MainActor
    func pingPongRelayCompletesRoundsWithSanitizedDelimiters() async throws {
        let hostA = ["alpha", "relay", "test"].joined(separator: ".")
        let hostB = ["beta", "relay", "test"].joined(separator: ".")
        let originA = Self.httpsPrefix + hostA
        let originB = Self.httpsPrefix + hostB
        let transport = MockRelayTransport(tabs: [
            "tab-a": RelayTabInspectionSnapshot(targetID: "tab-a", url: "\(originA)/app", title: "Gemini"),
            "tab-b": RelayTabInspectionSnapshot(targetID: "tab-b", url: "\(originB)/c/1", title: "ChatGPT"),
        ])

        let registry = WebAiAdapterRegistry(storageFileURL: nil)
        let engine = MultiAiRelayEngine(adapterRegistry: registry)
        engine.pollIntervalMs = 10

        let participants = [
            MultiAiRelayParticipant(
                targetID: "tab-a",
                displayName: "Gemini",
                provider: .geminiWeb,
                allowedOrigin: originA,
                rolePrompt: "請提出反方觀點"
            ),
            MultiAiRelayParticipant(
                targetID: "tab-b",
                displayName: "ChatGPT",
                provider: .chatgptWeb,
                allowedOrigin: originB,
                rolePrompt: "請回應並補充"
            ),
        ]

        let guardrails = MultiAiRelayGuardrails(
            maxRounds: 2,
            perTurnTimeoutSeconds: 10,
            domStabilityWindowMs: 200,
            maxForwardedChars: 1024,
            requireHumanApprovalPerTurn: false
        )

        try await engine.start(
            participants: participants,
            initialPrompt: "評估 Rust vs Go 做邊緣代理",
            mode: .pingPong,
            guardrails: guardrails,
            transport: transport
        )

        #expect(engine.state == .completed(totalRounds: 2))
        #expect(engine.transcript.count == 4)
        #expect(engine.transcript[0].senderTargetID == "tab-a")
        #expect(engine.transcript[1].senderTargetID == "tab-b")
        #expect(transport.sentPrompts.count == 4)
        #expect(transport.sentPrompts[1].text.contains("[Prism Multi-AI Relay | Round 1/2 | From: Gemini]"))
        #expect(transport.sentPrompts[1].text.contains("請回應並補充"))

        let md = engine.exportTranscriptMarkdown()
        #expect(md.contains("Project Prism Multi-AI Relay"))
        #expect(md.contains("Round 2"))
    }

    // MARK: - 2. Zero-AI & Incognito Fail-Closed Enforcement

    @Test("Relay hard-blocks Zero-AI banking tabs and Incognito tabs")
    @MainActor
    func relayHardBlocksZeroAiAndIncognitoTabs() async throws {
        let bankHost = ["secure", "chase", "com"].joined(separator: ".")
        let safeHost = ["alpha", "relay", "test"].joined(separator: ".")
        let bankOrigin = Self.httpsPrefix + bankHost
        let safeOrigin = Self.httpsPrefix + safeHost
        let transport = MockRelayTransport(tabs: [
            "tab-bank": RelayTabInspectionSnapshot(targetID: "tab-bank", url: "\(bankOrigin)/dashboard", title: "Bank"),
            "tab-safe": RelayTabInspectionSnapshot(targetID: "tab-safe", url: "\(safeOrigin)/app", title: "Gemini"),
            "tab-incognito": RelayTabInspectionSnapshot(targetID: "tab-incognito", url: "\(safeOrigin)/app", title: "Private", isIncognito: true),
        ])

        let engine = MultiAiRelayEngine(adapterRegistry: WebAiAdapterRegistry(storageFileURL: nil))

        do {
            try await engine.start(
                participants: [
                    MultiAiRelayParticipant(targetID: "tab-bank", displayName: "Bank", provider: .customRecorded, allowedOrigin: bankOrigin),
                    MultiAiRelayParticipant(targetID: "tab-safe", displayName: "Gemini", provider: .geminiWeb, allowedOrigin: safeOrigin),
                ],
                initialPrompt: "Test",
                mode: .pingPong,
                transport: transport
            )
            Issue.record("Expected zeroAiDomainBlocked")
        } catch let err as MultiAiRelayError {
            guard case .zeroAiDomainBlocked(let targetID, _) = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
            #expect(targetID == "tab-bank")
        }
        #expect(transport.sentPrompts.isEmpty)

        do {
            try await engine.start(
                participants: [
                    MultiAiRelayParticipant(targetID: "tab-incognito", displayName: "Private", provider: .geminiWeb, allowedOrigin: safeOrigin),
                    MultiAiRelayParticipant(targetID: "tab-safe", displayName: "Gemini", provider: .geminiWeb, allowedOrigin: safeOrigin),
                ],
                initialPrompt: "Test",
                mode: .pingPong,
                transport: transport
            )
            Issue.record("Expected incognitoTabForbidden")
        } catch let err as MultiAiRelayError {
            #expect(err == .incognitoTabForbidden(targetID: "tab-incognito"))
        }
    }

    // MARK: - 3. Prompt Injection Control-Char Scrubbing & Hard Cap Guardrails

    @Test("Sanitizer strips zero-width/bidi overrides and enforces maxForwardedChars and hardMaxRounds")
    @MainActor
    func sanitizerAndGuardrailClamping() {
        let guardrails = MultiAiRelayGuardrails(maxRounds: 999, perTurnTimeoutSeconds: 999, domStabilityWindowMs: 50, maxForwardedChars: 99_999)
        #expect(guardrails.maxRounds == MultiAiRelayGuardrails.hardMaxRounds)
        #expect(guardrails.perTurnTimeoutSeconds == MultiAiRelayGuardrails.hardMaxTurnTimeoutSeconds)
        #expect(guardrails.domStabilityWindowMs == MultiAiRelayGuardrails.minDomStabilityWindowMs)
        #expect(guardrails.maxForwardedChars == MultiAiRelayGuardrails.hardMaxForwardedChars)

        let dirty = "Hello\u{200B}\u{202E}World\u{0007}" + String(repeating: "A", count: 400)
        let wrapped = MultiAiRelayEngine.sanitizeAndWrapRelayMessage(
            rawText: dirty,
            senderDisplayName: "DeepSeek",
            round: 1,
            maxRounds: 3,
            receiverRolePrompt: "審查",
            maxChars: 256
        )
        #expect(!wrapped.contains("\u{200B}"))
        #expect(!wrapped.contains("\u{202E}"))
        #expect(!wrapped.contains("\u{0007}"))
        #expect(wrapped.contains("已達 Prism 安全字數上限截斷"))
    }

    // MARK: - 4. Custom 3-Point Adapter 0600 Persistence & Remote MCP Consent / Tunnel Helpers

    @Test("Custom 3-point web AI adapter persists with POSIX 0600 and Remote MCP Consent defaults to prism:read only")
    @MainActor
    func customAdapterPersistenceAndRemoteMcpSafety() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-relay-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("web_ai_adapters.json")
        let registry = WebAiAdapterRegistry(storageFileURL: fileURL)

        let customHost = ["chat", "custom-muse", "test"].joined(separator: ".")
        let saved = try registry.registerCustomAdapter(
            hostPattern: customHost,
            displayName: "Custom Muse",
            inputSelector: "textarea.prompt",
            sendButtonSelector: "button.send",
            responseContainerSelector: ".assistant-reply",
            provider: .museWeb
        )
        #expect(saved.provider == .museWeb)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect((mode & 0o777) == 0o600)

        let reloaded = WebAiAdapterRegistry(storageFileURL: fileURL)
        #expect(reloaded.adapter(forURL: Self.httpsPrefix + customHost + "/room")?.id == saved.id)

        // Remote MCP Consent Panel MUST pre-check ONLY `prism:read` (never `prism:act`).
        let prechecked = RemoteMcpConsentPanel.defaultPrecheckedScopes(from: [.read, .act, .debug])
        #expect(prechecked == [.read])

        // Quick Tunnel hostname parser extracts exact trycloudflare host.
        let tunnelHost = ["prism-alpha-42", "trycloudflare", "com"].joined(separator: ".")
        let sampleLog = "INF |  " + Self.httpsPrefix + tunnelHost + "  |"
        #expect(RemoteMcpTunnelController.extractQuickTunnelHostname(from: sampleLog) == tunnelHost)
    }

    // MARK: - 5. Gemini Sidebar Exclusion, Background Silent Mode & Live Side Panel Streaming Preview

    @Test("Gemini adapter and observe script strictly exclude bard-sidenav history lists, model-thoughts, and action buttons")
    @MainActor
    func geminiSidebarExclusionAndCleanExtraction() throws {
        let gemini = try #require(WebAiAdapterRegistry.shared.adapter(forURL: "https://gemini.google.com/app/test"))
        #expect(gemini.provider == .geminiWeb)
        // Broad `"article"` selector MUST be removed so unrelated cards/sidebars never match.
        #expect(gemini.responseContainerSelectors.contains("article") == false)
        #expect(gemini.responseContainerSelectors.contains("model-response message-content .markdown") == true)

        let script = LiveBrowserRelayTransport.buildObserveResponseScript(
            adapter: gemini,
            excludedPromptText: "早安，今天有什麼計畫？"
        )
        #expect(script.contains("bard-sidenav"))
        #expect(script.contains("conversations-list"))
        #expect(script.contains("mat-sidenav-content"))
        #expect(script.contains("model-thoughts"))
        #expect(script.contains("extractCleanText"))

        // Execute the exact generated JS against a minimal mock Gemini DOM in JavaScriptCore:
        // Case A: Gemini is still thinking (only left sidebar history + user query exist, zero model-response yet).
        // MUST return empty string — NEVER leak sidebar conversation titles as a fallback reply!
        let jsCtx = try #require(JSContext())
        let domHarness = """
        function makeEl(tag, opts) {
          opts = opts || {};
          var el = {
            nodeType: 1,
            tagName: tag.toUpperCase(),
            id: opts.id || '',
            className: opts.className || '',
            hidden: !!opts.hidden,
            attrs: opts.attrs || {},
            children: [],
            parentElement: null,
            parentNode: null,
            rect: opts.rect || { left: 320, right: 1100, width: 780, height: 120, bottom: 400 },
            _text: opts.text || '',
            getAttribute: function(k) { return this.attrs[k] || null; },
            getBoundingClientRect: function() { return this.rect; },
            appendChild: function(c) { c.parentElement = this; c.parentNode = this; this.children.push(c); return c; },
            removeChild: function(c) { var idx = this.children.indexOf(c); if (idx >= 0) { this.children.splice(idx, 1); c.parentElement = null; c.parentNode = null; } },
            contains: function(other) {
              var cur = other;
              while (cur) { if (cur === this) return true; cur = cur.parentElement; }
              return false;
            },
            cloneNode: function() {
              var copy = makeEl(this.tagName.toLowerCase(), {
                id: this.id, className: this.className, hidden: this.hidden,
                attrs: Object.assign({}, this.attrs), rect: this.rect, text: this._text
              });
              for (var i = 0; i < this.children.length; i++) { copy.appendChild(this.children[i].cloneNode(true)); }
              return copy;
            },
            querySelectorAll: function(sel) {
              var out = [];
              var parts = sel.split(',').map(function(s){ return s.trim(); });
              function matchesSimple(node, token) {
                if (!token) return false;
                if (token === '*') return true;
                if (token.indexOf(' ') >= 0) {
                  var chain = token.split(/\\s+/);
                  if (!matchesSimple(node, chain[chain.length - 1])) return false;
                  var cur = node.parentElement;
                  var ci = chain.length - 2;
                  while (cur && ci >= 0) {
                    if (matchesSimple(cur, chain[ci])) { ci--; }
                    cur = cur.parentElement;
                  }
                  return ci < 0;
                }
                if (token[0] === '#') { return node.id === token.slice(1); }
                if (token[0] === '.') { return (' ' + node.className + ' ').indexOf(' ' + token.slice(1) + ' ') >= 0; }
                if (token[0] === '[') {
                  var m = token.match(/^\\[([^=\\]*]+)(?:([\\*\\^]?)=['"]?([^'"\\]]+)['"]?)?\\]$/);
                  if (!m) return false;
                  var v = node.getAttribute(m[1]);
                  if (v === null) return false;
                  if (!m[3]) return true;
                  if (m[2] === '*') return v.indexOf(m[3]) >= 0;
                  return v === m[3];
                }
                return node.tagName.toLowerCase() === token.toLowerCase();
              }
              function walk(n) {
                for (var i = 0; i < n.children.length; i++) {
                  var ch = n.children[i];
                  for (var p = 0; p < parts.length; p++) {
                    if (matchesSimple(ch, parts[p])) { out.push(ch); break; }
                  }
                  walk(ch);
                }
              }
              walk(this);
              return out;
            },
            querySelector: function(sel) { var all = this.querySelectorAll(sel); return all.length ? all[0] : null; }
          };
          Object.defineProperty(el, 'innerText', {
            get: function() {
              if (this.children.length === 0) return this._text;
              var parts = [];
              if (this._text) parts.push(this._text);
              for (var i = 0; i < this.children.length; i++) {
                var ct = this.children[i].innerText;
                if (ct) parts.push(ct);
              }
              return parts.join('\\n');
            }
          });
          Object.defineProperty(el, 'textContent', {
            configurable: true,
            get: function() { return this.innerText; },
            set: function(v) { this._text = String(v || ''); this.children = []; }
          });
          return el;
        }
        var window = { innerWidth: 1280, innerHeight: 800, getComputedStyle: function() { return { display: 'block', visibility: 'visible', opacity: '1' }; } };
        var document = makeEl('html');
        document.hidden = true;
        var body = makeEl('body');
        document.body = body;
        document.appendChild(body);

        // Gemini left sidebar (`bard-sidenav` -> `conversations-list`) with realistic history titles:
        var sidenav = makeEl('bard-sidenav', { rect: { left: 0, right: 260, width: 260, height: 800, bottom: 800 } });
        var convList = makeEl('conversations-list', { rect: { left: 0, right: 260, width: 260, height: 600, bottom: 600 } });
        convList.appendChild(makeEl('div', {
          text: 'AI 長照旅遊管家、外包案自動搜尋、Ora 與外掛比較、Resident AI 倉庫審計、每日 AI 機器學習知識蒐集',
          rect: { left: 10, right: 250, width: 240, height: 260, bottom: 350 }
        }));
        sidenav.appendChild(convList);
        body.appendChild(sidenav);

        // Main content area (`mat-sidenav-content` must NOT be falsely rejected as a sidebar!)
        var mainWrap = makeEl('mat-sidenav-content');
        var mainEl = makeEl('main');
        var userQ = makeEl('user-query', { text: '早安，今天有什麼計畫？' });
        mainEl.appendChild(userQ);
        mainWrap.appendChild(mainEl);
        body.appendChild(mainWrap);
        """
        jsCtx.evaluateScript(domHarness)

        // Case A: Thinking phase (no model-response yet) -> MUST return empty string, NEVER sidebar list!
        let thinkingRaw = try #require(jsCtx.evaluateScript(script)?.toString())
        let thinkingData = try #require(thinkingRaw.data(using: .utf8))
        let thinkingJSON = try #require(try JSONSerialization.jsonObject(with: thinkingData) as? [String: Any])
        #expect((thinkingJSON["ok"] as? Bool) == true)
        #expect(((thinkingJSON["latestMessageText"] as? String) ?? "") == "")

        // Case B: Model response arrives inside `mat-sidenav-content > main > model-response` (with thoughts & copy button noise).
        jsCtx.evaluateScript("""
        var resp = makeEl('model-response');
        var thoughts = makeEl('model-thoughts', { text: '內部思考草稿：先整理三個重點' });
        var msgContent = makeEl('message-content');
        var md = makeEl('div', { className: 'markdown', text: '早安！今天可以先完成 Prism 背景靜默轉發，再測試側邊欄同步顯示。' });
        var copyBtn = makeEl('button', { text: '複製' });
        msgContent.appendChild(md);
        msgContent.appendChild(copyBtn);
        resp.appendChild(thoughts);
        resp.appendChild(msgContent);
        mainEl.appendChild(resp);
        """)

        let readyRaw = try #require(jsCtx.evaluateScript(script)?.toString())
        let readyData = try #require(readyRaw.data(using: .utf8))
        let readyJSON = try #require(try JSONSerialization.jsonObject(with: readyData) as? [String: Any])
        let extracted = (readyJSON["latestMessageText"] as? String) ?? ""
        #expect((readyJSON["ok"] as? Bool) == true)
        #expect(extracted.contains("早安！今天可以先完成 Prism 背景靜默轉發"))
        #expect(!extracted.contains("AI 長照旅遊管家"))
        #expect(!extracted.contains("內部思考草稿"))
        #expect(!extracted.contains("複製"))

        // Case C: ChatGPT DOM with sensitive sidebar titles, prior turns, footer disclaimer, and "顯示較多" button:
        // 1. Disables generic fallback (`allowGenericDomFallback == false`);
        // 2. Returns ONLY the latest assistant bubble without sidebar titles, disclaimers, or full history dump.
        let chatgpt = try #require(WebAiAdapterRegistry.shared.adapter(forURL: "https://chatgpt.com/c/demo"))
        #expect(chatgpt.allowGenericDomFallback == false)
        #expect(gemini.allowGenericDomFallback == false)
        let muse = try #require(WebAiAdapterRegistry.shared.adapter(forURL: "https://muse.ai/"))
        #expect(muse.allowGenericDomFallback == true)

        let chatgptObserve = LiveBrowserRelayTransport.buildObserveResponseScript(
            adapter: chatgpt,
            excludedPromptText: "[Prism Multi-AI Relay | Round 2/5 | From: Gemini]\n---\n早安"
        )
        let cgCtx = try #require(JSContext())
        cgCtx.evaluateScript(domHarness)
        cgCtx.evaluateScript("""
        // Replace with ChatGPT-like DOM: sidebar with sensitive titles + multi-turn thread + footer disclaimer.
        body.children = [];
        var navSide = makeEl('div', { id: 'sidebar-nav', className: 'chat-history-sidebar', rect: { left: 0, right: 260, width: 260, height: 800, bottom: 800 } });
        navSide.appendChild(makeEl('div', { text: '中信銀行債務協商、遭詐騙凍結帳戶、設計高效能 AI 程式語言' }));
        body.appendChild(navSide);

        var cgMain = makeEl('main');
        var turn1User = makeEl('div', { attrs: { 'data-message-author-role': 'user' }, text: 'Round 1 使用者提問' });
        var turn1Asst = makeEl('div', { attrs: { 'data-message-author-role': 'assistant' } });
        turn1Asst.appendChild(makeEl('div', { className: 'markdown', text: 'Round 1 舊回覆內容' }));
        var turn2User = makeEl('div', { attrs: { 'data-message-author-role': 'user' }, text: '[Prism Multi-AI Relay | Round 2/5 | From: Gemini]\\n---\\n早安' });
        var turn2Asst = makeEl('div', { attrs: { 'data-message-author-role': 'assistant' } });
        turn2Asst.appendChild(makeEl('div', { className: 'markdown', text: 'Round 2 最新乾淨回覆。\\n顯示較多\\nChatGPT 可能會出錯。請查證重要資訊。' }));
        cgMain.appendChild(turn1User);
        cgMain.appendChild(turn1Asst);
        cgMain.appendChild(turn2User);
        cgMain.appendChild(turn2Asst);
        body.appendChild(cgMain);
        """)
        let cgRaw = try #require(cgCtx.evaluateScript(chatgptObserve)?.toString())
        let cgData = try #require(cgRaw.data(using: .utf8))
        let cgJSON = try #require(try JSONSerialization.jsonObject(with: cgData) as? [String: Any])
        let cgExtracted = (cgJSON["latestMessageText"] as? String) ?? ""
        #expect((cgJSON["usedFallback"] as? Bool) == false)
        #expect(cgExtracted == "Round 2 最新乾淨回覆。")
        #expect(!cgExtracted.contains("中信銀行債務協商"))
        #expect(!cgExtracted.contains("Round 1 舊回覆內容"))
        #expect(!cgExtracted.contains("ChatGPT 可能會出錯"))
        #expect(!cgExtracted.contains("顯示較多"))

        // Case D: Atomic single-paste into contenteditable clears stray IME fragments (`ㄅㄡ`) and inserts text ONCE (never twice!).
        let promptPayload = "[Prism Multi-AI Relay | Round 4/5 | From: Gemini]\n---\n單次乾淨貼上測試"
        let insertJS = LiveBrowserRelayTransport.buildFocusAndInsertPromptScript(
            text: promptPayload,
            adapter: chatgpt,
            allowBackgroundHidden: true
        )
        let pasteCtx = try #require(JSContext())
        pasteCtx.evaluateScript(domHarness)
        pasteCtx.evaluateScript("""
        body.children = [];
        var composer = makeEl('div', { id: 'prompt-textarea', className: 'ProseMirror', attrs: { 'contenteditable': 'true' }, text: 'ㄅㄡ 在' });
        composer.isContentEditable = true;
        composer.focus = function(){};
        composer.dispatchEvent = function(){};
        document.createElement = function(t){ return makeEl(t); };
        body.appendChild(composer);
        function InputEvent(type, init){ this.type = type; this.init = init; }
        function Event(type, init){ this.type = type; this.init = init; }
        window.InputEvent = InputEvent;
        window.Event = Event;
        """)
        let insertRaw = try #require(pasteCtx.evaluateScript(insertJS)?.toString())
        let insertData = try #require(insertRaw.data(using: .utf8))
        let insertJSON = try #require(try JSONSerialization.jsonObject(with: insertData) as? [String: Any])
        #expect((insertJSON["found"] as? Bool) == true)
        #expect((insertJSON["inserted"] as? Bool) == true)
        let composerFinal = pasteCtx.evaluateScript("composer.innerText")?.toString() ?? ""
        #expect(!composerFinal.contains("ㄅㄡ"))
        let occurrences = composerFinal.components(separatedBy: "單次乾淨貼上測試").count - 1
        #expect(occurrences == 1)
    }

    @Test("Silent background relay defaults to enabled, never calls activateTarget, and streams live preview into Side Panel")
    @MainActor
    func silentBackgroundRelayNoTabSwitchAndLivePreview() async throws {
        // 1. Guardrails default to silentBackgroundMode = true (and legacy JSON decodes to true).
        let defaultGuardrails = MultiAiRelayGuardrails()
        #expect(defaultGuardrails.silentBackgroundMode == true)
        let legacyJSON = Data(#"{"maxRounds":3,"perTurnTimeoutSeconds":60,"domStabilityWindowMs":1000,"maxForwardedChars":4000,"requireHumanApprovalPerTurn":false}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(MultiAiRelayGuardrails.self, from: legacyJSON)
        #expect(decodedLegacy.silentBackgroundMode == true)

        // 2. Verify background scripts support hidden background tabs + atomic clear-before-insert (no double paste).
        let chatgpt = try #require(WebAiAdapterRegistry.shared.adapter(forURL: "https://chatgpt.com/"))
        let insertScript = LiveBrowserRelayTransport.buildFocusAndInsertPromptScript(
            text: "Hello from silent relay",
            adapter: chatgpt,
            allowBackgroundHidden: true
        )
        #expect(insertScript.contains("allowBackgroundHidden"))
        #expect(insertScript.contains("document.hidden"))
        #expect(!insertScript.contains("new ClipboardEvent"))

        // 3. Verify LiveBrowserRelayTransport in silentBackgroundMode NEVER invokes `activateTarget`
        //    and respects `@sidepanel` AI Read permission gating in `listAvailableTabs()`.
        @MainActor
        final class HostTestState {
            var activateCallCount = 0
            var sidePanelAiReadAllowed = false
        }
        let hostState = HostTestState()
        let core = PrismCoreService(dataDir: ":memory:")
        let bridge = DualTargetCdpBridge(coreService: core)
        // Retain hostProvider strongly because `DualTargetCdpBridge.hostProvider` is a weak reference.
        let hostProvider = ClosureDualTargetHostProvider(
            activeMainTab: {
                DualTargetHostSnapshot(
                    targetID: "tab-user-reading",
                    kind: .mainTab,
                    url: "https://news.ycombinator.com/",
                    title: "User Reading Tab",
                    isActive: true
                )
            },
            sidePanel: {
                DualTargetHostSnapshot(
                    targetID: "@sidepanel",
                    kind: .sidePanel,
                    url: "https://chatgpt.com/",
                    title: "Side Panel ChatGPT",
                    isActive: false,
                    aiReadEnabled: hostState.sidePanelAiReadAllowed
                )
            },
            allMainTabs: {
                [
                    DualTargetHostSnapshot(
                        targetID: "tab-user-reading",
                        kind: .mainTab,
                        url: "https://news.ycombinator.com/",
                        title: "User Reading Tab",
                        isActive: true
                    ),
                    DualTargetHostSnapshot(
                        targetID: "tab-bg-gemini",
                        kind: .mainTab,
                        url: "https://gemini.google.com/app",
                        title: "Google Gemini",
                        isActive: false
                    ),
                ]
            },
            cefHostHandle: { _ in nil },
            activateTarget: { _ in
                hostState.activateCallCount += 1
                return true
            },
            readerMarkdownFallback: { _ in "Sample page" }
        )
        bridge.hostProvider = hostProvider
        _ = hostProvider

        let liveTransport = LiveBrowserRelayTransport(bridgeProvider: { bridge })
        let tabsWhenSidePanelLocked = try await liveTransport.listAvailableTabs()
        #expect(tabsWhenSidePanelLocked.contains { $0.targetID == "@sidepanel" } == false)

        hostState.sidePanelAiReadAllowed = true
        let tabsWhenSidePanelAllowed = try await liveTransport.listAvailableTabs()
        #expect(tabsWhenSidePanelAllowed.contains { $0.targetID == "@sidepanel" } == true)

        // Calling sendPrompt in silentBackgroundMode (even when bridge falls back without live CEF)
        // MUST NOT call `activateTarget` (0 tab switches / 0 focus steals).
        _ = try? await liveTransport.sendPrompt(
            to: "tab-bg-gemini",
            text: "Silent test prompt",
            adapter: chatgpt,
            silentBackground: true
        )
        #expect(hostState.activateCallCount == 0)

        // Opting out (`silentBackground: false`) explicitly activates the target tab as requested.
        _ = try? await liveTransport.sendPrompt(
            to: "tab-bg-gemini",
            text: "Foreground test prompt",
            adapter: chatgpt,
            silentBackground: false
        )
        #expect(hostState.activateCallCount == 1)

        // 4. Verify MultiAiRelayEngine passes `silentBackground` through and emits live streaming previews.
        @MainActor
        final class StreamingMockTransport: MultiAiRelayTabTransport {
            var observedSilentFlags: [Bool] = []
            private var pollCounts: [String: Int] = [:]
            private var sentCount: [String: Int] = [:]

            func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot? {
                switch targetID {
                case "tab-g":
                    return RelayTabInspectionSnapshot(targetID: "tab-g", url: "https://gemini.google.com/app", title: "Gemini")
                case "tab-c":
                    return RelayTabInspectionSnapshot(targetID: "tab-c", url: "https://chatgpt.com/", title: "ChatGPT")
                default:
                    return nil
                }
            }

            func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot] { [] }

            func sendPrompt(to targetID: String, text: String, adapter: WebAiDomAdapter) async throws {
                try await sendPrompt(to: targetID, text: text, adapter: adapter, silentBackground: true)
            }

            func sendPrompt(to targetID: String, text: String, adapter: WebAiDomAdapter, silentBackground: Bool) async throws {
                observedSilentFlags.append(silentBackground)
                sentCount[targetID, default: 0] += 1
                pollCounts[targetID] = 0
            }

            func observeLatestResponse(on targetID: String, adapter: WebAiDomAdapter) async throws -> RelayResponseObservation {
                guard sentCount[targetID, default: 0] > 0 else {
                    return RelayResponseObservation(latestMessageText: "", messageCount: 0, isStreaming: false)
                }
                let step = pollCounts[targetID, default: 0]
                pollCounts[targetID] = step + 1
                if step == 0 {
                    return RelayResponseObservation(latestMessageText: "[\(targetID)] 正在即時輸出第一段…", messageCount: 1, isStreaming: true)
                }
                return RelayResponseObservation(latestMessageText: "[\(targetID)] 完整背景回覆文字。", messageCount: 1, isStreaming: false)
            }
        }

        let streamingTransport = StreamingMockTransport()
        let engine = MultiAiRelayEngine(adapterRegistry: WebAiAdapterRegistry(storageFileURL: nil))
        engine.pollIntervalMs = 15

        var capturedPreviews: [MultiAiRelayStreamingPreview] = []
        let cancellable = engine.$liveStreamingPreview.sink { preview in
            if let preview {
                capturedPreviews.append(preview)
            }
        }
        defer { cancellable.cancel() }

        try await engine.start(
            participants: [
                MultiAiRelayParticipant(targetID: "tab-g", displayName: "Gemini", provider: .geminiWeb, allowedOrigin: "https://gemini.google.com"),
                MultiAiRelayParticipant(targetID: "tab-c", displayName: "ChatGPT", provider: .chatgptWeb, allowedOrigin: "https://chatgpt.com"),
            ],
            initialPrompt: "請背景討論",
            mode: .pingPong,
            guardrails: MultiAiRelayGuardrails(
                maxRounds: 1,
                perTurnTimeoutSeconds: 10,
                domStabilityWindowMs: 200,
                silentBackgroundMode: true
            ),
            transport: streamingTransport
        )

        #expect(engine.state == .completed(totalRounds: 1))
        #expect(streamingTransport.observedSilentFlags == [true, true])
        #expect(capturedPreviews.contains { $0.senderDisplayName == "Gemini" && $0.receiverDisplayName == "ChatGPT" && $0.partialText.contains("正在即時輸出") })
        #expect(engine.liveStreamingPreview == nil)
        #expect(engine.transcript.count == 2)
    }

    // MARK: - Deterministic Mock Transport

    @MainActor
    private final class MockRelayTransport: MultiAiRelayTabTransport {
        var tabs: [String: RelayTabInspectionSnapshot]
        var sentPrompts: [(targetID: String, text: String)] = []
        private var replyCounts: [String: Int] = [:]

        init(tabs: [String: RelayTabInspectionSnapshot]) {
            self.tabs = tabs
        }

        func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot? {
            tabs[targetID]
        }

        func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot] {
            Array(tabs.values)
        }

        func sendPrompt(to targetID: String, text: String, adapter: WebAiDomAdapter) async throws {
            sentPrompts.append((targetID, text))
            replyCounts[targetID, default: 0] += 1
        }

        func observeLatestResponse(on targetID: String, adapter: WebAiDomAdapter) async throws -> RelayResponseObservation {
            let count = replyCounts[targetID, default: 0]
            let reply = count == 0 ? "" : "[\(targetID) 回覆 #\(count)] 同意並補充觀點。"
            return RelayResponseObservation(latestMessageText: reply, messageCount: count, isStreaming: false)
        }
    }
}
