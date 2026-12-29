//! Provider-specific HTTP payload and header adapters.
//!
//! Supports:
//! - OpenAI-compatible Chat Completions (`OpenRouterFree`, `OpenRouterPaid`,
//!   `OpenAi`, `Gemini`, `DeepSeek`, `Groq`)
//! - Anthropic Messages API (`Anthropic`)
//! - Local Ollama `/api/chat` (`Ollama`)

use crate::secret::RedactedSecret;
use crate::types::{ChatRequest, ChatRole, ModelEndpoint, ProviderKind, RouterConfig, TokenUsage};
use reqwest::Url;
use serde_json::{json, Map, Value};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::str::FromStr;

/// Default Anthropic API version header value.
pub const ANTHROPIC_API_VERSION: &str = "2023-06-01";

/// Default `max_tokens` for Anthropic requests when omitted by the caller.
pub const DEFAULT_ANTHROPIC_MAX_TOKENS: u32 = 1024;

/// Auth header representation keeping the credential wrapped in [`RedactedSecret`].
#[derive(Debug, Clone)]
pub enum AuthHeader {
    /// `Authorization: Bearer <secret>`
    Bearer(RedactedSecret),
    /// Custom header name (e.g. `x-api-key`) with raw secret value.
    Header {
        name: String,
        secret: RedactedSecret,
    },
}

/// Provider-adapted outbound HTTP request ready to be dispatched.
#[derive(Debug, Clone)]
pub struct PreparedHttpRequest {
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub auth: Option<AuthHeader>,
    pub body: Value,
}

/// Normalized response parsed from a provider-specific JSON payload.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedProviderResponse {
    pub content: String,
    pub model_id: String,
    pub usage: Option<TokenUsage>,
}

/// Validates a [`ModelEndpoint`] base or derived request URL against HTTPS and
/// anti-SSRF security rules.
///
/// Rules enforced unconditionally:
/// - Must be a syntactically valid URL with no surrounding whitespace, control
///   characters, embedded userinfo (`user:pass@`), query string, or fragment.
/// - For [`ProviderKind::Ollama`]: only explicit local loopback hosts
///   (`localhost`, `127.0.0.1`, `[::1]`) over `http://` or `https://` are
///   permitted; all other private, link-local, metadata, or remote hosts are
///   rejected.
/// - For all remote providers:
///   - By default (`allow_insecure_local_endpoints_for_test == false`), only
///     `https://` to non-private, non-loopback, non-link-local, non-metadata,
///     non-unspecified public hosts is allowed.
///   - When `allow_insecure_local_endpoints_for_test == true`, explicit local
///     loopback (`127.0.0.1`, `localhost`, `[::1]`) over `http://` or
///     `https://` is additionally permitted for local mock servers, while all
///     other private/link-local/metadata networks and non-loopback `http://`
///     URLs remain strictly blocked.
pub fn validate_endpoint_url(
    provider: ProviderKind,
    raw_url: &str,
    allow_insecure_local_endpoints_for_test: bool,
) -> Result<(), String> {
    if raw_url.is_empty() {
        return Err("endpoint URL must not be empty".to_string());
    }
    if raw_url.trim() != raw_url || raw_url.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err(
            "endpoint URL must not contain surrounding whitespace or control characters"
                .to_string(),
        );
    }

    // Reject any embedded '@' in the authority segment before full parsing so
    // even empty userinfo forms like `https://@api.openai.com` are rejected
    // without ever echoing credentials in error strings.
    if let Some((_, after_scheme)) = raw_url.split_once("://") {
        let authority_end = after_scheme
            .find(['/', '?', '#'])
            .unwrap_or(after_scheme.len());
        if after_scheme[..authority_end].contains('@') {
            return Err("endpoint URL must not contain embedded userinfo credentials".to_string());
        }
    }

    let parsed = Url::parse(raw_url).map_err(|_| "endpoint URL is malformed".to_string())?;

    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("endpoint URL must not contain embedded userinfo credentials".to_string());
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err("endpoint URL must not contain query parameters or fragments".to_string());
    }

    let scheme = parsed.scheme();
    let raw_host = parsed
        .host_str()
        .filter(|h| !h.is_empty())
        .ok_or_else(|| "endpoint URL is missing a host".to_string())?;

    let is_explicit_loopback = is_explicit_local_loopback_host(raw_host);

    if matches!(provider, ProviderKind::Ollama) {
        if scheme != "http" && scheme != "https" {
            return Err(format!(
                "Ollama endpoint scheme '{scheme}' is not allowed (expected http or https)"
            ));
        }
        if !is_explicit_loopback {
            return Err(
                "Ollama endpoint must target an explicit loopback host (localhost, 127.0.0.1, or [::1])"
                    .to_string(),
            );
        }
        return Ok(());
    }

    // Remote providers: optional explicit loopback exception ONLY when tests opt in.
    if allow_insecure_local_endpoints_for_test && is_explicit_loopback {
        if scheme != "http" && scheme != "https" {
            return Err(format!(
                "test loopback endpoint scheme '{scheme}' is not allowed (expected http or https)"
            ));
        }
        return Ok(());
    }

    if scheme != "https" {
        return Err(format!(
            "remote provider '{provider}' requires https:// (got '{scheme}://')"
        ));
    }

    validate_public_remote_host(raw_host)
}

