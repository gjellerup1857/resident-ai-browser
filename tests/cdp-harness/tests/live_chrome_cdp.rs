//! Live Chrome CDP smoke test (`--remote-debugging-port=9222`).
//!
//! Marked `#[ignore]` so CI and headless environments never require a Chrome binary.
//! Run manually against a local Chrome instance:
//!   `/Applications/Google\ Chrome.app/Contents/MacOS/Google\ Chrome --remote-debugging-port=9222`
//!   `cargo test -p cdp-harness --test live_chrome_cdp -- --ignored --nocapture`

use cdp_harness::CdpDiscoveryClient;

#[tokio::test]
#[ignore = "Requires local Chrome running with --remote-debugging-port=9222"]
async fn live_chrome_cdp_end_to_end_probe() {
    let endpoint = std::env::var("PRISM_CHROME_CDP_URL")
        .unwrap_or_else(|_| "http://127.0.0.1:9222".to_string());
    let client = CdpDiscoveryClient::new(&endpoint).expect("build CDP discovery client");

    let (target, mut session) = client
        .connect_first_page()
        .await
        .expect("connect to first live Chrome page target");

    assert!(!target.id.is_empty());

    let ax_tree = session
        .get_full_ax_tree()
        .await
        .expect("Accessibility.getFullAXTree on live Chrome");
    assert!(
        ax_tree.get("nodes").and_then(|n| n.as_array()).is_some(),
        "expected nodes array from Chrome Accessibility.getFullAXTree"
    );

    let snapshot = session
        .capture_dom_snapshot()
        .await
        .expect("DOMSnapshot.captureSnapshot on live Chrome");
    assert!(snapshot.get("documents").is_some());

    let title_eval = session
        .evaluate_js("document.title")
        .await
        .expect("Runtime.evaluate document.title on live Chrome");
    assert!(title_eval.get("result").is_some());

    session.close().await.unwrap();
}
