use std::collections::HashMap;

use prism_distiller::{
    clamp_max_tokens, estimate_tokens, validate_max_tokens, AxTreeDistillRequest, AxTreeDistiller,
    DistillerError, DomNodeInput, ReaderDistiller, ReaderOptions, SupplementalDomNode,
    ViewportRect, MAX_MAX_TOKENS, MIN_MAX_TOKENS,
};
use serde_json::{json, Value};

// ============================================================================
// Realistic E-Commerce & News CDP AXTree fixture generators (hundreds of nodes)
// ============================================================================

struct CdpFixture {
    nodes: Vec<Value>,
    next_id: usize,
    next_backend: i64,
}

impl CdpFixture {
    fn new(start_backend: i64) -> Self {
        Self {
            nodes: Vec::with_capacity(400),
            next_id: 1,
            next_backend: start_backend,
        }
    }

    fn push(
        &mut self,
        parent_id: Option<usize>,
        role: &str,
        name: &str,
        ignored: bool,
        bounds: Option<(f64, f64, f64, f64)>,
        extra_props: Vec<Value>,
    ) -> usize {
        let id = self.next_id;
        let backend_id = self.next_backend;
        self.next_id += 1;
        self.next_backend += 1;

        let mut props = vec![
            json!({ "name": "focusable", "value": { "type": "boolean", "value": matches!(role, "button" | "link" | "textbox" | "searchbox" | "combobox" | "checkbox") } }),
            json!({ "name": "focused", "value": { "type": "boolean", "value": false } }),
        ];
        props.extend(extra_props);

        let mut obj = json!({
            "nodeId": id.to_string(),
            "ignored": ignored,
            "role": { "type": "role", "value": role },
            "chromeRole": { "type": "internalRole", "value": 100 + (id % 50) },
            "name": { "type": "computedString", "value": name },
            "properties": props,
            "childIds": [],
            "backendDOMNodeId": backend_id,
            "frameId": "MAIN_FRAME_001"
        });

        if let Some(pid) = parent_id {
            obj["parentId"] = json!(pid.to_string());
        }
        if let Some((x, y, w, h)) = bounds {
            obj["bounds"] = json!({ "x": x, "y": y, "width": w, "height": h });
        }
        self.nodes.push(obj);
        id
    }

    fn set_last_value(&mut self, val: &str) {
        if let Some(last) = self.nodes.last_mut() {
            last["value"] = json!({ "type": "string", "value": val });
        }
    }

    fn finish(self) -> String {
        serde_json::to_string(&json!({ "nodes": self.nodes })).unwrap()
    }
}

