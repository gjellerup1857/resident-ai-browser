import Combine
import Foundation
import PrismCoreService

// ============================================================================
// Project Prism for macOS — Multi-AI Tab Relay Orchestrator Engine
// ============================================================================
// `@MainActor` state machine that orchestrates multi-turn automated dialogues
// across live non-incognito web AI tabs (Gemini, ChatGPT, DeepSeek, Claude,
// Muse, or custom recorded web chat tabs) without requiring external API keys.
//
// Security invariants:
// - Enforces `OraAIZeroAIDomainGuard` before start and before every single turn.
// - Rejects Incognito tabs and immediately aborts on mid-session origin drift.
// - Scrubs invisible control/zero-width characters and wraps forwarded messages
//   in explicit relay data delimiters to mitigate cross-tab prompt injection.
// - Enforces hard upper bounds on rounds (<= 20), per-turn timeout (<= 300s),
//   and forwarded character length (<= 16,000 chars), plus instant Emergency Stop.

/// Live metadata snapshot of a browser tab inspected by `MultiAiRelayEngine`.
public struct RelayTabInspectionSnapshot: Sendable, Equatable {
    public let targetID: String
    public let url: String
    public let title: String
    public let isIncognito: Bool

    public init(targetID: String, url: String, title: String, isIncognito: Bool = false) {
        self.targetID = targetID
        self.url = url
        self.title = title
        self.isIncognito = isIncognito
    }
}

/// Snapshot of a web AI tab's latest assistant message and streaming indicator.
public struct RelayResponseObservation: Sendable, Equatable {
    public let latestMessageText: String
    public let messageCount: Int
    public let isStreaming: Bool

    public init(latestMessageText: String, messageCount: Int, isStreaming: Bool) {
        self.latestMessageText = latestMessageText
        self.messageCount = messageCount
        self.isStreaming = isStreaming
    }
}

/// Abstract tab transport allowing `MultiAiRelayEngine` to drive live CEF tabs
/// or deterministic test doubles.
@MainActor
public protocol MultiAiRelayTabTransport: AnyObject {
    func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot?
    func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot]
    func sendPrompt(
        to targetID: String,
        text: String,
        adapter: WebAiDomAdapter
    ) async throws
    func sendPrompt(
        to targetID: String,
        text: String,
        adapter: WebAiDomAdapter,
        silentBackground: Bool
    ) async throws
    func observeLatestResponse(
        on targetID: String,
        adapter: WebAiDomAdapter
    ) async throws -> RelayResponseObservation
}

public extension MultiAiRelayTabTransport {
    func sendPrompt(
        to targetID: String,
        text: String,
        adapter: WebAiDomAdapter,
        silentBackground: Bool
    ) async throws {
        try await sendPrompt(to: targetID, text: text, adapter: adapter)
    }
}

/// Live transport backed by `DualTargetCdpBridge` (reading/acting on real non-incognito tabs).
@MainActor
public final class LiveBrowserRelayTransport: MultiAiRelayTabTransport {
    private let bridgeProvider: @MainActor () -> DualTargetCdpBridge?
    private var lastSentPromptByTarget: [String: String] = [:]

    public init(bridgeProvider: @escaping @MainActor () -> DualTargetCdpBridge?) {
        self.bridgeProvider = bridgeProvider
    }

    public func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot? {
        guard let bridge = bridgeProvider(),
              let snapshot = bridge.resolveTargetSnapshot(for: targetID)
        else {
            return nil
        }
        return RelayTabInspectionSnapshot(
            targetID: snapshot.targetID,
            url: snapshot.url,
            title: snapshot.title,
            isIncognito: false
        )
    }