/// Returns `true` strictly for the explicit local loopback hosts
/// `localhost`, `127.0.0.1`, or `[::1]` (normalized by `url::Url`).
fn is_explicit_local_loopback_host(raw_host: &str) -> bool {
    if raw_host.starts_with('[') && raw_host.ends_with(']') {
        let inner = &raw_host[1..raw_host.len() - 1];
        return Ipv6Addr::from_str(inner)
            .map(|ip| ip == Ipv6Addr::LOCALHOST)
            .unwrap_or(false);
    }

    if let Ok(v4) = Ipv4Addr::from_str(raw_host) {
        return v4 == Ipv4Addr::LOCALHOST;
    }

    raw_host.eq_ignore_ascii_case("localhost")
}

/// Rejects loopback, private, link-local, cloud-metadata, unspecified,
/// IPv4-mapped/compatible/NAT64 IPv6, and internal/single-label hostnames.
fn validate_public_remote_host(raw_host: &str) -> Result<(), String> {
    if raw_host.starts_with('[') && raw_host.ends_with(']') {
        let inner = &raw_host[1..raw_host.len() - 1];
        let ip = Ipv6Addr::from_str(inner)
            .map_err(|_| "endpoint URL contains an invalid IPv6 host".to_string())?;
        if is_ipv6_forbidden_for_remote(ip) {
            return Err(format!(
                "remote endpoint IPv6 host '[{ip}]' is in a forbidden loopback, private, link-local, or reserved range"
            ));
        }
        return Ok(());
    }

    if let Ok(ip) = Ipv4Addr::from_str(raw_host) {
        if is_ipv4_forbidden_for_remote(ip) {
            return Err(format!(
                "remote endpoint IPv4 host '{ip}' is in a forbidden loopback, private, link-local, or reserved range"
            ));
        }
        return Ok(());
    }

    let normalized = raw_host.trim_end_matches('.').to_ascii_lowercase();
    if normalized.is_empty() {
        return Err("endpoint URL host must not be empty".to_string());
    }

    if normalized == "localhost"
        || normalized.ends_with(".localhost")
        || normalized.ends_with(".local")
        || normalized.ends_with(".internal")
        || !normalized.contains('.')
    {
        return Err(format!(
            "remote endpoint host '{normalized}' is forbidden (loopback, local, internal, or non-FQDN)"
        ));
    }

    Ok(())
}

/// Returns `true` if `ip` belongs to a loopback, private, link-local,
/// cloud-metadata, unspecified, IPv4-mapped/NAT64/Teredo, or otherwise
/// non-public address range forbidden for remote LLM providers.
pub fn is_ip_forbidden_for_remote(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_ipv4_forbidden_for_remote(v4),
        IpAddr::V6(v6) => is_ipv6_forbidden_for_remote(v6),
    }
}

/// Returns `true` strictly for local loopback IP addresses (`127.0.0.0/8` or `::1`),
/// excluding IPv4-mapped IPv6 forms like `::ffff:127.0.0.1` and all non-loopback ranges.
pub fn is_ip_strict_loopback(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => v6.is_loopback(),
    }
}