/// Builds a realistic e-commerce checkout / product page CDP `Accessibility.getFullAXTree` payload
/// containing ~350 nodes: generic wrappers, StaticText/InlineTextBox duplicates, ignored SVG icons,
/// hidden drawers, zero-size trackers, off-screen product cards/reviews, and 9 in-viewport controls.
fn build_realistic_ecommerce_cdp_json() -> String {
    let mut fx = CdpFixture::new(1000);

    // Root document
    let root_id = fx.push(
        None,
        "RootWebArea",
        "Prism Store — MacBook Pro M4 Checkout",
        false,
        Some((0.0, 0.0, 1440.0, 4200.0)),
        vec![json!({ "name": "url", "value": { "type": "string", "value": "https://shop.example.com/checkout" } })],
    );

    // In-viewport top bar & search (y: 12..60)
    fx.push(
        Some(root_id),
        "searchbox",
        "Search products",
        false,
        Some((220.0, 16.0, 420.0, 36.0)),
        vec![],
    );
    fx.set_last_value("MacBook Pro");

    fx.push(
        Some(root_id),
        "link",
        "Cart (2)",
        false,
        Some((1280.0, 16.0, 96.0, 36.0)),
        vec![json!({ "name": "url", "value": { "type": "string", "value": "https://shop.example.com/cart" } })],
    );

    // Heading in viewport
    fx.push(
        Some(root_id),
        "heading",
        "Express Checkout",
        false,
        Some((80.0, 96.0, 500.0, 42.0)),
        vec![json!({ "name": "level", "value": { "type": "integer", "value": 1 } })],
    );

    // Enclosing `<form method="POST">` container
    let form_id = fx.push(
        Some(root_id),
        "form",
        "Payment Form",
        false,
        Some((80.0, 150.0, 620.0, 540.0)),
        vec![json!({ "name": "method", "value": { "type": "string", "value": "POST" } })],
    );

    // Interactive controls inside POST form (in viewport y: 180..620)
    fx.push(
        Some(form_id),
        "textbox",
        "Email",
        false,
        Some((100.0, 180.0, 400.0, 38.0)),
        vec![json!({ "name": "inputType", "value": { "type": "string", "value": "email" } })],
    );
    fx.set_last_value("alex@prism.dev");

    fx.push(
        Some(form_id),
        "textbox",
        "Card Number",
        false,
        Some((100.0, 240.0, 400.0, 38.0)),
        vec![
            json!({ "name": "autocomplete", "value": { "type": "string", "value": "cc-number" } }),
        ],
    );
    fx.set_last_value("4242-4242-4242-4242");

    fx.push(
        Some(form_id),
        "textbox",
        "Account Password",
        false,
        Some((100.0, 300.0, 400.0, 38.0)),
        vec![
            json!({ "name": "inputType", "value": { "type": "string", "value": "password" } }),
            json!({ "name": "protected", "value": { "type": "boolean", "value": true } }),
        ],
    );
    fx.set_last_value("super-secret-pass");

    fx.push(
        Some(form_id),
        "combobox",
        "Shipping Country",
        false,
        Some((100.0, 360.0, 260.0, 38.0)),
        vec![json!({ "name": "expanded", "value": { "type": "boolean", "value": false } })],
    );

    fx.push(
        Some(form_id),
        "checkbox",
        "Save address for next order",
        false,
        Some((100.0, 420.0, 24.0, 24.0)),
        vec![json!({ "name": "checked", "value": { "type": "tristate", "value": "true" } })],
    );

    fx.push(
        Some(form_id),
        "button",
        "Checkout",
        false,
        Some((100.0, 480.0, 220.0, 48.0)),
        vec![],
    );

    // 1. Add 120 in-viewport structural noise nodes (generic containers, StaticText, InlineTextBox)
    for i in 0..40 {
        let div_id = fx.push(
            Some(root_id),
            "generic",
            "",
            false,
            Some((740.0, 120.0 + (i as f64) * 14.0, 580.0, 18.0)),
            vec![],
        );
        let st_id = fx.push(
            Some(div_id),
            "StaticText",
            &format!("Order Summary Line Item #{i}: AppleCare+ Warranty & Accessories"),
            false,
            Some((740.0, 120.0 + (i as f64) * 14.0, 540.0, 16.0)),
            vec![],
        );
        fx.push(
            Some(st_id),
            "InlineTextBox",
            &format!("Order Summary Line Item #{i}"),
            false,
            Some((740.0, 120.0 + (i as f64) * 14.0, 240.0, 16.0)),
            vec![],
        );
    }

    // 2. Add 60 ignored nodes (tracking pixels, decorative SVGs, aria-hidden wrappers)
    for i in 0..60 {
        fx.push(
            Some(root_id),
            "button",
            &format!("Ignored Icon {i}"),
            true,
            Some((20.0, 100.0 + (i as f64) * 10.0, 20.0, 20.0)),
            vec![],
        );
    }

    // 3. Add a hidden drawer subtree (parent hidden=true -> children must also be culled!)
    let drawer_id = fx.push(
        Some(root_id),
        "dialog",
        "Hidden Coupon Drawer",
        false,
        Some((100.0, 100.0, 400.0, 400.0)),
        vec![json!({ "name": "hidden", "value": { "type": "boolean", "value": true } })],
    );
    for i in 0..25 {
        fx.push(
            Some(drawer_id),
            "button",
            &format!("Hidden Coupon {i}"),
            false,
            Some((120.0, 140.0 + (i as f64) * 12.0, 180.0, 32.0)),
            vec![],
        );
    }

    // 4. Add 15 zero-area collapsed nodes inside viewport coordinates
    for i in 0..15 {
        fx.push(
            Some(root_id),
            "link",
            &format!("Collapsed Link {i}"),
            false,
            Some((100.0, 200.0, 0.0, 0.0)),
            vec![],
        );
    }

    // 5. Add 120 off-screen below-the-fold product recommendations & reviews (y = 1100..3900)
    for i in 0..120 {
        let y = 1100.0 + (i as f64) * 24.0;
        let role = if i % 2 == 0 { "button" } else { "link" };
        fx.push(
            Some(root_id),
            role,
            &format!("Offscreen Recommended Product #{i} — Add to Cart"),
            false,
            Some((80.0, y, 300.0, 40.0)),
            vec![json!({ "name": "url", "value": { "type": "string", "value": format!("https://shop.example.com/item/{i}") } })],
        );
    }

    fx.finish()
}

/// Builds a realistic news article page CDP AXTree with ~275 nodes.
fn build_realistic_news_cdp_json() -> String {
    let mut fx = CdpFixture::new(5000);

    let root_id = fx.push(
        None,
        "RootWebArea",
        "Tech Daily — Native Browsers Return on macOS",
        false,
        Some((0.0, 0.0, 1440.0, 6000.0)),
        vec![],
    );

    fx.push(
        Some(root_id),
        "heading",
        "Why Native Rust + AppKit Browsers Outperform Electron",
        false,
        Some((180.0, 120.0, 760.0, 64.0)),
        vec![],
    );
    fx.push(
        Some(root_id),
        "button",
        "Subscribe",
        false,
        Some((1200.0, 20.0, 140.0, 36.0)),
        vec![],
    );
    fx.push(
        Some(root_id),
        "button",
        "Bookmark Article",
        false,
        Some((180.0, 210.0, 160.0, 34.0)),
        vec![],
    );
    fx.push(
        Some(root_id),
        "link",
        "By Mei-Ling Chen",
        false,
        Some((360.0, 210.0, 180.0, 34.0)),
        vec![],
    );

    for i in 0..90 {
        let p_id = fx.push(
            Some(root_id),
            "paragraph",
            "",
            false,
            Some((180.0, 260.0 + (i as f64) * 6.0, 760.0, 20.0)),
            vec![],
        );
        fx.push(
            Some(p_id),
            "StaticText",
            &format!("Paragraph {i}: Memory efficiency and 120Hz ProMotion responsiveness matter."),
            false,
            Some((180.0, 260.0 + (i as f64) * 6.0, 760.0, 18.0)),
            vec![],
        );
    }

    for i in 0..90 {
        fx.push(
            Some(root_id),
            "link",
            &format!("Related Story #{i}: Benchmarks on Apple Silicon M4"),
            false,
            Some((180.0, 1200.0 + (i as f64) * 35.0, 620.0, 28.0)),
            vec![],
        );
    }

    fx.finish()
}