    public func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot] {
        guard let bridge = bridgeProvider() else { return [] }
        let targets = try bridge.listTargets()
        return targets
            .filter { target in
                guard !target.isZeroAiBlocked else { return false }
                let allowedKind = (target.kind == .mainTab)
                    || (target.kind == .sidePanel && target.aiReadEnabled)
                guard allowedKind else { return false }
                let lower = target.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return lower.hasPrefix("http://") || lower.hasPrefix("https://")
            }
            .map {
                RelayTabInspectionSnapshot(
                    targetID: $0.targetId,
                    url: $0.url,
                    title: $0.title,
                    isIncognito: false
                )
            }
    }

    public func sendPrompt(
        to targetID: String,
        text: String,
        adapter: WebAiDomAdapter
    ) async throws {
        try await sendPrompt(to: targetID, text: text, adapter: adapter, silentBackground: true)
    }

    public func sendPrompt(
        to targetID: String,
        text: String,
        adapter: WebAiDomAdapter,
        silentBackground: Bool
    ) async throws {
        guard let bridge = bridgeProvider() else {
            throw MultiAiRelayError.transportFailure(targetID: targetID, detail: "無使用中的瀏覽器視窗")
        }
        bridge.notifyAiTargetActivity(targetID: targetID, source: "Multi-AI Relay")

        if !silentBackground {
            // Legacy foreground mode: explicitly switch tab focus only when the user opts out of silent background relay.
            _ = bridge.activateTarget(targetID: targetID)
        } else {
            // Silent background mode: emulate document focus solely inside the target tab's isolated
            // Chromium renderer via CDP without switching the user's active tab or stealing OS focus.
            _ = try? await bridge.dispatchCdp(
                targetID: targetID,
                method: "Emulation.setFocusEmulationEnabled",
                paramsJSON: Self.encodeJSON(["enabled": true]),
                timeoutSeconds: 1.5
            )
        }
        defer {
            if silentBackground {
                Task { @MainActor [bridgeProvider] in
                    guard let liveBridge = bridgeProvider() else { return }
                    _ = try? await liveBridge.dispatchCdp(
                        targetID: targetID,
                        method: "Emulation.setFocusEmulationEnabled",
                        paramsJSON: Self.encodeJSON(["enabled": false]),
                        timeoutSeconds: 1.0
                    )
                }
            }
        }
        lastSentPromptByTarget[targetID] = text.trimmingCharacters(in: .whitespacesAndNewlines)

        let focusAndInsertScript = Self.buildFocusAndInsertPromptScript(
            text: text,
            adapter: adapter,
            allowBackgroundHidden: silentBackground
        )
        let insertEval = try? await bridge.dispatchCdp(
            targetID: targetID,
            method: "Runtime.evaluate",
            paramsJSON: Self.encodeJSON([
                "expression": focusAndInsertScript,
                "returnByValue": true,
                "awaitPromise": false,
            ]),
            timeoutSeconds: 3.0
        )

        if let payload = insertEval?.response?.payloadJSON,
           insertEval?.response?.ok == true,
           let parsed = Self.parseJSONResult(fromCdpPayload: payload)
        {
            let found = (parsed["found"] as? Bool) ?? false
            guard found else {
                throw MultiAiRelayError.transportFailure(
                    targetID: targetID,
                    detail: "找不到 \(adapter.displayName) 的輸入框（請確認分頁已完成載入與登入）"
                )
            }

            let inserted = (parsed["inserted"] as? Bool) ?? false
            let cx = (parsed["centerX"] as? NSNumber)?.doubleValue ?? 0
            let cy = (parsed["centerY"] as? NSNumber)?.doubleValue ?? 0
            if !inserted {
                // Double-check after a short microtask settle so async editors (ProseMirror/Quill)
                // that already consumed the text are NEVER pasted a second time.
                try? await Task.sleep(for: .milliseconds(120))
                let verifyScript = Self.buildCheckInputHasTextScript(text: text, adapter: adapter)
                let verifyEval = try? await bridge.dispatchCdp(
                    targetID: targetID,
                    method: "Runtime.evaluate",
                    paramsJSON: Self.encodeJSON([
                        "expression": verifyScript,
                        "returnByValue": true,
                        "awaitPromise": false,
                    ]),
                    timeoutSeconds: 1.5
                )
                let alreadyPresent: Bool
                if let vPayload = verifyEval?.response?.payloadJSON,
                   verifyEval?.response?.ok == true,
                   let vParsed = Self.parseJSONResult(fromCdpPayload: vPayload),
                   (vParsed["hasText"] as? Bool) == true
                {
                    alreadyPresent = true
                } else {
                    alreadyPresent = false
                }

                if !alreadyPresent {
                    if !silentBackground && cx > 0 && cy > 0 {
                        _ = try? bridge.dispatchMouseEvent(
                            targetID: targetID,
                            type: .mousePressed,
                            x: cx,
                            y: cy,
                            button: .left,
                            clickCount: 1
                        )
                        _ = try? bridge.dispatchMouseEvent(
                            targetID: targetID,
                            type: .mouseReleased,
                            x: cx,
                            y: cy,
                            button: .left,
                            clickCount: 1
                        )
                    } else if silentBackground && cx > 0 && cy > 0 {
                        _ = try? await bridge.dispatchCdp(
                            targetID: targetID,
                            method: "Input.dispatchMouseEvent",
                            paramsJSON: Self.encodeJSON([
                                "type": "mousePressed",
                                "x": cx,
                                "y": cy,
                                "button": "left",
                                "clickCount": 1,
                            ]),
                            timeoutSeconds: 1.5
                        )
                        _ = try? await bridge.dispatchCdp(
                            targetID: targetID,
                            method: "Input.dispatchMouseEvent",
                            paramsJSON: Self.encodeJSON([
                                "type": "mouseReleased",
                                "x": cx,
                                "y": cy,
                                "button": "left",
                                "clickCount": 1,
                            ]),
                            timeoutSeconds: 1.5
                        )
                    }
                    _ = try? await bridge.dispatchCdp(
                        targetID: targetID,
                        method: "Input.insertText",
                        paramsJSON: Self.encodeJSON(["text": text]),
                        timeoutSeconds: 2.0
                    )
                }
            }

            // Allow ProseMirror / Quill / React / Angular state to enable the Send button.
            try? await Task.sleep(for: .milliseconds(220))

            let clickSendScript = Self.buildClickSendButtonScript(
                adapter: adapter,
                allowBackgroundHidden: silentBackground
            )
            let sendEval = try? await bridge.dispatchCdp(
                targetID: targetID,
                method: "Runtime.evaluate",
                paramsJSON: Self.encodeJSON([
                    "expression": clickSendScript,
                    "returnByValue": true,
                    "awaitPromise": false,
                ]),
                timeoutSeconds: 2.0
            )

            var didSubmit = false
            if let sendPayload = sendEval?.response?.payloadJSON,
               sendEval?.response?.ok == true,
               let sendParsed = Self.parseJSONResult(fromCdpPayload: sendPayload)
            {
                let clicked = (sendParsed["clicked"] as? Bool) ?? false
                if clicked {
                    didSubmit = true
                } else if (sendParsed["found"] as? Bool) == true {
                    let bx = (sendParsed["centerX"] as? NSNumber)?.doubleValue ?? 0
                    let by = (sendParsed["centerY"] as? NSNumber)?.doubleValue ?? 0
                    if bx > 0 && by > 0 {
                        if silentBackground {
                            _ = try? await bridge.dispatchCdp(
                                targetID: targetID,
                                method: "Input.dispatchMouseEvent",
                                paramsJSON: Self.encodeJSON([
                                    "type": "mousePressed",
                                    "x": bx,
                                    "y": by,
                                    "button": "left",
                                    "clickCount": 1,
                                ]),
                                timeoutSeconds: 1.5
                            )
                            _ = try? await bridge.dispatchCdp(
                                targetID: targetID,
                                method: "Input.dispatchMouseEvent",
                                paramsJSON: Self.encodeJSON([
                                    "type": "mouseReleased",
                                    "x": bx,
                                    "y": by,
                                    "button": "left",
                                    "clickCount": 1,
                                ]),
                                timeoutSeconds: 1.5
                            )
                        } else {
                            _ = try? bridge.dispatchMouseEvent(
                                targetID: targetID,
                                type: .mousePressed,
                                x: bx,
                                y: by,
                                button: .left,
                                clickCount: 1
                            )
                            _ = try? bridge.dispatchMouseEvent(
                                targetID: targetID,
                                type: .mouseReleased,
                                x: bx,
                                y: by,
                                button: .left,
                                clickCount: 1
                            )
                        }
                        didSubmit = true
                    }
                }
            }

            if !didSubmit && adapter.submitWithEnterKey {
                if silentBackground {
                    _ = try? await bridge.dispatchCdp(
                        targetID: targetID,
                        method: "Input.dispatchKeyEvent",
                        paramsJSON: Self.encodeJSON([
                            "type": "rawKeyDown",
                            "key": "Enter",
                            "code": "Enter",
                            "windowsVirtualKeyCode": 13,
                            "nativeVirtualKeyCode": 13,
                        ]),
                        timeoutSeconds: 1.5
                    )
                    _ = try? await bridge.dispatchCdp(
                        targetID: targetID,
                        method: "Input.dispatchKeyEvent",
                        paramsJSON: Self.encodeJSON([
                            "type": "keyUp",
                            "key": "Enter",
                            "code": "Enter",
                            "windowsVirtualKeyCode": 13,
                            "nativeVirtualKeyCode": 13,
                        ]),
                        timeoutSeconds: 1.5
                    )
                } else {
                    _ = try? bridge.dispatchKeyEvent(targetID: targetID, keySpec: "Enter")
                }
                didSubmit = true
            }

            if !didSubmit {
                throw MultiAiRelayError.transportFailure(
                    targetID: targetID,
                    detail: "無法觸發 \(adapter.displayName) 的送出按鈕"
                )
            }
            return
        }

        // Bridge-host / headless fallback when no live Chromium CDP runtime responded.
        let page = try await bridge.readPageAsync(targetID: targetID, mode: .axTree, deltaSinceRev: nil, maxTokens: 2048)
        let typed = try await bridge.executeActionAsync(
            ActionRequest(
                targetId: targetID,
                axtreeRev: page.axtreeRev,
                action: .type,
                nodeId: nil,
                value: text,
                sourceOrigin: adapter.hostPatterns.first.map { "https://\($0)" }
            )
        )
        if adapter.submitWithEnterKey {
            _ = try await bridge.executeActionAsync(
                ActionRequest(
                    targetId: targetID,
                    axtreeRev: typed.newAxtreeRev,
                    action: .pressKey,
                    nodeId: nil,
                    value: "Enter",
                    sourceOrigin: nil
                )
            )
        }
    }

    public func observeLatestResponse(
        on targetID: String,
        adapter: WebAiDomAdapter
    ) async throws -> RelayResponseObservation {
        guard let bridge = bridgeProvider() else {
            throw MultiAiRelayError.transportFailure(targetID: targetID, detail: "無使用中的瀏覽器視窗")
        }
        bridge.notifyAiTargetActivity(targetID: targetID, source: "Multi-AI Relay")

        let lastPrompt = lastSentPromptByTarget[targetID]
        let observeScript = Self.buildObserveResponseScript(
            adapter: adapter,
            excludedPromptText: lastPrompt
        )
        if let evalRecord = try? await bridge.dispatchCdp(
            targetID: targetID,
            method: "Runtime.evaluate",
            paramsJSON: Self.encodeJSON([
                "expression": observeScript,
                "returnByValue": true,
                "awaitPromise": false,
            ]),
            timeoutSeconds: 2.5
        ),
           let payload = evalRecord.response?.payloadJSON,
           evalRecord.response?.ok == true,
           let parsed = Self.parseJSONResult(fromCdpPayload: payload),
           (parsed["ok"] as? Bool) == true
        {
            let latestText = (parsed["latestMessageText"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let messageCount = (parsed["messageCount"] as? NSNumber)?.intValue ?? 0
            let isStreaming = (parsed["isStreaming"] as? Bool) ?? false
            // CRITICAL: When live CDP `Runtime.evaluate` succeeded (`ok == true`), NEVER fall through
            // to whole-page `readPageAsync(mode: .reader)` just because `latestText` is momentarily
            // empty while the model is still thinking. Whole-page reader extraction scrapes Gemini/
            // ChatGPT left sidebar conversation history lists and falsely forwards them as AI replies.
            return RelayResponseObservation(
                latestMessageText: latestText,
                messageCount: messageCount,
                isStreaming: isStreaming
            )
        }

        // Async fallback when DOM adapter script cannot execute or yielded empty text after sending a prompt.
        let page = try await bridge.readPageAsync(targetID: targetID, mode: .reader, deltaSinceRev: nil, maxTokens: 4096)
        let content = page.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let paragraphs = content
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { para in
                guard !para.isEmpty else { return false }
                if let lastPrompt, !lastPrompt.isEmpty, para == lastPrompt {
                    return false
                }
                return true
            }
        let latest = paragraphs.last ?? content
        let streamingMarkers = ["Stop generating", "Stop response", "Stop streaming", "停止生成", "停止回應"]
        let isStreaming = streamingMarkers.contains { content.localizedCaseInsensitiveContains($0) }
        return RelayResponseObservation(
            latestMessageText: latest,
            messageCount: paragraphs.count,
            isStreaming: isStreaming
        )
    }

    // MARK: - Live Web AI DOM Script Builders (Zero JS Injection via JSON Serialization)

    /// Builds a self-contained script that locates the adapter's prompt input (including inside
    /// open Shadow DOM roots and hidden background tabs), focuses it, and inserts `text` using
    /// ProseMirror/Quill/React/Angular-safe events without requiring OS foreground window focus.
    public static func buildFocusAndInsertPromptScript(
        text: String,
        adapter: WebAiDomAdapter,
        allowBackgroundHidden: Bool = true
    ) -> String {
        let payloadJSON = encodeJSON([
            "text": text,
            "inputSelectors": adapter.inputSelectors,
            "allowBackgroundHidden": allowBackgroundHidden,
        ])
        return """
        (function(cfg){
          try{
            var isVisible=function(el){
              if(!el||el.nodeType!==1){return false;}
              if(el.hidden||el.getAttribute('aria-hidden')==='true'){return false;}
              var st=window.getComputedStyle?window.getComputedStyle(el):null;
              if(st&&(st.display==='none'||st.visibility==='hidden'||st.opacity==='0')){return false;}
              var r=el.getBoundingClientRect?el.getBoundingClientRect():{width:0,height:0};
              if(r.width>0&&r.height>0){return true;}
              if(cfg.allowBackgroundHidden&&(document.hidden||((window.innerWidth||0)===0))){
                var cur=el.parentElement;
                while(cur&&cur.nodeType===1){
                  if(cur.hidden||cur.getAttribute('aria-hidden')==='true'){return false;}
                  var pst=window.getComputedStyle?window.getComputedStyle(cur):null;
                  if(pst&&(pst.display==='none'||pst.visibility==='hidden')){return false;}
                  cur=cur.parentElement;
                }
                return true;
              }
              return false;
            };
            var queryDeepFirst=function(root,sel){
              if(!root||!sel){return null;}
              try{
                var direct=root.querySelectorAll(sel);
                for(var i=0;i<direct.length;i++){
                  if(isVisible(direct[i])){return direct[i];}
                }
              }catch(_e){}
              var all=root.querySelectorAll?root.querySelectorAll('*'):[];
              for(var j=0;j<all.length;j++){
                if(all[j].shadowRoot){
                  var found=queryDeepFirst(all[j].shadowRoot,sel);
                  if(found){return found;}
                }
              }
              return null;
            };
            var el=null;
            var sels=cfg.inputSelectors||[];
            for(var s=0;s<sels.length;s++){
              el=queryDeepFirst(document,sels[s]);
              if(el){break;}
            }
            if(!el){return JSON.stringify({found:false,inserted:false});}
            if(!cfg.allowBackgroundHidden&&typeof el.scrollIntoView==='function'){
              el.scrollIntoView({block:'center',inline:'center',behavior:'instant'});
            }
            if(typeof el.focus==='function'){el.focus({preventScroll:true});}
            var rect=el.getBoundingClientRect();
            var cx=rect.left+rect.width/2;
            var cy=rect.top+rect.height/2;
            var tag=String(el.tagName||'').toLowerCase();
            var text=String(cfg.text||'');
            var probe=text.trim().slice(0,16);
            var inserted=false;
            if(tag==='textarea'||tag==='input'){
              var proto=(tag==='textarea')?window.HTMLTextAreaElement.prototype:window.HTMLInputElement.prototype;
              var desc=Object.getOwnPropertyDescriptor(proto,'value');
              if(desc&&desc.set){desc.set.call(el,text);}else{el.value=text;}
              el.dispatchEvent(new InputEvent('beforeinput',{bubbles:true,cancelable:true,data:text,inputType:'insertText'}));
              el.dispatchEvent(new InputEvent('input',{bubbles:true,cancelable:true,data:text,inputType:'insertText'}));
              el.dispatchEvent(new Event('change',{bubbles:true}));
              inserted=(String(el.value||'').indexOf(probe)>=0);
            }else if(el.isContentEditable||el.getAttribute('contenteditable')==='true'){
              // Atomically clear any stale/stray text first so IME leftovers or prior drafts never merge.
              try{
                if(typeof document.createRange==='function'&&typeof window.getSelection==='function'){
                  var range=document.createRange();
                  range.selectNodeContents(el);
                  var selection=window.getSelection();
                  if(selection){selection.removeAllRanges();selection.addRange(range);}
                }
              }catch(_e){}
              el.textContent='';
              // Single deterministic synchronous strategy (avoid firing async ClipboardEvent('paste')
              // followed by immediate DOM fallback, which caused duplicate double-paste in ProseMirror).
              var wroteViaExec=false;
              try{
                if(typeof document.execCommand==='function'){
                  wroteViaExec=!!document.execCommand('insertText',false,text);
                }
              }catch(_e){}
              var cur=String(el.innerText||el.textContent||'').trim();
              if(!cur||(probe&&cur.indexOf(probe)<0)){
                el.textContent='';
                var lines=text.split('\\n');
                for(var li=0;li<lines.length;li++){
                  var p=document.createElement('p');
                  p.textContent=lines[li]||'\\u00a0';
                  el.appendChild(p);
                }
                el.dispatchEvent(new InputEvent('beforeinput',{bubbles:true,cancelable:true,data:text,inputType:'insertText'}));
                el.dispatchEvent(new InputEvent('input',{bubbles:true,cancelable:true,data:text,inputType:'insertText'}));
                el.dispatchEvent(new Event('change',{bubbles:true}));
              }
              var after=String(el.innerText||el.textContent||'').trim();
              inserted=(after.length>0&&(!probe||after.indexOf(probe)>=0))||wroteViaExec;
            }
            return JSON.stringify({found:true,inserted:inserted,centerX:cx,centerY:cy});
          }catch(e){
            return JSON.stringify({found:false,inserted:false,error:String(e)});
          }
        })(\(payloadJSON))
        """
    }

    /// Verifies whether the adapter's input box already contains `text` so fallback `Input.insertText`
    /// never double-pastes into async React/ProseMirror/Quill composers.
    public static func buildCheckInputHasTextScript(
        text: String,
        adapter: WebAiDomAdapter
    ) -> String {
        let payloadJSON = encodeJSON([
            "probe": String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24)),
            "inputSelectors": adapter.inputSelectors,
        ])
        return """
        (function(cfg){
          try{
            var probe=String(cfg.probe||'');
            if(!probe){return JSON.stringify({hasText:false});}
            var sels=cfg.inputSelectors||[];
            for(var s=0;s<sels.length;s++){
              try{
                var els=document.querySelectorAll(sels[s]);
                for(var i=0;i<els.length;i++){
                  var el=els[i];
                  var val=String(el.value!==undefined&&el.value!==null?el.value:(el.innerText||el.textContent||'')).trim();
                  if(val.indexOf(probe)>=0){
                    return JSON.stringify({hasText:true});
                  }
                }
              }catch(_e){}
            }
            return JSON.stringify({hasText:false});
          }catch(e){
            return JSON.stringify({hasText:false});
          }
        })(\(payloadJSON))
        """
    }

    /// Builds a self-contained script that finds and clicks the adapter's enabled send button
    /// (supporting both foreground and background hidden tabs).
    public static func buildClickSendButtonScript(
        adapter: WebAiDomAdapter,
        allowBackgroundHidden: Bool = true
    ) -> String {
        let payloadJSON = encodeJSON([
            "sendButtonSelectors": adapter.sendButtonSelectors,
            "allowBackgroundHidden": allowBackgroundHidden,
        ])
        return """
        (function(cfg){
          try{
            var isClickable=function(el){
              if(!el||el.nodeType!==1){return false;}
              if(el.hidden||el.disabled||el.getAttribute('aria-hidden')==='true'||el.getAttribute('aria-disabled')==='true'){return false;}
              var st=window.getComputedStyle?window.getComputedStyle(el):null;
              if(st&&(st.display==='none'||st.visibility==='hidden'||st.opacity==='0'||st.pointerEvents==='none')){return false;}
              var r=el.getBoundingClientRect?el.getBoundingClientRect():{width:0,height:0};
              if(r.width>0&&r.height>0){return true;}
              if(cfg.allowBackgroundHidden&&(document.hidden||((window.innerWidth||0)===0))){
                return true;
              }
              return false;
            };
            var queryDeepFirst=function(root,sel){
              if(!root||!sel){return null;}
              try{
                var direct=root.querySelectorAll(sel);
                for(var i=0;i<direct.length;i++){
                  if(isClickable(direct[i])){return direct[i];}
                }
              }catch(_e){}
              var all=root.querySelectorAll?root.querySelectorAll('*'):[];
              for(var j=0;j<all.length;j++){
                if(all[j].shadowRoot){
                  var found=queryDeepFirst(all[j].shadowRoot,sel);
                  if(found){return found;}
                }
              }
              return null;
            };
            var btn=null;
            var sels=cfg.sendButtonSelectors||[];
            for(var s=0;s<sels.length;s++){
              btn=queryDeepFirst(document,sels[s]);
              if(btn){break;}
            }
            if(!btn){return JSON.stringify({found:false,clicked:false});}
            var rect=btn.getBoundingClientRect();
            var cx=rect.left+rect.width/2;
            var cy=rect.top+rect.height/2;
            try{
              btn.dispatchEvent(new PointerEvent('pointerdown',{bubbles:true,cancelable:true,pointerType:'mouse'}));
              btn.dispatchEvent(new MouseEvent('mousedown',{bubbles:true,cancelable:true}));
              btn.dispatchEvent(new PointerEvent('pointerup',{bubbles:true,cancelable:true,pointerType:'mouse'}));
              btn.dispatchEvent(new MouseEvent('mouseup',{bubbles:true,cancelable:true}));
            }catch(_e){}
            if(typeof btn.click==='function'){
              btn.click();
              return JSON.stringify({found:true,clicked:true,centerX:cx,centerY:cy});
            }
            return JSON.stringify({found:true,clicked:false,centerX:cx,centerY:cy});
          }catch(e){
            return JSON.stringify({found:false,clicked:false,error:String(e)});
          }
        })(\(payloadJSON))
        """
    }

    /// Builds a self-contained script that extracts the latest assistant message block, count,
    /// and streaming indicator state using the adapter's response and streaming selectors.
    /// Strictly strips Gemini/ChatGPT/Claude Angular/React sidebars, conversation history lists,
    /// user query bubbles, model-thoughts accordions, and action button toolbars, while also
    /// working reliably inside background hidden tabs without stealing OS focus.
    public static func buildObserveResponseScript(
        adapter: WebAiDomAdapter,
        excludedPromptText: String? = nil
    ) -> String {
        let payloadJSON = encodeJSON([
            "responseContainerSelectors": adapter.responseContainerSelectors,
            "streamingIndicatorSelectors": adapter.streamingIndicatorSelectors,
            "excludedPromptText": excludedPromptText ?? "",
            "allowGenericFallback": adapter.allowGenericDomFallback,
        ])
        return """
        (function(cfg){
          try{
            var isVisible=function(el){
              if(!el||el.nodeType!==1){return false;}
              if(el.hidden||el.getAttribute('aria-hidden')==='true'){return false;}
              var st=window.getComputedStyle?window.getComputedStyle(el):null;
              if(st&&(st.display==='none'||st.visibility==='hidden'||st.opacity==='0')){return false;}
              var r=el.getBoundingClientRect?el.getBoundingClientRect():{width:0,height:0};
              if(r.width>0&&r.height>0){return true;}
              // In silent background tabs (`document.hidden`), Chromium may report 0x0 rects while
              // layout is deferred; walk ancestors to verify no display:none/visibility:hidden hide it.
              if(document.hidden||((window.innerWidth||0)===0)){
                var p=el.parentElement;
                while(p&&p.nodeType===1){
                  if(p.hidden||p.getAttribute('aria-hidden')==='true'){return false;}
                  var pst=window.getComputedStyle?window.getComputedStyle(p):null;
                  if(pst&&(pst.display==='none'||pst.visibility==='hidden')){return false;}
                  p=p.parentElement;
                }
                return true;
              }
              return false;
            };
            var blockedTags={
              'nav':1,'aside':1,'header':1,'footer':1,'form':1,'textarea':1,'input':1,'button':1,
              'bard-sidenav':1,'side-navigation-content':1,'side-navigation-v2':1,
              'conversations-list':1,'conversation-items-container':1,'sidenav-with-history':1,
              'mat-sidenav':1,'mat-drawer':1,'side-nav-action-button':1,'my-stuff-recents-preview':1,
              'user-query':1,'user-query-content':1,'model-thoughts':1,'message-actions':1,
              'response-footer':1,'chat-sidebar':1
            };
            var mainContentAllowTokens=[
              'mat-sidenav-content','mat-drawer-content','sidebar-inset',
              'sidenav-content','drawer-content','main-content'
            ];
            var sidebarOrNonAssistantTokens=[
              'sidenav','sidebar','side-nav','side_nav','drawer',
              'conversations-list','conversation-list','history-list','chat-history',
              'nav-rail','user-query','user-message','model-thoughts','thoughts-container'
            ];
            var isMainContentWrapper=function(tag,ident){
              if(tag==='mat-sidenav-content'||tag==='mat-drawer-content'||tag==='main'){return true;}
              for(var a=0;a<mainContentAllowTokens.length;a++){
                if(ident.indexOf(mainContentAllowTokens[a])>=0){return true;}
              }
              return false;
            };
            var isInsideChromeOrComposer=function(el){
              var cur=el;
              while(cur&&cur.nodeType===1){
                var tag=String(cur.tagName||'').toLowerCase();
                if(blockedTags[tag]){return true;}
                var role=String(cur.getAttribute?cur.getAttribute('role')||'':'').toLowerCase();
                if(role==='navigation'||role==='complementary'||role==='banner'||role==='contentinfo'||role==='textbox'||role==='menubar'||role==='menu'||role==='listbox'||role==='dialog'||role==='alertdialog'){
                  return true;
                }
                if(cur.isContentEditable||(cur.getAttribute&&cur.getAttribute('contenteditable')==='true')){
                  return true;
                }
                var authorRole=String(cur.getAttribute?cur.getAttribute('data-message-author-role')||cur.getAttribute('data-role')||'':'').toLowerCase();
                if(authorRole==='user'){return true;}
                var cls=typeof cur.className==='string'?cur.className:'';
                var ident=(String(cur.id||'')+' '+cls+' '+String(cur.getAttribute?cur.getAttribute('data-testid')||'':'')+' '+String(cur.getAttribute?cur.getAttribute('data-test-id')||'':'')).toLowerCase();
                if(ident&&!isMainContentWrapper(tag,ident)){
                  for(var t=0;t<sidebarOrNonAssistantTokens.length;t++){
                    if(ident.indexOf(sidebarOrNonAssistantTokens[t])>=0){
                      return true;
                    }
                  }
                }
                cur=cur.parentElement;
              }
              return false;
            };
            var containsMixedConversationHistory=function(el){
              if(!el||!el.querySelectorAll){return false;}
              try{
                if(el.querySelector('user-query,[data-message-author-role="user"],[data-role="user"]')){return true;}
                if(el.querySelectorAll('model-response,[data-message-author-role="assistant"]').length>1){return true;}
              }catch(_e){}
              return false;
            };
            var stripDisclaimerLines=function(raw){
              var lines=String(raw||'').split('\\n');
              var kept=[];
              for(var i=0;i<lines.length;i++){
                var trimmed=lines[i].trim();
                var lower=trimmed.toLowerCase();
                if(trimmed==='顯示較多'||trimmed==='顯示較少'||lower==='show more'||lower==='show less'){continue;}
                if(trimmed.indexOf('ChatGPT 可能會出錯')>=0||lower.indexOf('chatgpt can make mistakes')>=0){continue;}
                if(trimmed.indexOf('Gemini 是 AI')>=0||lower.indexOf('gemini can make mistakes')>=0){continue;}
                kept.push(lines[i]);
              }
              return kept.join('\\n').trim();
            };
            var extractCleanText=function(node){
              if(!node){return '';}
              try{
                var clone=node.cloneNode(true);
                if(clone&&clone.querySelectorAll){
                  var noise=clone.querySelectorAll('model-thoughts,.thoughts-container,[data-test-id*="thought"],message-actions,.response-footer,button,[role="button"],svg,style,script,[aria-hidden="true"],[data-testid*="action"],[data-testid*="copy"],[data-testid*="feedback"]');
                  for(var n=0;n<noise.length;n++){
                    if(noise[n]&&noise[n].parentNode){noise[n].parentNode.removeChild(noise[n]);}
                  }
                }
                var t=stripDisclaimerLines(clone.innerText||clone.textContent||'');
                if(t){return t;}
              }catch(_e){}
              return stripDisclaimerLines(node.innerText||node.textContent||'');
            };
            var normalizeText=function(s){
              return String(s||'').replace(/\\s+/g,' ').trim();
            };
            var excludedNorm=normalizeText(cfg.excludedPromptText||'');
            var isSameAsExcludedPrompt=function(txt){
              var norm=normalizeText(txt);
              if(!norm){return false;}
              if(norm.indexOf('[Prism Multi-AI Relay | Round')===0){return true;}
              if(!excludedNorm){return false;}
              if(norm===excludedNorm){return true;}
              if(excludedNorm.length>=24&&norm.length<=excludedNorm.length+12&&excludedNorm.indexOf(norm)>=0){
                return true;
              }
              return false;
            };
            var queryDeepAll=function(root,sel,out,skipChrome){
              if(!root||!sel){return;}
              try{
                var direct=root.querySelectorAll(sel);
                for(var i=0;i<direct.length;i++){
                  if(isVisible(direct[i])&&(!skipChrome||(!isInsideChromeOrComposer(direct[i])&&!containsMixedConversationHistory(direct[i])))){
                    out.push(direct[i]);
                  }
                }
              }catch(_e){}
              var all=root.querySelectorAll?root.querySelectorAll('*'):[];
              for(var j=0;j<all.length;j++){
                if(all[j].shadowRoot){
                  queryDeepAll(all[j].shadowRoot,sel,out,skipChrome);
                }
              }
            };
            var streaming=false;
            var streamSels=cfg.streamingIndicatorSelectors||[];
            for(var k=0;k<streamSels.length&&!streaming;k++){
              var hits=[];
              queryDeepAll(document,streamSels[k],hits,false);
              for(var h=0;h<hits.length;h++){
                var sp=hits[h];
                var inSidebar=false;
                var sc=sp.parentElement;
                while(sc&&sc.nodeType===1){
                  var stg=String(sc.tagName||'').toLowerCase();
                  if(stg==='nav'||stg==='aside'||stg==='bard-sidenav'||stg==='side-navigation-content'||stg==='conversations-list'||stg==='mat-sidenav'||stg==='mat-drawer'){
                    inSidebar=true;break;
                  }
                  sc=sc.parentElement;
                }
                if(!inSidebar){streaming=true;break;}
              }
            }
            var bestNodes=[];
            var respSels=cfg.responseContainerSelectors||[];
            for(var r=0;r<respSels.length;r++){
              var nodes=[];
              queryDeepAll(document,respSels[r],nodes,true);
              if(nodes.length>0){
                bestNodes=nodes;
                break;
              }
            }
            var latestText='';
            var messageCount=0;
            for(var idx=bestNodes.length-1;idx>=0;idx--){
              var txt=extractCleanText(bestNodes[idx]);
              if(txt.length>0&&!isSameAsExcludedPrompt(txt)){
                latestText=txt;
                messageCount=bestNodes.length;
                break;
              }
            }
            var usedFallback=false;
            if(!latestText&&cfg.allowGenericFallback){
              usedFallback=true;
              var vw=window.innerWidth||1200;
              var vh=window.innerHeight||800;
              var root=document.querySelector('main,[role="main"],mat-sidenav-content,mat-drawer-content,chat-window');
              if(!root||!isVisible(root)){
                var composer=document.querySelector('textarea,[contenteditable="true"],[role="textbox"]');
                if(composer){
                  var p=composer.parentElement;
                  while(p&&p!==document.body){
                    var pr=p.getBoundingClientRect?p.getBoundingClientRect():{width:0,height:0};
                    if(pr.width>=vw*0.35&&pr.height>=vh*0.4){
                      root=p;
                      break;
                    }
                    p=p.parentElement;
                  }
                }
              }
              if(!root){root=document.body;}
              var candidates=[];
              var blocks=root?root.querySelectorAll('div,section,article,p'):[];
              for(var b=0;b<blocks.length;b++){
                var el=blocks[b];
                if(!isVisible(el)||isInsideChromeOrComposer(el)||containsMixedConversationHistory(el)){continue;}
                if(el.querySelector('textarea,[contenteditable="true"],form,nav,aside,bard-sidenav,conversations-list')){continue;}
                var rect=el.getBoundingClientRect();
                var hasLayout=(rect.width>0&&rect.height>0);
                if(hasLayout){
                  if(rect.right<=vw*0.30&&rect.width<=vw*0.28){continue;}
                  if(rect.width<vw*0.22||rect.height<18){continue;}
                  if(rect.height>vh*6&&el.children&&el.children.length>6){continue;}
                }
                var raw=extractCleanText(el);
                if(raw.length<20||isSameAsExcludedPrompt(raw)){continue;}
                var hasMultipleParagraphs=el.querySelectorAll('p,li,h1,h2,h3,h4,pre,blockquote').length>=2;
                var isLeafTextBlock=el.children.length===0||(el.tagName==='P'||el.tagName==='ARTICLE'||el.tagName==='SECTION');
                if(hasMultipleParagraphs||isLeafTextBlock||raw.length>=40){
                  candidates.push({el:el,text:raw,bottom:hasLayout?rect.bottom:b,height:rect.height});
                }
              }
              var filtered=[];
              for(var c=0;c<candidates.length;c++){
                var cand=candidates[c];
                var containsAnother=false;
                for(var d=0;d<candidates.length;d++){
                  if(c!==d&&cand.el.contains(candidates[d].el)){
                    var childText=candidates[d].text;
                    if(childText.length>=cand.text.length*0.85){
                      containsAnother=true;
                      break;
                    }
                  }
                }
                if(!containsAnother){
                  filtered.push(cand);
                }
              }
              if(filtered.length>0){
                filtered.sort(function(a,b){return a.bottom-b.bottom;});
                var chosen=filtered[filtered.length-1];
                latestText=chosen.text;
                messageCount=filtered.length;
              }
            }
            return JSON.stringify({
              ok:true,
              messageCount:messageCount,
              latestMessageText:latestText,
              isStreaming:streaming,
              usedFallback:usedFallback
            });
          }catch(e){
            return JSON.stringify({ok:false,error:String(e)});
          }
        })(\(payloadJSON))
        """
    }

    private static func parseJSONResult(fromCdpPayload payload: String) -> [String: Any]? {
        guard let rawString = DualTargetCdpBridge.extractRuntimeEvaluateStringValue(fromCdpPayload: payload),
              let data = rawString.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return dict
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}