fn is_ipv4_forbidden_for_remote(ip: Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    let is_current_network = a == 0; // 0.0.0.0/8
    let is_cgnat = a == 100 && (b & 0b1100_0000) == 64; // 100.64.0.0/10 (includes 100.100.100.200)
    let is_benchmarking = a == 198 && (b == 18 || b == 19); // 198.18.0.0/15
    let is_reserved_future = a >= 240; // 240.0.0.0/4

    ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.is_broadcast()
        || ip.is_multicast()
        || ip.is_documentation()
        || is_current_network
        || is_cgnat
        || is_benchmarking
        || is_reserved_future
}

fn is_ipv6_forbidden_for_remote(ip: Ipv6Addr) -> bool {
    if let Some(mapped_v4) = ip.to_ipv4_mapped() {
        return is_ipv4_forbidden_for_remote(mapped_v4);
    }
    // Deprecated IPv4-compatible IPv6 (e.g. `::127.0.0.1`, `::169.254.169.254`).
    if let Some(compat_v4) = ip.to_ipv4() {
        if is_ipv4_forbidden_for_remote(compat_v4) {
            return true;
        }
    }

    let segs = ip.segments();
    // NAT64 well-known prefix `64:ff9b::/96` embeds an IPv4 address in the low 32 bits.
    if segs[0] == 0x0064
        && segs[1] == 0xff9b
        && segs[2] == 0
        && segs[3] == 0
        && segs[4] == 0
        && segs[5] == 0
    {
        let embedded_v4 = Ipv4Addr::new(
            (segs[6] >> 8) as u8,
            segs[6] as u8,
            (segs[7] >> 8) as u8,
            segs[7] as u8,
        );
        if is_ipv4_forbidden_for_remote(embedded_v4) {
            return true;
        }
    }

    // 6to4 prefix `2002::/16` embeds an IPv4 address in segments 1..=2.
    if segs[0] == 0x2002 {
        let embedded_v4 = Ipv4Addr::new(
            (segs[1] >> 8) as u8,
            segs[1] as u8,
            (segs[2] >> 8) as u8,
            segs[2] as u8,
        );
        if is_ipv4_forbidden_for_remote(embedded_v4) {
            return true;
        }
    }

    let is_nat64_local = segs[0] == 0x0064 && segs[1] == 0xff9b && segs[2] == 0x0001; // 64:ff9b:1::/48 (RFC 8215)
    let is_teredo = segs[0] == 0x2001 && segs[1] == 0x0000; // 2001::/32 (RFC 4380)
    let is_benchmarking = segs[0] == 0x2001 && segs[1] == 0x0002 && segs[2] == 0x0000; // 2001:2::/48 (RFC 5180)
    let is_unique_local = (segs[0] & 0xfe00) == 0xfc00; // fc00::/7
    let is_link_local = (segs[0] & 0xffc0) == 0xfe80; // fe80::/10
    let is_deprecated_site_local = (segs[0] & 0xffc0) == 0xfec0; // fec0::/10
    let is_documentation = segs[0] == 0x2001 && segs[1] == 0x0db8; // 2001:db8::/32
    let is_discard = segs[0] == 0x0100 && segs[1] == 0 && segs[2] == 0 && segs[3] == 0; // 100::/64

    ip.is_loopback()
        || ip.is_unspecified()
        || ip.is_multicast()
        || is_nat64_local
        || is_teredo
        || is_benchmarking
        || is_unique_local
        || is_link_local
        || is_deprecated_site_local
        || is_documentation
        || is_discard
}

/// Stateless adapter translating unified chat requests/responses to and from
/// provider-specific wire protocols.
pub struct ProviderAdapter;