/// Builds a high-density interactive dashboard where 50 interactive controls are ALL inside the
/// visible viewport alongside 150 structural wrappers — proving >= 85% compression holds even
/// without relying primarily on off-screen culling.
fn build_high_density_viewport_cdp_json() -> String {
    let mut fx = CdpFixture::new(9000);
    let root_id = fx.push(
        None,
        "RootWebArea",
        "Analytics Dashboard",
        false,
        Some((0.0, 0.0, 1440.0, 900.0)),
        vec![],
    );

    for i in 0..50 {
        let row = (i / 5) as f64;
        let col = (i % 5) as f64;
        let x = 20.0 + col * 260.0;
        let y = 40.0 + row * 72.0;

        let wrapper_id = fx.push(
            Some(root_id),
            "generic",
            "",
            false,
            Some((x, y, 240.0, 60.0)),
            vec![],
        );
        let role = match i % 3 {
            0 => "button",
            1 => "link",
            _ => "textbox",
        };
        let ctrl_id = fx.push(
            Some(wrapper_id),
            role,
            &format!("Widget Control #{i}"),
            false,
            Some((x + 8.0, y + 8.0, 200.0, 36.0)),
            vec![],
        );
        fx.push(
            Some(ctrl_id),
            "StaticText",
            &format!("Widget Control #{i}"),
            false,
            Some((x + 12.0, y + 14.0, 180.0, 20.0)),
            vec![],
        );
        fx.push(
            Some(wrapper_id),
            "InlineTextBox",
            &format!("Sub-metric {i}"),
            false,
            Some((x + 8.0, y + 44.0, 160.0, 14.0)),
            vec![],
        );
    }

    fx.finish()
}

// ============================================================================
// 1. Mandatory >= 85% AXTree token compression benchmarks (E-commerce & News)
// ============================================================================

#[test]
fn axtree_ecommerce_compression_exceeds_85_percent_and_preserves_guard_metadata() {
    let raw_json = build_realistic_ecommerce_cdp_json();
    let raw_tokens = estimate_tokens(&raw_json);
    let raw_char4_tokens = (raw_json.len() as f64) / 4.0;

    let mut distiller = AxTreeDistiller::new();
    let req = AxTreeDistillRequest::new("tab-checkout", ViewportRect::default_desktop());
    let output = distiller
        .distill_cdp_json(&raw_json, &req)
        .expect("valid CDP JSON");

    assert_eq!(output.axtree_rev, 1);
    assert!(!output.is_delta);
    assert!(
        output.raw_node_count >= 300,
        "raw={}",
        output.raw_node_count
    );
    assert_eq!(
        output.retained_node_count, 9,
        "expected only 9 in-viewport semantic/interactive nodes, got:\n{}",
        output.content
    );

    let compression_ratio = 1.0 - (output.estimated_tokens as f64 / raw_tokens as f64);
    let char4_compression_ratio = 1.0 - ((output.content.len() as f64 / 4.0) / raw_char4_tokens);

    println!(
        "[benchmark:ecommerce] nodes: {} -> {}, tokens: {} -> {} ({:.2}% reduction; char/4: {:.2}%)",
        output.raw_node_count,
        output.retained_node_count,
        raw_tokens,
        output.estimated_tokens,
        compression_ratio * 100.0,
        char4_compression_ratio * 100.0
    );

    assert!(
        compression_ratio >= 0.85,
        "AXTree token compression must be >= 85%, got {:.2}% (raw={}, distilled={})",
        compression_ratio * 100.0,
        raw_tokens,
        output.estimated_tokens
    );
    assert!(
        char4_compression_ratio >= 0.85,
        "char/4 compression must also be >= 85%, got {:.2}%",
        char4_compression_ratio * 100.0
    );

    // Compact short integer node_id formatting checks
    assert!(output
        .content
        .contains("[1] searchbox \"Search products\" value=\"MacBook Pro\""));
    assert!(output.content.contains("button \"Checkout\" method=POST"));
    assert!(output
        .content
        .contains("textbox \"Email\" type=email value=\"alex@prism.dev\""));
    assert!(output
        .content
        .contains("textbox \"Card Number\" type=cc-number value=\"[MASKED]\""));
    assert!(output
        .content
        .contains("textbox \"Account Password\" type=password value=\"[MASKED]\""));

    // Sensitive plaintext MUST NOT leak into distilled LLM prompt content
    assert!(!output.content.contains("4242-4242-4242-4242"));
    assert!(!output.content.contains("super-secret-pass"));

    // Hidden, ignored, collapsed, and off-screen nodes MUST be absent
    assert!(!output.content.contains("Ignored Icon"));
    assert!(!output.content.contains("Hidden Coupon"));
    assert!(!output.content.contains("Collapsed Link"));
    assert!(!output.content.contains("Offscreen Recommended"));

    // Reverse lookup for prism-guard & prism-core
    let checkout_node = output
        .nodes
        .iter()
        .find(|n| n.role == "button" && n.label == "Checkout")
        .expect("Checkout button");
    let resolved = distiller
        .resolve_node("tab-checkout", 1, checkout_node.node_id)
        .expect("resolve current rev");
    assert_eq!(resolved.http_method_hint.as_deref(), Some("POST"));
    assert!(resolved.is_interactive);
    assert!(resolved.backend_node_id.is_some());
    assert!(resolved.bounds.is_some());

    let card_node = output
        .nodes
        .iter()
        .find(|n| n.label == "Card Number")
        .expect("Card Number field");
    assert_eq!(card_node.input_type.as_deref(), Some("cc-number"));
    assert_eq!(card_node.http_method_hint.as_deref(), Some("POST"));

    let pw_node = output
        .nodes
        .iter()
        .find(|n| n.label == "Account Password")
        .expect("Password field");
    assert_eq!(pw_node.input_type.as_deref(), Some("password"));
}