/// Core `@MainActor` Multi-AI Tab Relay state machine.
@MainActor
public final class MultiAiRelayEngine: ObservableObject {
    public static let minParticipants = 2
    public static let maxParticipants = 5

    @Published public private(set) var state: MultiAiRelayState = .idle
    @Published public private(set) var transcript: [MultiAiRelayTranscriptEntry] = []
    @Published public private(set) var liveStreamingPreview: MultiAiRelayStreamingPreview?
    @Published public private(set) var participants: [MultiAiRelayParticipant] = []
    @Published public var mode: MultiAiRelayMode = .pingPong
    @Published public var guardrails: MultiAiRelayGuardrails = MultiAiRelayGuardrails()
    @Published public var initialPrompt: String = ""

    public let adapterRegistry: WebAiAdapterRegistry
    public let zeroAiGuard: OraAIZeroAIDomainGuard
    public var pollIntervalMs: Int = 250

    private var activeTask: Task<Void, Never>?
    private var isPausedFlag: Bool = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var approvalContinuation: CheckedContinuation<String?, Never>?

    public init(
        adapterRegistry: WebAiAdapterRegistry = .shared,
        zeroAiGuard: OraAIZeroAIDomainGuard = OraAIZeroAIDomainGuard()
    ) {
        self.adapterRegistry = adapterRegistry
        self.zeroAiGuard = zeroAiGuard
    }

