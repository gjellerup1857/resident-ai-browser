//! Zero Data Retention (ZDR) hard policy gate.
//!
//! When `zdr_only` is enabled, non-ZDR endpoints are strictly rejected with
//! [`RouterError::ZdrPolicyViolation`] and never silently downgraded.

use crate::types::{ChatRequest, ModelEndpoint, RouterConfig, RouterError};

/// Deterministic Zero Data Retention policy evaluator.
pub struct ZdrGate;

impl ZdrGate {
    /// Returns `true` if ZDR must be enforced for the combination of router
    /// configuration and per-request requirement.
    ///
    /// Note: a per-request flag can only tighten policy (`false -> true`), never
    /// relax `config.zdr_only = true`.
    pub const fn is_enforced(config: &RouterConfig, request: &ChatRequest) -> bool {
        config.zdr_only || request.require_zdr
    }

    /// Checks whether a single endpoint complies with the active ZDR mode.
    pub fn check_endpoint(endpoint: &ModelEndpoint, zdr_enforced: bool) -> Result<(), RouterError> {
        if !zdr_enforced || endpoint.effective_supports_zdr() {
            return Ok(());
        }
        Err(RouterError::ZdrPolicyViolation {
            reason: format!(
                "endpoint '{}' ({}/{}) does not support Zero Data Retention (ZDR)",
                endpoint.id, endpoint.provider, endpoint.model_id
            ),
        })
    }

    /// Filters candidate endpoints under the active ZDR policy.
    ///
    /// If `zdr_enforced == true` and no endpoints support ZDR, returns
    /// [`RouterError::ZdrPolicyViolation`] instead of silently downgrading.
    pub fn filter_endpoints(
        endpoints: &[ModelEndpoint],
        zdr_enforced: bool,
    ) -> Result<Vec<&ModelEndpoint>, RouterError> {
        if endpoints.is_empty() {
            return Err(RouterError::NoEndpointsConfigured);
        }

        if !zdr_enforced {
            return Ok(endpoints.iter().collect());
        }

        let compliant: Vec<&ModelEndpoint> = endpoints
            .iter()
            .filter(|ep| ep.effective_supports_zdr())
            .collect();

        if compliant.is_empty() {
            return Err(RouterError::ZdrPolicyViolation {
                reason: format!(
                    "zdr_only is enabled and none of the {} configured endpoint(s) support ZDR",
                    endpoints.len()
                ),
            });
        }

        Ok(compliant)
    }
}