#[test]
fn axtree_news_compression_exceeds_85_percent() {
    let raw_json = build_realistic_news_cdp_json();
    let raw_tokens = estimate_tokens(&raw_json);

    let mut distiller = AxTreeDistiller::new();
    let req = AxTreeDistillRequest::new("tab-news", ViewportRect::default_desktop());
    let output = distiller
        .distill_cdp_json(&raw_json, &req)
        .expect("valid CDP JSON");

    let compression_ratio = 1.0 - (output.estimated_tokens as f64 / raw_tokens as f64);
    println!(
        "[benchmark:news] nodes: {} -> {}, tokens: {} -> {} ({:.2}% reduction)",
        output.raw_node_count,
        output.retained_node_count,
        raw_tokens,
        output.estimated_tokens,
        compression_ratio * 100.0
    );
    assert!(
        compression_ratio >= 0.85,
        "News AXTree compression must be >= 85%, got {:.2}% (raw={}, distilled={})",
        compression_ratio * 100.0,
        raw_tokens,
        output.estimated_tokens
    );
    assert_eq!(output.retained_node_count, 4);
    assert!(output
        .content
        .contains("heading \"Why Native Rust + AppKit Browsers Outperform Electron\""));
    assert!(output.content.contains("button \"Subscribe\""));
    assert!(!output.content.contains("Related Story"));
}

#[test]
fn axtree_high_density_viewport_compression_exceeds_85_percent() {
    let raw_json = build_high_density_viewport_cdp_json();
    let raw_tokens = estimate_tokens(&raw_json);

    let mut distiller = AxTreeDistiller::new();
    let req = AxTreeDistillRequest::new("tab-dashboard", ViewportRect::default_desktop());
    let output = distiller
        .distill_cdp_json(&raw_json, &req)
        .expect("valid CDP JSON");

    assert_eq!(output.retained_node_count, 50);
    let compression_ratio = 1.0 - (output.estimated_tokens as f64 / raw_tokens as f64);
    println!(
        "[benchmark:high_density_viewport] nodes: {} -> {}, tokens: {} -> {} ({:.2}% reduction)",
        output.raw_node_count,
        output.retained_node_count,
        raw_tokens,
        output.estimated_tokens,
        compression_ratio * 100.0
    );
    assert!(
        compression_ratio >= 0.85,
        "High-density viewport compression must be >= 85%, got {:.2}% (raw={}, distilled={})",
        compression_ratio * 100.0,
        raw_tokens,
        output.estimated_tokens
    );
}

// ============================================================================
// 2. Semantic Reader Markdown distiller + `[來源 N]` anchors + ad stripping
// ============================================================================