    deinit {
        activeTask?.cancel()
    }

    // MARK: - Participant & Prompt Sanitization Helpers

    public func setParticipants(_ newParticipants: [MultiAiRelayParticipant]) {
        guard !state.isActive else { return }
        participants = newParticipants
    }

    /// Strips invisible zero-width and dangerous ASCII control characters, caps length, and wraps
    /// the forwarded message in explicit Prism relay delimiters to resist prompt injection.
    public static func sanitizeAndWrapRelayMessage(
        rawText: String,
        senderDisplayName: String,
        round: Int,
        maxRounds: Int,
        receiverRolePrompt: String,
        maxChars: Int
    ) -> String {
        let forbiddenScalars: Set<UInt32> = [
            0x200B, // ZERO WIDTH SPACE
            0x200C, // ZERO WIDTH NON-JOINER
            0x200D, // ZERO WIDTH JOINER
            0x200E, // LEFT-TO-RIGHT MARK
            0x200F, // RIGHT-TO-LEFT MARK
            0x202A, 0x202B, 0x202C, 0x202D, 0x202E, // Bidi overrides
            0xFEFF, // BOM
        ]

        var cleaned = String()
        cleaned.reserveCapacity(min(rawText.count, maxChars))
        for scalar in rawText.unicodeScalars {
            if forbiddenScalars.contains(scalar.value) {
                continue
            }
            if scalar.value < 0x20 && scalar.value != 0x0A && scalar.value != 0x09 {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
        }

        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedMax = MultiAiRelayGuardrails.clampForwardedChars(maxChars)
        if cleaned.count > boundedMax {
            let prefixEnd = cleaned.index(cleaned.startIndex, offsetBy: boundedMax)
            cleaned = String(cleaned[..<prefixEnd]) + "\n[...已達 Prism 安全字數上限截斷]"
        }

        let cleanSender = senderDisplayName
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let cleanRole = receiverRolePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = [
            "[Prism Multi-AI Relay | Round \(round)/\(maxRounds) | From: \(cleanSender)]",
            "---",
            cleaned,
            "---",
        ]
        if !cleanRole.isEmpty {
            lines.append(cleanRole)
        }
        return lines.joined(separator: "\n")
    }

    /// Canonicalizes an HTTP(S) URL to `scheme://host[:port]` for origin-drift enforcement.
    public static func canonicalOrigin(for rawURL: String) -> String? {
        guard let components = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }
        if let port = components.port {
            let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            return isDefault ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    // MARK: - Orchestration Lifecycle

    /// Starts a Multi-AI Tab Relay session asynchronously and returns once the loop finishes or stops.
    public func start(
        participants inputParticipants: [MultiAiRelayParticipant],
        initialPrompt rawPrompt: String,
        mode: MultiAiRelayMode,
        guardrails inputGuardrails: MultiAiRelayGuardrails = MultiAiRelayGuardrails(),
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig = .safeDefault
    ) async throws {
        guard !state.isActive else {
            throw MultiAiRelayError.alreadyRunning
        }

        guard inputParticipants.count >= Self.minParticipants else {
            throw MultiAiRelayError.insufficientParticipants(minimumRequired: Self.minParticipants)
        }
        guard inputParticipants.count <= Self.maxParticipants else {
            throw MultiAiRelayError.tooManyParticipants(maximumAllowed: Self.maxParticipants)
        }

        let trimmedPrompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            throw MultiAiRelayError.emptyInitialPrompt
        }

        let safeGuardrails = MultiAiRelayGuardrails(
            maxRounds: inputGuardrails.maxRounds,
            perTurnTimeoutSeconds: inputGuardrails.perTurnTimeoutSeconds,
            domStabilityWindowMs: inputGuardrails.domStabilityWindowMs,
            maxForwardedChars: inputGuardrails.maxForwardedChars,
            requireHumanApprovalPerTurn: inputGuardrails.requireHumanApprovalPerTurn,
            silentBackgroundMode: inputGuardrails.silentBackgroundMode
        )

        self.participants = inputParticipants
        self.initialPrompt = trimmedPrompt
        self.mode = mode
        self.guardrails = safeGuardrails
        self.transcript = []
        self.liveStreamingPreview = nil
        self.isPausedFlag = false
        self.state = .validating

        // Pre-flight validation across all participating tabs (Fail-Closed).
        do {
            for participant in inputParticipants {
                try await validateParticipantTab(participant, transport: transport, policy: policy)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            self.state = .failed(message)
            throw error
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runRelayLoop(
                participants: inputParticipants,
                initialPrompt: trimmedPrompt,
                mode: mode,
                guardrails: safeGuardrails,
                transport: transport,
                policy: policy
            )
        }
        self.activeTask = task
        await task.value
    }

    /// Launches the relay in a background `@MainActor` Task (convenient for SwiftUI button actions).
    public func startInBackground(
        participants inputParticipants: [MultiAiRelayParticipant],
        initialPrompt rawPrompt: String,
        mode: MultiAiRelayMode,
        guardrails inputGuardrails: MultiAiRelayGuardrails = MultiAiRelayGuardrails(),
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig = .safeDefault
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.start(
                participants: inputParticipants,
                initialPrompt: rawPrompt,
                mode: mode,
                guardrails: inputGuardrails,
                transport: transport,
                policy: policy
            )
        }
    }

    /// Pauses before the next turn dispatch.
    public func pause() {
        guard case .running(let round, _, _) = state else { return }
        isPausedFlag = true
        state = .paused(round: round)
    }

    /// Resumes a paused relay session.
    public func resume() {
        guard isPausedFlag else { return }
        isPausedFlag = false
        let cont = pauseContinuation
        pauseContinuation = nil
        cont?.resume()
    }

    /// Approves the currently pending turn forward (optionally with user-edited text).
    public func approvePendingForward(editedText: String? = nil) {
        guard case .awaitingHumanApproval(let pending) = state else { return }
        let payload = editedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPayload = (payload?.isEmpty == false) ? payload! : pending.proposedPayload
        let cont = approvalContinuation
        approvalContinuation = nil
        cont?.resume(returning: finalPayload)
    }

    /// Rejects the pending turn forward and halts the relay cleanly.
    public func rejectPendingForward() {
        guard case .awaitingHumanApproval = state else { return }
        let cont = approvalContinuation
        approvalContinuation = nil
        cont?.resume(returning: nil)
    }

    /// Immediate Kill Switch: cancels active loop, unblocks any pause/approval wait, and sets `.stopped`.
    public func emergencyStop() {
        isPausedFlag = false
        if let cont = pauseContinuation {
            pauseContinuation = nil
            cont.resume()
        }
        if let cont = approvalContinuation {
            approvalContinuation = nil
            cont.resume(returning: nil)
        }
        activeTask?.cancel()
        activeTask = nil
        liveStreamingPreview = nil
        if state.isActive {
            state = .stopped
        }
    }

    /// Exports the full relay transcript as clean Markdown for sharing or sending to Ora AI.
    public func exportTranscriptMarkdown() -> String {
        var lines: [String] = [
            "# Project Prism Multi-AI Relay 對話紀錄",
            "",
            "- **模式**：\(mode.displayName)",
            "- **參與者**：\(participants.map(\.displayName).joined(separator: "、"))",
            "- **初始主題**：\(initialPrompt)",
            "",
        ]
        for entry in transcript {
            lines.append("## Round \(entry.round) — \(entry.senderDisplayName)（\(entry.senderProvider.badgeShortName)）")
            if let receiver = entry.receiverDisplayName {
                lines.append("_轉發對象：\(receiver) · 耗時：\(entry.durationMs) ms_")
            }
            lines.append("")
            lines.append(entry.messageText)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Internal State Machine

    private func runRelayLoop(
        participants: [MultiAiRelayParticipant],
        initialPrompt: String,
        mode: MultiAiRelayMode,
        guardrails: MultiAiRelayGuardrails,
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig
    ) async {
        defer {
            activeTask = nil
            liveStreamingPreview = nil
        }

        let turnSchedule = buildTurnSchedule(
            participants: participants,
            mode: mode,
            maxRounds: guardrails.maxRounds
        )

        var pendingPayload = initialPrompt
        var previousSender: MultiAiRelayParticipant?

        for (stepIndex, turn) in turnSchedule.enumerated() {
            if Task.isCancelled {
                state = .stopped
                return
            }

            if isPausedFlag {
                state = .paused(round: turn.round)
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.pauseContinuation = cont
                }
                if Task.isCancelled {
                    state = .stopped
                    return
                }
            }

            let target = turn.participant

            // Step-by-step human approval gate (after the initial prompt or before every forward).
            if guardrails.requireHumanApprovalPerTurn, let prev = previousSender {
                let pending = MultiAiRelayPendingApproval(
                    round: turn.round,
                    fromParticipant: prev,
                    toParticipant: target,
                    proposedPayload: pendingPayload
                )
                state = .awaitingHumanApproval(pending)
                let decision = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                    self.approvalContinuation = cont
                }
                guard let approvedText = decision, !Task.isCancelled else {
                    transcript.append(
                        MultiAiRelayTranscriptEntry(
                            round: turn.round,
                            senderTargetID: prev.targetID,
                            senderDisplayName: prev.displayName,
                            senderProvider: prev.provider,
                            receiverTargetID: target.targetID,
                            receiverDisplayName: target.displayName,
                            messageText: "使用者取消本輪轉發",
                            status: .rejected
                        )
                    )
                    state = .stopped
                    return
                }
                pendingPayload = approvedText
            }

            let turnStart = DispatchTime.now().uptimeNanoseconds

            do {
                // Re-validate origin & Zero-AI before touching the tab on every single turn.
                try await validateParticipantTab(target, transport: transport, policy: policy)

                let adapter = adapterRegistry.adapter(
                    forURL: target.allowedOrigin,
                    preferredProvider: target.provider
                ) ?? WebAiAdapterRegistry.builtInAdapters[0]

                // Snapshot baseline response before sending so we detect genuinely new output.
                let baseline = try await transport.observeLatestResponse(on: target.targetID, adapter: adapter)
                let nextParticipant = (stepIndex + 1 < turnSchedule.count) ? turnSchedule[stepIndex + 1].participant : nil

                state = .running(round: turn.round, activeTargetID: target.targetID, phase: "送出訊息給 \(target.displayName)")
                try await transport.sendPrompt(
                    to: target.targetID,
                    text: pendingPayload,
                    adapter: adapter,
                    silentBackground: guardrails.silentBackgroundMode
                )

                state = .running(round: turn.round, activeTargetID: target.targetID, phase: "等待 \(target.displayName) 生成回覆")
                let replyText = try await waitForStableResponse(
                    round: turn.round,
                    target: target,
                    nextReceiverName: nextParticipant?.displayName,
                    adapter: adapter,
                    baseline: baseline,
                    sentPrompt: pendingPayload,
                    guardrails: guardrails,
                    transport: transport,
                    policy: policy
                )
                liveStreamingPreview = nil

                let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - turnStart) / 1_000_000)

                transcript.append(
                    MultiAiRelayTranscriptEntry(
                        round: turn.round,
                        senderTargetID: target.targetID,
                        senderDisplayName: target.displayName,
                        senderProvider: target.provider,
                        receiverTargetID: nextParticipant?.targetID,
                        receiverDisplayName: nextParticipant?.displayName,
                        messageText: replyText,
                        status: .completed,
                        durationMs: elapsedMs
                    )
                )

                if let next = nextParticipant {
                    pendingPayload = Self.sanitizeAndWrapRelayMessage(
                        rawText: replyText,
                        senderDisplayName: target.displayName,
                        round: turn.round,
                        maxRounds: guardrails.maxRounds,
                        receiverRolePrompt: next.rolePrompt,
                        maxChars: guardrails.maxForwardedChars
                    )
                }
                previousSender = target
            } catch is CancellationError {
                state = .stopped
                return
            } catch {
                let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                transcript.append(
                    MultiAiRelayTranscriptEntry(
                        round: turn.round,
                        senderTargetID: target.targetID,
                        senderDisplayName: target.displayName,
                        senderProvider: target.provider,
                        messageText: detail,
                        status: .failed
                    )
                )
                state = .failed(detail)
                return
            }
        }