impl ProviderAdapter {
    /// Builds the wire-level URL, headers, auth header, and JSON body for `endpoint`.
    pub fn build_request(
        endpoint: &ModelEndpoint,
        request: &ChatRequest,
        secret: Option<RedactedSecret>,
        zdr_enforced: bool,
        config: &RouterConfig,
    ) -> PreparedHttpRequest {
        let base = endpoint.base_url.trim_end_matches('/');
        let mut headers = Vec::with_capacity(endpoint.extra_headers.len() + 4);
        headers.push(("Content-Type".to_string(), "application/json".to_string()));

        match endpoint.provider {
            ProviderKind::OpenRouterFree
            | ProviderKind::OpenRouterPaid
            | ProviderKind::OpenAi
            | ProviderKind::Gemini
            | ProviderKind::DeepSeek
            | ProviderKind::Groq => {
                if endpoint.provider.is_openrouter() {
                    if !config.openrouter_referer.is_empty() {
                        headers.push((
                            "HTTP-Referer".to_string(),
                            config.openrouter_referer.clone(),
                        ));
                    }
                    if !config.openrouter_title.is_empty() {
                        headers.push(("X-Title".to_string(), config.openrouter_title.clone()));
                    }
                }
                headers.extend(endpoint.extra_headers.iter().cloned());

                let messages: Vec<Value> = request
                    .messages
                    .iter()
                    .map(|msg| {
                        json!({
                            "role": msg.role.as_str(),
                            "content": msg.content,
                        })
                    })
                    .collect();

                let mut body_map = Map::new();
                body_map.insert(
                    "model".to_string(),
                    Value::String(endpoint.model_id.clone()),
                );
                body_map.insert("messages".to_string(), Value::Array(messages));
                body_map.insert("stream".to_string(), Value::Bool(false));
                if let Some(temp) = request.temperature {
                    body_map.insert("temperature".to_string(), json!(temp));
                }
                if let Some(max_tokens) = request.max_tokens {
                    body_map.insert("max_tokens".to_string(), json!(max_tokens));
                }
                if endpoint.provider.is_openrouter() && zdr_enforced {
                    body_map.insert(
                        "provider".to_string(),
                        json!({
                            "data_collection": "deny",
                            "zdr": true
                        }),
                    );
                }

                PreparedHttpRequest {
                    url: format!("{base}/chat/completions"),
                    headers,
                    auth: secret.map(AuthHeader::Bearer),
                    body: Value::Object(body_map),
                }
            }
            ProviderKind::Anthropic => {
                headers.push((
                    "anthropic-version".to_string(),
                    ANTHROPIC_API_VERSION.to_string(),
                ));
                headers.extend(endpoint.extra_headers.iter().cloned());

                let mut system_parts = Vec::new();
                let mut messages = Vec::new();
                for msg in &request.messages {
                    match msg.role {
                        ChatRole::System => system_parts.push(msg.content.as_str()),
                        ChatRole::User | ChatRole::Assistant => {
                            messages.push(json!({
                                "role": msg.role.as_str(),
                                "content": msg.content,
                            }));
                        }
                    }
                }

                let mut body_map = Map::new();
                body_map.insert(
                    "model".to_string(),
                    Value::String(endpoint.model_id.clone()),
                );
                body_map.insert(
                    "max_tokens".to_string(),
                    json!(request.max_tokens.unwrap_or(DEFAULT_ANTHROPIC_MAX_TOKENS)),
                );
                body_map.insert("messages".to_string(), Value::Array(messages));
                if !system_parts.is_empty() {
                    body_map.insert(
                        "system".to_string(),
                        Value::String(system_parts.join("\n\n")),
                    );
                }
                if let Some(temp) = request.temperature {
                    body_map.insert("temperature".to_string(), json!(temp));
                }

                PreparedHttpRequest {
                    url: format!("{base}/messages"),
                    headers,
                    auth: secret.map(|s| AuthHeader::Header {
                        name: "x-api-key".to_string(),
                        secret: s,
                    }),
                    body: Value::Object(body_map),
                }
            }
            ProviderKind::Ollama => {
                headers.extend(endpoint.extra_headers.iter().cloned());

                let messages: Vec<Value> = request
                    .messages
                    .iter()
                    .map(|msg| {
                        json!({
                            "role": msg.role.as_str(),
                            "content": msg.content,
                        })
                    })
                    .collect();

                let mut body_map = Map::new();
                body_map.insert(
                    "model".to_string(),
                    Value::String(endpoint.model_id.clone()),
                );
                body_map.insert("messages".to_string(), Value::Array(messages));
                body_map.insert("stream".to_string(), Value::Bool(false));

                let mut options = Map::new();
                if let Some(temp) = request.temperature {
                    options.insert("temperature".to_string(), json!(temp));
                }
                if let Some(max_tokens) = request.max_tokens {
                    options.insert("num_predict".to_string(), json!(max_tokens));
                }
                if !options.is_empty() {
                    body_map.insert("options".to_string(), Value::Object(options));
                }

                PreparedHttpRequest {
                    url: format!("{base}/api/chat"),
                    headers,
                    auth: secret.map(AuthHeader::Bearer),
                    body: Value::Object(body_map),
                }
            }
        }
    }