#[test]
fn reader_distiller_strips_noise_preserves_markdown_and_source_anchors() {
    let html = r#"<!DOCTYPE html>
<html lang="zh-Hant">
<head>
  <meta charset="utf-8">
  <title>Project Prism 評測報告</title>
  <style>body { font-family: -apple-system; } .ad-container { display: block; }</style>
  <script>
    if (window.innerWidth < 800 && score > 10) {
      document.write("<div>FAKE SCRIPT CONTENT</div>");
    }
  </script>
</head>
<body>
  <header role="banner">
    <nav class="main-nav">
      <a href="/home">首頁</a>
      <a href="/pricing">定價</a>
    </nav>
  </header>

  <div class="cookie-banner" id="onetrust-banner-sdk">
    <p>我們使用 Cookie 追蹤廣告成效，請同意。</p>
  </div>

  <div class="ad-container" data-ad-slot="top-728x90">
    <div class="inner-promo"><p>限時特價廣告不應出現！</p></div>
  </div>

  <noscript><p>請開啟 JavaScript</p></noscript>
  <svg width="24" height="24"><svg><path d="M0 0 L10 10"/></svg><text>SVG NOISE</text></svg>

  <main>
    <article class="shadow-card reading-time-box">
      <header class="article-header">
        <h1>Project Prism 原生瀏覽器實測</h1>
      </header>
      <p>透過 <strong>Rust 核心</strong> 與 <em>AppKit 原生視窗</em>，冷啟動低於 <code>0.8s</code>，並參考 <a href="https://example.com/bench">官方基準測試</a> 與 <a href="javascript:alert(1)">危險腳本連結</a>。</p>
      <h2>核心亮點</h2>
      <ul>
        <li>零 Electron 雙重記憶體開銷
          <ul>
            <li>30 分頁較 Chrome 節省 25% 以上 RAM</li>
          </ul>
        </li>
        <li>內建 Brave 等級無廣告防護</li>
      </ul>
      <blockquote>
        <p>安全防線預設全開，紅燈高風險動作零繞過。</p>
      </blockquote>
      <h3>程式碼範例</h3>
      <pre><code class="language-rust">fn main() {
    println!("Hello &lt;Prism&gt; &amp; macOS!");
}</code></pre>
      <h3>效能對照表</h3>
      <table>
        <thead>
          <tr><th>指標</th><th>Chrome</th><th>Prism</th></tr>
        </thead>
        <tbody>
          <tr><td>冷啟動</td><td>1.6s</td><td>0.65s</td></tr>
          <tr><td>AXTree Token</td><td>12,000</td><td>980</td></tr>
        </tbody>
      </table>
      <p style="display: none">隱藏防呆文字不應出現</p>
      <div aria-hidden="true"><p>ARIA 隱藏雜訊不應出現</p></div>
      <div class="sponsored-content"><p>業配贊助連結不應出現</p></div>
    </article>

    <aside class="sidebar">
      <h3>熱門廣告推薦</h3>
      <p>側邊欄雜訊不應出現</p>
    </aside>
  </main>

  <footer>
    <p>Copyright 2026 Example Media. All rights reserved.</p>
  </footer>
</body>
</html>"#;

    let distiller = ReaderDistiller::new();
    let output = distiller.distill(html, 2048);

    assert_eq!(output.title.as_deref(), Some("Project Prism 評測報告"));
    assert!(!output.truncated);
    assert!(output.estimated_tokens < output.raw_estimated_tokens);

    // Stripped noise MUST NOT appear
    for forbidden in [
        "FAKE SCRIPT CONTENT",
        "font-family",
        "首頁",
        "我們使用 Cookie",
        "限時特價廣告",
        "請開啟 JavaScript",
        "SVG NOISE",
        "隱藏防呆文字",
        "ARIA 隱藏雜訊",
        "業配贊助連結",
        "側邊欄雜訊",
        "Copyright 2026",
        "javascript:alert(1)",
    ] {
        assert!(
            !output.markdown.contains(forbidden),
            "forbidden noise leaked into Reader Markdown: `{forbidden}`\n---\n{}",
            output.markdown
        );
    }

    // Preserved semantic Markdown elements
    assert!(output.markdown.contains("# Project Prism 原生瀏覽器實測"));
    assert!(output.markdown.contains("## 核心亮點"));
    assert!(output.markdown.contains("### 程式碼範例"));
    assert!(output.markdown.contains("**Rust 核心**"));
    assert!(output.markdown.contains("*AppKit 原生視窗*"));
    assert!(output.markdown.contains("`0.8s`"));
    assert!(output
        .markdown
        .contains("[官方基準測試](https://example.com/bench)"));
    assert!(output.markdown.contains("危險腳本連結")); // link text kept, dangerous href stripped
    assert!(output.markdown.contains("- 零 Electron 雙重記憶體開銷"));
    assert!(output
        .markdown
        .contains("  - 30 分頁較 Chrome 節省 25% 以上 RAM"));
    assert!(output
        .markdown
        .contains("> 安全防線預設全開，紅燈高風險動作零繞過。"));
    assert!(output
        .markdown
        .contains("```rust\nfn main() {\n    println!(\"Hello <Prism> & macOS!\");\n}\n```"));
    assert!(output.markdown.contains("| 指標 | Chrome | Prism |"));
    assert!(output.markdown.contains("| --- | --- | --- |"));
    assert!(output.markdown.contains("| AXTree Token | 12,000 | 980 |"));

    // Source citation anchors `[來源 1]`, `[來源 2]`, ...
    assert!(
        output.citations.len() >= 5,
        "citations={:?}",
        output.citations
    );
    assert_eq!(output.citations[0].anchor, "[來源 1]");
    assert_eq!(output.citations[1].anchor, "[來源 2]");
    for c in &output.citations {
        assert!(
            output.markdown.contains(&c.anchor),
            "missing citation anchor {} in markdown",
            c.anchor
        );
    }

    // Option to disable source anchors works cleanly
    let no_anchor = distiller.distill_with_options(
        html,
        &ReaderOptions {
            include_source_anchors: false,
            ..ReaderOptions::default()
        },
    );
    assert!(no_anchor.citations.is_empty());
    assert!(!no_anchor.markdown.contains("[來源 1]"));
}

// ============================================================================
// 3. Revision locking (`StaleAxTreeRev`) & Delta Diffing (`+`, `~`, `-`, fallback)
// ============================================================================

fn dom_btn(bid: i64, label: &str, y: f64) -> DomNodeInput {
    DomNodeInput {
        backend_node_id: Some(bid),
        tag: "button".to_string(),
        label: label.to_string(),
        bounds: Some(ViewportRect::new(20.0, y, 160.0, 36.0)),
        visible: true,
        ..DomNodeInput::default()
    }
}

