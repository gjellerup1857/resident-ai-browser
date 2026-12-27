//! `cdp-harness`: Sprint 1 Chrome DevTools Protocol client, offline replay server,
//! and integration / red-team verification suite for Project Prism's pure Rust core.

pub mod cdp_client;
pub mod fixtures;
pub mod replay_server;

pub use cdp_client::{CdpDiscoveryClient, CdpError, CdpSession, CdpTargetInfo};
pub use replay_server::{OfflineCdpReplayServer, RecordedCdpCommand, ReplayTargetFixture};

pub fn harness_name() -> &'static str {
    "cdp-harness"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn harness_wiring_sanity() {
        assert_eq!(harness_name(), "cdp-harness");
    }

    #[tokio::test]
    async fn offline_replay_cdp_full_protocol_roundtrip() {
        let server = OfflineCdpReplayServer::start(vec![
            fixtures::ecommerce_checkout_fixture(),
            fixtures::zero_ai_bank_fixture(),
            fixtures::tech_article_fixture(),
        ])
        .await
        .expect("start offline CDP replay server");

        let discovery = CdpDiscoveryClient::new(server.http_base_url()).unwrap();
        let targets = discovery.list_targets().await.expect("list /json/list");
        assert_eq!(targets.len(), 3);

        let checkout_ws = server.ws_url_for_target("tab-checkout");
        let mut session = CdpSession::connect(&checkout_ws)
            .await
            .expect("connect CDP websocket");

        let ax_tree = session
            .get_full_ax_tree()
            .await
            .expect("Accessibility.getFullAXTree");
        let node_count = ax_tree["nodes"].as_array().map(|a| a.len()).unwrap_or(0);
        assert!(
            node_count > 180,
            "expected realistic bloated AXTree fixture"
        );

        let snapshot = session
            .capture_dom_snapshot()
            .await
            .expect("DOMSnapshot.captureSnapshot");
        assert!(snapshot["documents"].as_array().is_some());

        let eval = session
            .evaluate_js("document.title")
            .await
            .expect("Runtime.evaluate");
        assert_eq!(eval["result"]["value"], "Prism Store — Checkout");

        session
            .click_at(230.0, 462.0)
            .await
            .expect("Input.dispatchMouseEvent click sequence");

        session.close().await.unwrap();

        let recorded = server.recorded_commands();
        let methods: Vec<&str> = recorded.iter().map(|c| c.method.as_str()).collect();
        assert!(methods.contains(&"Accessibility.getFullAXTree"));
        assert!(methods.contains(&"DOMSnapshot.captureSnapshot"));
        assert!(methods.contains(&"Runtime.evaluate"));
        assert_eq!(
            methods
                .iter()
                .filter(|m| **m == "Input.dispatchMouseEvent")
                .count(),
            3
        );
    }
}