        state = .completed(totalRounds: guardrails.maxRounds)
    }

    private struct ScheduledTurn {
        let round: Int
        let participant: MultiAiRelayParticipant
    }

    private func buildTurnSchedule(
        participants: [MultiAiRelayParticipant],
        mode: MultiAiRelayMode,
        maxRounds: Int
    ) -> [ScheduledTurn] {
        var schedule: [ScheduledTurn] = []
        switch mode {
        case .pingPong:
            let pair = Array(participants.prefix(2))
            for r in 1...maxRounds {
                for p in pair {
                    schedule.append(ScheduledTurn(round: r, participant: p))
                }
            }
        case .roundRobin:
            for r in 1...maxRounds {
                for p in participants {
                    schedule.append(ScheduledTurn(round: r, participant: p))
                }
            }
        case .moderatorPanel:
            let moderator = participants[0]
            let panelists = Array(participants.dropFirst())
            for r in 1...maxRounds {
                for panelist in panelists {
                    schedule.append(ScheduledTurn(round: r, participant: panelist))
                }
                schedule.append(ScheduledTurn(round: r, participant: moderator))
            }
        }
        return schedule
    }

    private func validateParticipantTab(
        _ participant: MultiAiRelayParticipant,
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig
    ) async throws {
        guard let snapshot = try await transport.inspectTab(targetID: participant.targetID) else {
            throw MultiAiRelayError.targetNotFound(targetID: participant.targetID)
        }
        if snapshot.isIncognito {
            throw MultiAiRelayError.incognitoTabForbidden(targetID: participant.targetID)
        }
        if zeroAiGuard.isBlocked(url: snapshot.url, policy: policy) {
            throw MultiAiRelayError.zeroAiDomainBlocked(targetID: participant.targetID, url: snapshot.url)
        }
        guard let expectedOrigin = Self.canonicalOrigin(for: participant.allowedOrigin),
              let actualOrigin = Self.canonicalOrigin(for: snapshot.url),
              expectedOrigin == actualOrigin
        else {
            throw MultiAiRelayError.originDriftDetected(
                targetID: participant.targetID,
                expectedOrigin: participant.allowedOrigin,
                actualOrigin: snapshot.url
            )
        }
    }

    /// Dual streaming-completion detector: requires new non-empty text (distinct from the sent prompt),
    /// `isStreaming == false` with stability for `guardrails.domStabilityWindowMs`, plus a stale-streaming
    /// safeguard so false-positive spinner/busy indicators elsewhere on the page never hang until 90s timeout.
    private func waitForStableResponse(
        round: Int,
        target: MultiAiRelayParticipant,
        nextReceiverName: String?,
        adapter: WebAiDomAdapter,
        baseline: RelayResponseObservation,
        sentPrompt: String,
        guardrails: MultiAiRelayGuardrails,
        transport: MultiAiRelayTabTransport,
        policy: SecurityPolicyConfig
    ) async throws -> String {
        let timeoutNanos = UInt64(guardrails.perTurnTimeoutSeconds) * 1_000_000_000
        let stabilityNanos = UInt64(guardrails.domStabilityWindowMs) * 1_000_000
        // If a false-positive streaming indicator stays true while generated text stops changing completely
        // for `max(6s, 3 * stabilityWindow)`, treat generation as finished instead of timing out at 90s.
        let staleStreamingFallbackNanos = max(UInt64(6_000) * 1_000_000, stabilityNanos * 3)
        let pollMs = max(10, pollIntervalMs)
        let startNanos = DispatchTime.now().uptimeNanoseconds
        let normalizedSentPrompt = sentPrompt
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let displayLabel = target.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? target.targetID
            : target.displayName

        var lastObservedText = baseline.latestMessageText
        var sawNewContent = false
        var stableSinceNanos: UInt64?
        var lastTextChangeNanos: UInt64?

        while true {
            try Task.checkCancellation()

            let now = DispatchTime.now().uptimeNanoseconds
            if now - startNanos > timeoutNanos {
                throw MultiAiRelayError.turnTimedOut(
                    targetID: displayLabel,
                    timeoutSeconds: guardrails.perTurnTimeoutSeconds
                )
            }

            // Re-check origin drift during long streaming turns.
            try await validateParticipantTab(target, transport: transport, policy: policy)

            let obs = try await transport.observeLatestResponse(on: target.targetID, adapter: adapter)
            let trimmed = obs.latestMessageText.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedObserved = trimmed
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let echoesSentPrompt = (!normalizedSentPrompt.isEmpty && normalizedObserved == normalizedSentPrompt)
                || normalizedObserved.hasPrefix("[Prism Multi-AI Relay | Round")

            let isDifferentFromBaseline =
                !trimmed.isEmpty
                && !echoesSentPrompt
                && (obs.messageCount > baseline.messageCount || trimmed != baseline.latestMessageText)

            if isDifferentFromBaseline {
                if !sawNewContent && lastTextChangeNanos == nil {
                    lastTextChangeNanos = now
                }
                sawNewContent = true
            }

            if sawNewContent {
                if !trimmed.isEmpty {
                    let preview = MultiAiRelayStreamingPreview(
                        round: round,
                        senderTargetID: target.targetID,
                        senderDisplayName: displayLabel,
                        senderProvider: target.provider,
                        receiverDisplayName: nextReceiverName,
                        partialText: trimmed,
                        isStreaming: obs.isStreaming
                    )
                    if liveStreamingPreview != preview {
                        liveStreamingPreview = preview
                    }
                }
                if trimmed != lastObservedText {
                    lastObservedText = trimmed
                    lastTextChangeNanos = now
                    stableSinceNanos = obs.isStreaming ? nil : now
                } else if obs.isStreaming {
                    stableSinceNanos = nil
                    if let changedAt = lastTextChangeNanos,
                       !trimmed.isEmpty,
                       now - changedAt >= staleStreamingFallbackNanos
                    {
                        return trimmed
                    }
                } else {
                    if let since = stableSinceNanos {
                        if now - since >= stabilityNanos {
                            guard !trimmed.isEmpty else {
                                throw MultiAiRelayError.emptyResponseExtracted(targetID: displayLabel)
                            }
                            return trimmed
                        }
                    } else {
                        stableSinceNanos = now
                    }
                }
            }

            try await Task.sleep(for: .milliseconds(pollMs))
        }
    }
}