fn dom_input(bid: i64, label: &str, value: &str, y: f64) -> DomNodeInput {
    DomNodeInput {
        backend_node_id: Some(bid),
        tag: "input".to_string(),
        label: label.to_string(),
        value: Some(value.to_string()),
        input_type: Some("text".to_string()),
        bounds: Some(ViewportRect::new(20.0, y, 240.0, 36.0)),
        visible: true,
        ..DomNodeInput::default()
    }
}

#[test]
fn axtree_revision_lock_and_delta_diffing_end_to_end() {
    let mut distiller = AxTreeDistiller::with_history_limit(4);
    let vp = ViewportRect::default_desktop();

    // Rev 1: initial full snapshot (delta_since_rev requested for nonexistent rev 1 -> safe full fallback!)
    let rev1_nodes = vec![
        dom_btn(10, "Home", 10.0),
        dom_input(20, "Search", "", 60.0),
        dom_btn(30, "Checkout", 120.0),
    ];
    let out1 = distiller.distill_dom_nodes(
        &rev1_nodes,
        &AxTreeDistillRequest::new("tab-1", vp).with_delta_since(Some(1)),
    );
    assert_eq!(out1.axtree_rev, 1);
    assert!(
        !out1.is_delta,
        "nonexistent base rev must fall back to full"
    );
    assert_eq!(out1.nodes.len(), 3);
    assert_eq!(out1.nodes[0].node_id, 1); // Home
    assert_eq!(out1.nodes[1].node_id, 2); // Search
    assert_eq!(out1.nodes[2].node_id, 3); // Checkout

    // Separate target `@sidepanel` maintains independent revision sequence starting at 1
    let sp_out = distiller.distill_dom_nodes(
        &[dom_btn(99, "SidePanel Action", 20.0)],
        &AxTreeDistillRequest::new("@sidepanel", vp),
    );
    assert_eq!(sp_out.axtree_rev, 1);
    assert_eq!(distiller.current_rev("@sidepanel"), Some(1));

    // Resolve works at current rev 1
    let home = distiller
        .resolve_node("tab-1", 1, 1)
        .expect("resolve rev 1");
    assert_eq!(home.label, "Home");

    // Rev 2: Home (10) removed, Search (20) modified, Checkout (30) unchanged, Result 1 (40) added
    let rev2_nodes = vec![
        dom_input(20, "Search", "macbook", 60.0),
        dom_btn(30, "Checkout", 120.0),
        dom_btn(40, "Result 1", 180.0),
    ];
    let out2 = distiller.distill_dom_nodes(
        &rev2_nodes,
        &AxTreeDistillRequest::new("tab-1", vp).with_delta_since(Some(1)),
    );
    assert_eq!(out2.axtree_rev, 2);
    assert!(out2.is_delta);

    let delta = out2.delta.as_ref().expect("delta metadata");
    assert_eq!(delta.base_rev, 1);
    assert_eq!(delta.added.len(), 1);
    assert_eq!(delta.modified.len(), 1);
    assert_eq!(delta.removed.len(), 1);

    assert!(out2.content.contains("- [1] button \"Home\""));
    assert!(out2
        .content
        .contains("~ [2] textbox \"Search\" type=text value=\"macbook\""));
    assert!(out2.content.contains("+ [4] button \"Result 1\""));
    // Unchanged node MUST NOT be emitted in delta text
    assert!(
        !out2.content.contains("Checkout"),
        "unchanged node must not be emitted in delta:\n{}",
        out2.content
    );

    // Revision lock MUST reject stale rev 1 with exact `StaleAxTreeRev { expected: 1, current: 2 }`
    let stale_err = distiller.resolve_node("tab-1", 1, 3).unwrap_err();
    assert_eq!(
        stale_err,
        DistillerError::StaleAxTreeRev {
            expected: 1,
            current: 2
        }
    );

    // Unchanged node kept its original short integer `node_id` (#3) and resolves safely at rev 2!
    let unchanged = distiller
        .resolve_node("tab-1", 2, 3)
        .expect("unchanged node remains addressable at rev 2");
    assert_eq!(unchanged.label, "Checkout");
    assert_eq!(unchanged.backend_node_id, Some(30));

    // Added node (#4) resolves at rev 2; removed node (#1) returns NodeNotFound
    let added = distiller
        .resolve_node("tab-1", 2, 4)
        .expect("added node resolves at rev 2");
    assert_eq!(added.label, "Result 1");
    assert!(matches!(
        distiller.resolve_node("tab-1", 2, 1),
        Err(DistillerError::NodeNotFound {
            node_id: 1,
            rev: 2,
            ..
        })
    ));

    // Rev 3: identical DOM -> ultra-low-token no-changes delta
    let out3 = distiller.distill_dom_nodes(
        &rev2_nodes,
        &AxTreeDistillRequest::new("tab-1", vp).with_delta_since(Some(2)),
    );
    assert_eq!(out3.axtree_rev, 3);
    assert!(out3.is_delta);
    assert_eq!(out3.content, "(no changes)");
    assert!(out3.estimated_tokens <= 5);

    // Rev 4: empty page snapshot
    let out4 = distiller.distill_dom_nodes(&[], &AxTreeDistillRequest::new("tab-1", vp));
    assert_eq!(out4.axtree_rev, 4);
    assert!(out4.nodes.is_empty());

    // Rev 5: requesting delta against empty snapshot (rev 4) MUST safely fall back to full (`is_delta = false`)
    let out5 = distiller.distill_dom_nodes(
        &rev2_nodes,
        &AxTreeDistillRequest::new("tab-1", vp).with_delta_since(Some(4)),
    );
    assert_eq!(out5.axtree_rev, 5);
    assert!(
        !out5.is_delta,
        "delta against empty history snapshot must fall back to full"
    );
    assert!(out5.content.contains("Checkout"));

    // Requesting delta against an evicted old rev (history limit = 4, so rev 1 is gone) falls back safely
    let out6 = distiller.distill_dom_nodes(
        &rev2_nodes,
        &AxTreeDistillRequest::new("tab-1", vp).with_delta_since(Some(1)),
    );
    assert_eq!(out6.axtree_rev, 6);
    assert!(!out6.is_delta);

    // Invalidate target bumps rev and rejects rev 6
    let invalidated_rev = distiller.invalidate_target("tab-1");
    assert_eq!(invalidated_rev, Some(7));
    assert_eq!(
        distiller.resolve_node("tab-1", 6, 1).unwrap_err(),
        DistillerError::StaleAxTreeRev {
            expected: 6,
            current: 7
        }
    );

    // Unknown target returns TargetNotFound
    assert!(matches!(
        distiller.resolve_node("nonexistent-tab", 1, 1),
        Err(DistillerError::TargetNotFound { .. })
    ));
}

