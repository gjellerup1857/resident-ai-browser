//! Provider-specific HTTP payload and header adapters.
//!
//! Supports:
//! - OpenAI-compatible Chat Completions (`OpenRouterFree`, `OpenRouterPaid`,
//!   `OpenAi`, `Gemini`, `DeepSeek`, `Groq`)
//! - Anthropic Messages API (`Anthropic`)
//! - Local Ollama `/api/chat` (`Ollama`)

use crate::secret::RedactedSecret;
use crate::types::{ChatRequest, ChatRole, ModelEndpoint, ProviderKind, RouterConfig, TokenUsage};
use serde_json::{json, Map, Value};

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