    /// Parses a provider JSON response body into a normalized [`ParsedProviderResponse`].
    pub fn parse_response(
        provider: ProviderKind,
        requested_model: &str,
        body: &[u8],
    ) -> Result<ParsedProviderResponse, String> {
        let json: Value =
            serde_json::from_slice(body).map_err(|err| format!("invalid JSON response: {err}"))?;

        match provider {
            ProviderKind::OpenRouterFree
            | ProviderKind::OpenRouterPaid
            | ProviderKind::OpenAi
            | ProviderKind::Gemini
            | ProviderKind::DeepSeek
            | ProviderKind::Groq => parse_openai_compatible(&json, requested_model),
            ProviderKind::Anthropic => parse_anthropic(&json, requested_model),
            ProviderKind::Ollama => parse_ollama(&json, requested_model),
        }
    }
}

fn parse_openai_compatible(
    json: &Value,
    requested_model: &str,
) -> Result<ParsedProviderResponse, String> {
    let first_choice = json
        .get("choices")
        .and_then(Value::as_array)
        .and_then(|choices| choices.first())
        .ok_or_else(|| "missing choices[0] in OpenAI-compatible response".to_string())?;

    let message = first_choice
        .get("message")
        .ok_or_else(|| "missing choices[0].message in OpenAI-compatible response".to_string())?;

    let content = match message.get("content") {
        Some(Value::String(text)) => text.clone(),
        Some(Value::Array(parts)) => {
            let mut combined = String::new();
            for part in parts {
                if let Some(text) = part.get("text").and_then(Value::as_str) {
                    combined.push_str(text);
                }
            }
            combined
        }
        _ => {
            return Err("missing string/array choices[0].message.content".to_string());
        }
    };

    let model_id = json
        .get("model")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(requested_model)
        .to_string();

    let usage = json.get("usage").and_then(|u| {
        let prompt = u.get("prompt_tokens").and_then(Value::as_u64)? as u32;
        let completion = u.get("completion_tokens").and_then(Value::as_u64)? as u32;
        let total = u
            .get("total_tokens")
            .and_then(Value::as_u64)
            .map(|v| v as u32)
            .unwrap_or(prompt.saturating_add(completion));
        Some(TokenUsage {
            prompt_tokens: prompt,
            completion_tokens: completion,
            total_tokens: total,
        })
    });

    Ok(ParsedProviderResponse {
        content,
        model_id,
        usage,
    })
}

fn parse_anthropic(json: &Value, requested_model: &str) -> Result<ParsedProviderResponse, String> {
    let blocks = json
        .get("content")
        .and_then(Value::as_array)
        .ok_or_else(|| "missing content array in Anthropic response".to_string())?;

    let mut content = String::new();
    for block in blocks {
        if block.get("type").and_then(Value::as_str) == Some("text") {
            if let Some(text) = block.get("text").and_then(Value::as_str) {
                content.push_str(text);
            }
        }
    }

    if content.is_empty() && !blocks.is_empty() {
        return Err("Anthropic response contained no text content blocks".to_string());
    }

    let model_id = json
        .get("model")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(requested_model)
        .to_string();

    let usage = json.get("usage").and_then(|u| {
        let prompt = u.get("input_tokens").and_then(Value::as_u64)? as u32;
        let completion = u.get("output_tokens").and_then(Value::as_u64)? as u32;
        Some(TokenUsage {
            prompt_tokens: prompt,
            completion_tokens: completion,
            total_tokens: prompt.saturating_add(completion),
        })
    });

    Ok(ParsedProviderResponse {
        content,
        model_id,
        usage,
    })
}