// ============================================================================
// 4. `max_tokens` boundary enforcement (256..=8192) & supplemental DOM hints
// ============================================================================

#[test]
fn max_tokens_bounds_and_truncation_are_strictly_enforced() {
    assert_eq!(clamp_max_tokens(0), MIN_MAX_TOKENS);
    assert_eq!(clamp_max_tokens(128), MIN_MAX_TOKENS);
    assert_eq!(clamp_max_tokens(256), 256);
    assert_eq!(clamp_max_tokens(2048), 2048);
    assert_eq!(clamp_max_tokens(8192), 8192);
    assert_eq!(clamp_max_tokens(50_000), MAX_MAX_TOKENS);

    assert!(validate_max_tokens(255).is_err());
    assert_eq!(validate_max_tokens(256), Ok(256));
    assert_eq!(validate_max_tokens(8192), Ok(8192));
    assert!(validate_max_tokens(8193).is_err());

    // Build a huge bilingual HTML document exceeding 10,000 tokens
    let mut big_html = String::from("<html><body><h1>長篇技術規格書</h1>");
    for i in 1..=260 {
        big_html.push_str(&format!(
            "<p>第 {i} 段：Project Prism for macOS delivers native AppKit performance with zero Electron overhead and deterministic Rust security guards.</p>\n"
        ));
    }
    big_html.push_str("</body></html>");

    let distiller = ReaderDistiller::new();

    // Minimum contract bound (256)
    let out_min = distiller.distill(&big_html, 256);
    assert!(out_min.truncated);
    assert!(
        out_min.estimated_tokens <= 256,
        "estimated_tokens={} exceeded 256",
        out_min.estimated_tokens
    );
    assert_eq!(estimate_tokens(&out_min.markdown), out_min.estimated_tokens);
    for c in &out_min.citations {
        assert!(out_min.markdown.contains(&c.anchor));
    }

    // Out-of-range low value (50) clamps safely to 256
    let out_low = distiller.distill(&big_html, 50);
    assert!(out_low.truncated);
    assert!(out_low.estimated_tokens <= MIN_MAX_TOKENS);

    // Out-of-range high value (99_999) clamps safely to 8192
    let out_high = distiller.distill(&big_html, 99_999);
    assert!(out_high.truncated);
    assert!(
        out_high.estimated_tokens <= MAX_MAX_TOKENS,
        "estimated_tokens={} exceeded 8192",
        out_high.estimated_tokens
    );
}

#[test]
fn cdp_distiller_merges_supplemental_dom_bounds_and_security_hints() {
    // Realistic raw Chrome CDP output often omits `bounds` on AXNode and supplies them via DOMSnapshot.
    let raw_json = serde_json::to_string(&json!({
        "nodes": [
            {
                "nodeId": "1",
                "ignored": false,
                "role": { "type": "role", "value": "RootWebArea" },
                "name": { "type": "computedString", "value": "Bank Transfer" },
                "childIds": ["2", "3"],
                "backendDOMNodeId": 100
            },
            {
                "nodeId": "2",
                "ignored": false,
                "parentId": "1",
                "role": { "type": "role", "value": "button" },
                "name": { "type": "computedString", "value": "確認轉帳" },
                "backendDOMNodeId": 201
            },
            {
                "nodeId": "3",
                "ignored": false,
                "parentId": "1",
                "role": { "type": "role", "value": "button" },
                "name": { "type": "computedString", "value": "Offscreen Footer Button" },
                "backendDOMNodeId": 202
            }
        ]
    }))
    .unwrap();

    let mut hints = HashMap::new();
    hints.insert(
        201,
        SupplementalDomNode {
            bounds: Some(ViewportRect::new(40.0, 200.0, 140.0, 40.0)),
            input_type: None,
            http_method_hint: Some("POST".to_string()),
            hidden: Some(false),
        },
    );
    hints.insert(
        202,
        SupplementalDomNode {
            bounds: Some(ViewportRect::new(40.0, 2200.0, 140.0, 40.0)),
            input_type: None,
            http_method_hint: None,
            hidden: Some(false),
        },
    );

    let mut distiller = AxTreeDistiller::new();
    let req = AxTreeDistillRequest::new("tab-bank", ViewportRect::default_desktop());
    let output = distiller
        .distill_cdp_json_with_dom_hints(&raw_json, &req, &hints)
        .expect("distill with hints");

    assert_eq!(output.retained_node_count, 1);
    assert_eq!(output.nodes[0].label, "確認轉帳");
    assert_eq!(output.nodes[0].http_method_hint.as_deref(), Some("POST"));
    assert!(!output.content.contains("Offscreen Footer Button"));
}

// ============================================================================
// 5. Additional edge-case tests (invalid JSON, semantic delta, viewport edges,
//    AXTree max_tokens truncation, reader false-positive guard & entities)
// ============================================================================

#[test]
fn axtree_invalid_json_returns_error_and_respects_max_tokens() {
    let mut distiller = AxTreeDistiller::new();
    let vp = ViewportRect::default_desktop();
    let req = AxTreeDistillRequest::new("tab-err", vp);
    assert!(matches!(
        distiller.distill_cdp_json("{not valid json", &req),
        Err(DistillerError::InvalidCdpPayload(_))
    ));

    // Many visible buttons inside viewport with minimum max_tokens (256)
    let nodes: Vec<DomNodeInput> = (0..160)
        .map(|i| {
            dom_btn(
                1000 + i,
                &format!("Action Button Number {i} With Descriptive Label"),
                (i as f64) * 4.0,
            )
        })
        .collect();
    let out = distiller.distill_dom_nodes(&nodes, &req.with_max_tokens(256));
    assert!(out.truncated);
    assert!(
        out.estimated_tokens <= 256,
        "tokens={}",
        out.estimated_tokens
    );
    assert_eq!(estimate_tokens(&out.content), out.estimated_tokens);
}

#[test]
fn axtree_delta_works_without_backend_ids_and_handles_viewport_boundaries() {
    let mut distiller = AxTreeDistiller::new();
    let vp = ViewportRect::new(0.0, 0.0, 1000.0, 800.0);

    let make = |label: &str, val: Option<&str>, y: f64| DomNodeInput {
        backend_node_id: None,
        tag: "input".to_string(),
        label: label.to_string(),
        value: val.map(str::to_string),
        bounds: Some(ViewportRect::new(10.0, y, 200.0, 40.0)),
        visible: true,
        ..DomNodeInput::default()
    };

    // y = 780..820 partially overlaps 0..800 -> retained; y = 800..840 only touches edge -> excluded
    let rev1 = vec![
        make("Query", Some("a"), 20.0),
        make("EdgeOverlap", None, 780.0),
        make("EdgeOutside", None, 800.0),
    ];
    let o1 = distiller.distill_dom_nodes(&rev1, &AxTreeDistillRequest::new("tab-sem", vp));
    assert_eq!(o1.retained_node_count, 2);
    assert!(o1.content.contains("EdgeOverlap"));
    assert!(!o1.content.contains("EdgeOutside"));

    // Modify Query, remove EdgeOverlap, add Filter
    let rev2 = vec![make("Query", Some("ab"), 20.0), make("Filter", None, 80.0)];
    let o2 = distiller.distill_dom_nodes(
        &rev2,
        &AxTreeDistillRequest::new("tab-sem", vp).with_delta_since(Some(1)),
    );
    assert!(o2.is_delta);
    assert!(o2.content.contains("~ [1] textbox \"Query\" value=\"ab\""));
    assert!(o2.content.contains("+ [3] textbox \"Filter\""));
    assert!(o2.content.contains("- [2] textbox \"EdgeOverlap\""));
}

#[test]
fn reader_avoids_false_positive_ad_stripping_and_decodes_entities() {
    let html = r#"
<title>Fallback Heading Title</title>
<div class="header loading download pad-4 shadow-lg">
  <p>Entities: &mdash; &copy; &#39; &#x2713; &amp; &lt;tag&gt;</p>
  <ol>
    <li>First step</li>
    <li>Second step</li>
  </ol>
  <h4>Sub Section</h4>
  <h5>Detail</h5>
  <h6>Footnote</h6>
  <table>
    <tr><td>Key</td><td>Value</td></tr>
    <tr><td>Rust</td><td>1.80+</td></tr>
  </table>
</div>
"#;

    let distiller = ReaderDistiller::new();
    let out = distiller.distill(html, 2048);

    // Fallback title promoted to H1 because body has no `<h1>`
    assert!(out.markdown.starts_with("# Fallback Heading Title"));
    assert!(out.markdown.contains("Entities: — © ' ✓ & <tag>"));
    assert!(out.markdown.contains("1. First step"));
    assert!(out.markdown.contains("2. Second step"));
    assert!(out.markdown.contains("#### Sub Section"));
    assert!(out.markdown.contains("##### Detail"));
    assert!(out.markdown.contains("###### Footnote"));
    assert!(out
        .markdown
        .contains("| Key | Value |\n| --- | --- |\n| Rust | 1.80+ |"));
}