fn parse_ollama(json: &Value, requested_model: &str) -> Result<ParsedProviderResponse, String> {
    let content = json
        .get("message")
        .and_then(|m| m.get("content"))
        .and_then(Value::as_str)
        .ok_or_else(|| "missing message.content in Ollama /api/chat response".to_string())?
        .to_string();

    let model_id = json
        .get("model")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(requested_model)
        .to_string();

    let usage = match (
        json.get("prompt_eval_count").and_then(Value::as_u64),
        json.get("eval_count").and_then(Value::as_u64),
    ) {
        (Some(prompt), Some(completion)) => {
            let prompt = prompt as u32;
            let completion = completion as u32;
            Some(TokenUsage {
                prompt_tokens: prompt,
                completion_tokens: completion,
                total_tokens: prompt.saturating_add(completion),
            })
        }
        _ => None,
    };

    Ok(ParsedProviderResponse {
        content,
        model_id,
        usage,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_providers_allow_https_public_urls() {
        let cases = [
            (ProviderKind::OpenRouterFree, "https://openrouter.ai/api/v1"),
            (ProviderKind::OpenRouterPaid, "https://openrouter.ai/api/v1"),
            (ProviderKind::OpenAi, "https://api.openai.com/v1"),
            (ProviderKind::Anthropic, "https://api.anthropic.com/v1"),
            (
                ProviderKind::Gemini,
                "https://generativelanguage.googleapis.com/v1beta/openai",
            ),
            (ProviderKind::DeepSeek, "https://api.deepseek.com/v1"),
            (ProviderKind::Groq, "https://api.groq.com/openai/v1"),
        ];
        for (provider, url) in cases {
            assert!(
                validate_endpoint_url(provider, url, false).is_ok(),
                "expected {provider} URL {url} to be allowed"
            );
        }
    }

    #[test]
    fn remote_providers_reject_http_private_loopback_metadata_mapped_ipv6_and_userinfo() {
        let blocked_urls = [
            // Plain HTTP
            "http://api.openai.com/v1",
            "http://openrouter.ai/api/v1",
            "ftp://api.openai.com/v1",
            // Loopback
            "http://127.0.0.1:8080/v1",
            "https://127.0.0.1/v1",
            "https://127.0.0.2/v1",
            "https://[::1]/v1",
            "https://localhost/v1",
            "https://LOCALHOST/v1",
            "https://localhost./v1",
            "https://api.localhost/v1",
            // Non-standard IPv4 encodings for 127.0.0.1
            "https://2130706433/v1",
            "https://0x7f000001/v1",
            "https://0177.0.0.1/v1",
            "https://127.1/v1",
            // Private RFC1918 & RFC4193
            "https://10.0.0.1/v1",
            "https://10.255.255.254/v1",
            "https://172.16.0.1/v1",
            "https://172.31.255.254/v1",
            "https://192.168.0.1/v1",
            "https://192.168.1.100/v1",
            "https://[fc00::1]/v1",
            "https://[fd12:3456:789a::1]/v1",
            // Link-local & cloud metadata
            "https://169.254.169.254/latest/meta-data",
            "http://169.254.169.254/latest/meta-data",
            "https://169.254.0.1/v1",
            "https://[fe80::1]/v1",
            "https://metadata.google.internal/computeMetadata/v1",
            "https://printer.local/v1",
            "https://100.100.100.200/latest/meta-data",
            // Unspecified
            "https://0.0.0.0/v1",
            "https://0.1.2.3/v1",
            "https://[::]/v1",
            // IPv4-mapped, IPv4-compatible, NAT64, 6to4, NAT64 local-use, Teredo, benchmarking IPv6
            "https://[::ffff:127.0.0.1]/v1",
            "https://[::ffff:169.254.169.254]/v1",
            "https://[::ffff:10.0.0.1]/v1",
            "https://[::ffff:192.168.1.1]/v1",
            "https://[::169.254.169.254]/v1",
            "https://[64:ff9b::169.254.169.254]/v1",
            "https://[64:ff9b:1::1]/v1",
            "https://[64:ff9b:1:ffff::a9fe:a9fe]/v1",
            "https://[2001::1]/v1",
            "https://[2001:0:4136:e378:8000:63bf:3fff:fdd2]/v1",
            "https://[2001:2::1]/v1",
            "https://[2001:2:0:ffff::1]/v1",
            "https://[2002:a9fe:a9fe::1]/v1",
            // Single-label internal hostnames
            "https://metadata/v1",
            "https://internal-proxy/v1",
            // Embedded userinfo / query / fragment / whitespace
            "https://user:supersecretpass@api.openai.com/v1",
            "https://tokenonly@openrouter.ai/api/v1",
            "https://@api.openai.com/v1",
            "https://api.openai.com/v1?redirect=evil",
            "https://api.openai.com/v1#frag",
            " https://api.openai.com/v1",
            "",
        ];

        for provider in [
            ProviderKind::OpenRouterFree,
            ProviderKind::OpenRouterPaid,
            ProviderKind::OpenAi,
            ProviderKind::Anthropic,
            ProviderKind::Gemini,
            ProviderKind::DeepSeek,
            ProviderKind::Groq,
        ] {
            for url in blocked_urls {
                let err = validate_endpoint_url(provider, url, false)
                    .expect_err(&format!("expected {provider} to reject unsafe URL '{url}'"));
                assert!(
                    !err.contains("supersecretpass"),
                    "error message must never echo embedded credentials: {err}"
                );
            }
        }
    }

    #[test]
    fn ollama_allows_only_explicit_loopback_and_blocks_ssrf() {
        let allowed = [
            "http://127.0.0.1:11434",
            "https://127.0.0.1:11434",
            "http://127.0.0.1",
            "http://localhost:11434",
            "https://localhost:11434",
            "http://[::1]:11434",
            "https://[::1]:11434",
        ];
        for url in allowed {
            assert!(
                validate_endpoint_url(ProviderKind::Ollama, url, false).is_ok(),
                "expected Ollama to allow local loopback URL '{url}'"
            );
        }

        let blocked = [
            "http://169.254.169.254:11434",
            "https://169.254.169.254",
            "http://10.0.0.1:11434",
            "http://172.16.0.1:11434",
            "http://192.168.1.50:11434",
            "http://0.0.0.0:11434",
            "http://[::]:11434",
            "http://[fe80::1]:11434",
            "http://[::ffff:169.254.169.254]:11434",
            "https://api.openai.com/v1",
            "http://user:pass@127.0.0.1:11434",
            "ftp://127.0.0.1:11434",
            "http://127.0.0.1:11434?foo=bar",
        ];
        for url in blocked {
            assert!(
                validate_endpoint_url(ProviderKind::Ollama, url, false).is_err(),
                "expected Ollama to reject non-loopback/unsafe URL '{url}'"
            );
        }
    }

    #[test]
    fn test_escape_hatch_only_permits_explicit_loopback_and_still_blocks_ssrf() {
        // Explicit loopback allowed ONLY when test flag is true.
        for url in [
            "http://127.0.0.1:18080",
            "http://localhost:18080",
            "http://[::1]:18080",
            "https://127.0.0.1:18443",
        ] {
            assert!(validate_endpoint_url(ProviderKind::OpenRouterFree, url, true).is_ok());
            assert!(validate_endpoint_url(ProviderKind::OpenRouterFree, url, false).is_err());
        }

        // Non-loopback private/metadata/plain-remote HTTP MUST remain blocked even with flag true.
        for url in [
            "http://api.openai.com/v1",
            "http://169.254.169.254/latest/meta-data",
            "https://169.254.169.254/latest/meta-data",
            "https://10.0.0.1/v1",
            "https://192.168.1.1/v1",
            "https://[::ffff:169.254.169.254]/v1",
            "http://user:pass@127.0.0.1:18080",
        ] {
            assert!(
                validate_endpoint_url(ProviderKind::OpenRouterFree, url, true).is_err(),
                "expected SSRF/unsafe URL '{url}' to stay blocked even in test mode"
            );
        }
    }

    #[test]
    fn ipv6_special_ranges_blocked_without_blocking_public_ipv6() {
        let forbidden = [
            "64:ff9b:1::1",
            "64:ff9b:1:abcd::1",
            "2001::1",
            "2001:0:5ef5:79fd::1",
            "2001:2::1",
            "2001:2:0:1234::1",
            "::ffff:169.254.169.254",
            "fc00::1",
            "fe80::1",
        ];
        for raw in forbidden {
            let ip: IpAddr = raw.parse().unwrap();
            assert!(
                is_ip_forbidden_for_remote(ip),
                "expected IPv6 {raw} to be forbidden"
            );
        }

        let public = [
            "2606:4700:4700::1111",
            "2001:4860:4860::8888",
            "2001:1::1",
            "2001:2:1::1",
            "64:ff9b:2::1",
            "1.1.1.1",
            "104.18.7.192",
        ];
        for raw in public {
            let ip: IpAddr = raw.parse().unwrap();
            assert!(
                !is_ip_forbidden_for_remote(ip),
                "expected public IP {raw} to be allowed"
            );
        }

        assert!(is_ip_strict_loopback("127.0.0.1".parse().unwrap()));
        assert!(is_ip_strict_loopback("::1".parse().unwrap()));
        assert!(!is_ip_strict_loopback("::ffff:127.0.0.1".parse().unwrap()));
        assert!(!is_ip_strict_loopback("169.254.169.254".parse().unwrap()));
        assert!(!is_ip_strict_loopback("1.1.1.1".parse().unwrap()));
    }
}
