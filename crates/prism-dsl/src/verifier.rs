use serde::Serialize;
use url::{Host, Origin, Url};

use crate::ast::{
    ActCommand, PolicyBlock, Program, ReadMode, RepeatBodyStmt, Statement, TargetRef,
};
use crate::error::{DslError, Span};
use crate::parser::parse_dsl;

/// 預設安全步數天花板（對齊 `contracts/security/zero_ai_domains.toml` 與 `browser_action_dsl.ebnf`）。
pub const DEFAULT_MAX_STEPS: u8 = 15;

/// Expert Mode 允許的最高步數天花板（硬不變量上限）。
pub const EXPERT_MAX_STEPS_CEILING: u8 = 100;

/// `repeat` 語句允許的最小次數。
pub const MIN_REPEAT_COUNT: u32 = 1;

/// `repeat` 語句允許的最大次數（對齊 EBNF 契約 `1..=5`）。
pub const MAX_REPEAT_COUNT: u32 = 5;

/// 單次 `wait` 語句預設等待上限（10 秒，防 DoS）。
pub const DEFAULT_MAX_WAIT_MS: u64 = 10_000;

/// 單次 `wait` 語句硬上限（30 秒）。
pub const HARD_MAX_WAIT_MS: u64 = 30_000;

/// 整個腳本展開後的累計 `wait` 預設上限（30 秒）。
pub const DEFAULT_MAX_TOTAL_WAIT_MS: u64 = 30_000;

/// 整個腳本展開後的累計 `wait` 硬上限（60 秒）。
pub const HARD_MAX_TOTAL_WAIT_MS: u64 = 60_000;

/// 靜態安全驗證組態。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VerifyConfig {
    /// 呼叫端（如 MCP `prism_run_dsl` 或 UniFFI `run_dsl`）要求的步數上限。
    pub caller_max_steps: u8,
    /// 系統安全策略天花板（預設 15；Security Expert Mode 最高 100）。
    pub ceiling: u8,
    /// 單次 `wait` 指令允許的最大毫秒數（不得高於 `HARD_MAX_WAIT_MS`）。
    pub max_wait_ms: u64,
    /// 展開後整份腳本允許的累計等待毫秒數（不得高於 `HARD_MAX_TOTAL_WAIT_MS`）。
    pub max_total_wait_ms: u64,
}

impl Default for VerifyConfig {
    fn default() -> Self {
        Self {
            caller_max_steps: DEFAULT_MAX_STEPS,
            ceiling: DEFAULT_MAX_STEPS,
            max_wait_ms: DEFAULT_MAX_WAIT_MS,
            max_total_wait_ms: DEFAULT_MAX_TOTAL_WAIT_MS,
        }
    }
}

impl VerifyConfig {
    /// 建立預設天花板（15 步）並套用呼叫端指定步數預算的驗證設定。
    pub fn with_caller_max_steps(caller_max_steps: u8) -> Self {
        Self {
            caller_max_steps,
            ..Self::default()
        }
    }

    /// 建立 Expert Mode 驗證設定（天花板最高 `EXPERT_MAX_STEPS_CEILING = 100`）。
    pub fn expert_mode(caller_max_steps: u8, ceiling: u8) -> Self {
        Self {
            caller_max_steps,
            ceiling,
            ..Self::default()
        }
    }
}

/// 經嚴格驗證且正規化後的 Origin（僅允許 `http` / `https`，嚴格鎖定 scheme + host + effective port）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct AllowedOrigin {
    scheme: String,
    host: String,
    port: u16,
    canonical: String,
}

impl AllowedOrigin {
    pub fn scheme(&self) -> &str {
        &self.scheme
    }

    pub fn host(&self) -> &str {
        &self.host
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// 回傳正規化後的 origin 字串（例如 `https://example.com` 或 `http://127.0.0.1:8080`）。
    pub fn as_str(&self) -> &str {
        &self.canonical
    }

    fn matches_tuple(&self, scheme: &str, host: &str, port: u16) -> bool {
        self.scheme == scheme && self.host == host && self.port == port
    }
}

/// 展開 `repeat` 後的單步執行計畫。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub enum PlanStep {
    Use { target: TargetRef, span: Span },
    Read { mode: ReadMode, span: Span },
    Act { command: ActCommand, span: Span },
    Wait { duration_ms: u64, span: Span },
}

impl PlanStep {
    /// 取得此步驟對應於原始 DSL 腳本的位置資訊。
    pub fn span(&self) -> Span {
        match self {
            Self::Use { span, .. }
            | Self::Read { span, .. }
            | Self::Act { span, .. }
            | Self::Wait { span, .. } => *span,
        }
    }
}

/// 通過全部靜態安全不變量檢查的不可變執行計畫。
///
/// 欄位保持私有且不實作 `Deserialize`，確保只能經由 `verify_dsl` 構造。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct VerifiedPlan {
    policy: PolicyBlock,
    allowed_origins: Vec<AllowedOrigin>,
    effective_max_steps: usize,
    total_wait_ms: u64,
    steps: Vec<PlanStep>,
}

impl VerifiedPlan {
    pub fn policy(&self) -> &PolicyBlock {
        &self.policy
    }

    pub fn allowed_origins(&self) -> &[AllowedOrigin] {
        &self.allowed_origins
    }

    pub fn effective_max_steps(&self) -> usize {
        self.effective_max_steps
    }

    pub fn total_wait_ms(&self) -> u64 {
        self.total_wait_ms
    }

    pub fn total_steps(&self) -> usize {
        self.steps.len()
    }

    pub fn steps(&self) -> &[PlanStep] {
        &self.steps
    }
}

/// 一步完成解析與靜態安全驗證的便利函式。
pub fn parse_and_verify(source: &str, config: &VerifyConfig) -> Result<VerifiedPlan, DslError> {
    let program = parse_dsl(source)?;
    verify_dsl(&program, config)
}

/// 執行 `contracts/dsl/browser_action_dsl.ebnf` 定義的四大靜態安全不變量檢查，
/// 並將所有有界 `repeat` 展開為扁平的 `VerifiedPlan`。
pub fn verify_dsl(program: &Program, config: &VerifyConfig) -> Result<VerifiedPlan, DslError> {
    // 1. 驗證並計算有效步數上限：
    //    effective_max_steps = min(policy.max_steps.unwrap_or(ceiling), caller_max_steps, ceiling)
    if config.ceiling == 0 || config.ceiling > EXPERT_MAX_STEPS_CEILING {
        return Err(DslError::InvalidMaxSteps {
            value: u32::from(config.ceiling),
            min: 1,
            max: u32::from(EXPERT_MAX_STEPS_CEILING),
        });
    }
    if config.caller_max_steps == 0 {
        return Err(DslError::InvalidMaxSteps {
            value: 0,
            min: 1,
            max: u32::from(config.ceiling),
        });
    }
    if let Some(policy_max) = program.policy.max_steps {
        if policy_max == 0 {
            return Err(DslError::InvalidMaxSteps {
                value: 0,
                min: 1,
                max: u32::from(config.ceiling),
            });
        }
    }

    let ceiling = u32::from(config.ceiling);
    let caller_max = u32::from(config.caller_max_steps);
    let policy_max = program.policy.max_steps.unwrap_or(ceiling);
    let effective_max_steps = policy_max.min(caller_max).min(ceiling) as usize;

    // 防禦性套用等待時間硬上限
    let max_wait_ms = config.max_wait_ms.min(HARD_MAX_WAIT_MS);
    let max_total_wait_ms = config.max_total_wait_ms.min(HARD_MAX_TOTAL_WAIT_MS);

    // 2. 嚴格解析並正規化 policy.allow_origins
    let mut allowed_origins = Vec::with_capacity(program.policy.allow_origins.len());
    for raw_origin in &program.policy.allow_origins {
        let parsed = parse_allowed_origin(raw_origin, program.policy.span)?;
        allowed_origins.push(parsed);
    }

    // 3. 靜態展開並驗證每條語句：repeat 範圍、步數預算、node_id、navigate origin、wait DoS 上限
    let mut steps = Vec::new();
    let mut total_steps: usize = 0;
    let mut total_wait_ms: u64 = 0;

    for stmt in &program.statements {
        match stmt {
            Statement::Use { target, span } => {
                total_steps = total_steps.saturating_add(1);
                if total_steps <= effective_max_steps {
                    steps.push(PlanStep::Use {
                        target: target.clone(),
                        span: *span,
                    });
                }
            }
            Statement::Read { mode, span } => {
                total_steps = total_steps.saturating_add(1);
                if total_steps <= effective_max_steps {
                    steps.push(PlanStep::Read {
                        mode: *mode,
                        span: *span,
                    });
                }
            }
            Statement::Act { action, span } => {
                let verified_cmd = verify_action(action, *span, &allowed_origins)?;
                total_steps = total_steps.saturating_add(1);
                if total_steps <= effective_max_steps {
                    steps.push(PlanStep::Act {
                        command: verified_cmd,
                        span: *span,
                    });
                }
            }
            Statement::Wait { duration_ms, span } => {
                verify_wait_step(*duration_ms, *span, max_wait_ms)?;
                total_wait_ms = total_wait_ms.saturating_add(*duration_ms);
                if total_wait_ms > max_total_wait_ms {
                    return Err(DslError::TotalWaitDurationExceeded {
                        total_wait_ms,
                        max_total_ms: max_total_wait_ms,
                    });
                }
                total_steps = total_steps.saturating_add(1);
                if total_steps <= effective_max_steps {
                    steps.push(PlanStep::Wait {
                        duration_ms: *duration_ms,
                        span: *span,
                    });
                }
            }
            Statement::Repeat(repeat_stmt) => {
                if repeat_stmt.count < MIN_REPEAT_COUNT || repeat_stmt.count > MAX_REPEAT_COUNT {
                    return Err(DslError::RepeatOutOfRange {
                        count: repeat_stmt.count,
                        min: MIN_REPEAT_COUNT,
                        max: MAX_REPEAT_COUNT,
                        line: repeat_stmt.span.line,
                        col: repeat_stmt.span.col,
                    });
                }

                // 先驗證區塊內每條指令的安全不變量，再展開 count 次
                let mut verified_body = Vec::with_capacity(repeat_stmt.body.len());
                for body_stmt in &repeat_stmt.body {
                    match body_stmt {
                        RepeatBodyStmt::Act { action, span } => {
                            let verified_cmd = verify_action(action, *span, &allowed_origins)?;
                            verified_body.push(PlanStep::Act {
                                command: verified_cmd,
                                span: *span,
                            });
                        }
                        RepeatBodyStmt::Wait { duration_ms, span } => {
                            verify_wait_step(*duration_ms, *span, max_wait_ms)?;
                            verified_body.push(PlanStep::Wait {
                                duration_ms: *duration_ms,
                                span: *span,
                            });
                        }
                    }
                }

                for _ in 0..repeat_stmt.count {
                    for step in &verified_body {
                        if let PlanStep::Wait { duration_ms, .. } = step {
                            total_wait_ms = total_wait_ms.saturating_add(*duration_ms);
                            if total_wait_ms > max_total_wait_ms {
                                return Err(DslError::TotalWaitDurationExceeded {
                                    total_wait_ms,
                                    max_total_ms: max_total_wait_ms,
                                });
                            }
                        }
                        total_steps = total_steps.saturating_add(1);
                        if total_steps <= effective_max_steps {
                            steps.push(step.clone());
                        }
                    }
                }
            }
        }
    }

    if total_steps > effective_max_steps {
        return Err(DslError::StepBudgetExceeded {
            total_steps,
            max_steps: effective_max_steps,
        });
    }

    Ok(VerifiedPlan {
        policy: program.policy.clone(),
        allowed_origins,
        effective_max_steps,
        total_wait_ms,
        steps,
    })
}

fn verify_wait_step(duration_ms: u64, span: Span, max_wait_ms: u64) -> Result<(), DslError> {
    if duration_ms > max_wait_ms {
        return Err(DslError::WaitDurationExceeded {
            duration_ms,
            max_ms: max_wait_ms,
            line: span.line,
            col: span.col,
        });
    }
    Ok(())
}

fn verify_action(
    action: &ActCommand,
    span: Span,
    allowed_origins: &[AllowedOrigin],
) -> Result<ActCommand, DslError> {
    match action {
        ActCommand::Click { node_id } => {
            ensure_valid_node_id(*node_id, span)?;
            Ok(action.clone())
        }
        ActCommand::Type { node_id, .. } | ActCommand::Select { node_id, .. } => {
            ensure_valid_node_id(*node_id, span)?;
            Ok(action.clone())
        }
        ActCommand::Scroll { .. } | ActCommand::Press { .. } => Ok(action.clone()),
        ActCommand::Navigate { url } => {
            let normalized_url = verify_navigate_url(url, span, allowed_origins)?;
            Ok(ActCommand::Navigate {
                url: normalized_url,
            })
        }
    }
}

fn ensure_valid_node_id(node_id: u32, span: Span) -> Result<(), DslError> {
    if node_id == 0 {
        return Err(DslError::InvalidNodeId {
            node_id,
            line: span.line,
            col: span.col,
        });
    }
    Ok(())
}

/// 嚴格解析 `policy.allow_origins` 條目，拒絕非 http/https、userinfo、反斜線、路徑、query 或 fragment。
fn parse_allowed_origin(raw: &str, span: Span) -> Result<AllowedOrigin, DslError> {
    let invalid = |reason: &str| DslError::InvalidAllowedOrigin {
        origin: raw.to_owned(),
        reason: reason.to_owned(),
        line: span.line,
        col: span.col,
    };

    if raw.is_empty() || raw.trim() != raw {
        return Err(invalid(
            "origin must be non-empty without leading or trailing whitespace",
        ));
    }
    if raw.bytes().any(|b| b < 0x20 || b == 0x7F) {
        return Err(invalid("origin must not contain control characters"));
    }

    let Some(scheme_end) = raw.find("://") else {
        return Err(invalid("origin must include 'http://' or 'https://'"));
    };
    let after_scheme = &raw[scheme_end + 3..];
    let authority_end = after_scheme
        .find(['/', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..authority_end];
    let remainder = &after_scheme[authority_end..];

    if authority.is_empty() {
        return Err(invalid("origin must contain a host"));
    }
    if authority.contains('@') {
        return Err(invalid("origin must not contain userinfo ('@')"));
    }
    if authority.contains('\\') {
        return Err(invalid("origin must not contain backslashes"));
    }
    if !remainder.is_empty() && remainder != "/" {
        return Err(invalid(
            "origin must only contain scheme, host, and optional port (no path, query, or fragment)",
        ));
    }

    let parsed = Url::parse(raw).map_err(|e| invalid(&e.to_string()))?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(invalid("only 'http' and 'https' schemes are allowed"));
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(invalid("origin must not contain userinfo"));
    }
    if parsed.query().is_some() || parsed.fragment().is_some() || parsed.path() != "/" {
        return Err(invalid("origin must not include path, query, or fragment"));
    }

    let (scheme, host, port) = extract_origin_tuple(&parsed)
        .ok_or_else(|| invalid("origin must resolve to a valid (scheme, host, port) tuple"))?;
    let canonical = format_canonical_origin(&scheme, &host, port);

    Ok(AllowedOrigin {
        scheme,
        host,
        port,
        canonical,
    })
}

/// 嚴格驗證 `navigate` URL：
/// - 拒絕空字串、首尾空白、控制字元、authority 反斜線混淆
/// - 僅允許 `http` / `https`（拒絕 `javascript:`, `file:`, `data:` 等）
/// - 嚴格拒絕任何 userinfo（`@` 憑證注入，如 `https://evil.com@allowed.com`）
/// - 嚴格比對正規化 `(scheme, host, effective_port)` 必須完全吻合 `allow_origins` 之一
fn verify_navigate_url(
    raw: &str,
    span: Span,
    allowed_origins: &[AllowedOrigin],
) -> Result<String, DslError> {
    if raw.is_empty() || raw.trim() != raw {
        return Err(DslError::InvalidNavigateUrl {
            url: raw.to_owned(),
            reason: "URL must be non-empty without leading or trailing whitespace".to_owned(),
            line: span.line,
            col: span.col,
        });
    }
    if raw.bytes().any(|b| b < 0x20 || b == 0x7F) {
        return Err(DslError::InvalidNavigateUrl {
            url: raw.to_owned(),
            reason: "URL must not contain control characters".to_owned(),
            line: span.line,
            col: span.col,
        });
    }

    // 預先檢查第一個 `:` 與 `://` authority 區段：
    // 1. 避免在 `javascript:fetch('https://...')` 中誤抓內層 `://`
    // 2. 若為 http/https，強制要求標準 `http://` 或 `https://` 前綴（防止 `https:evil.com`、`https:@allowed.com`、`https:/\allowed.com` 繞過）
    // 3. 禁止 authority 中出現 `\` 或 `@`（防止反斜線混淆與空/非空 userinfo 注入）
    let mut has_explicit_http_authority = false;
    if let Some(colon_pos) = raw.find(':') {
        let raw_scheme = &raw[..colon_pos];
        let rest = &raw[colon_pos + 1..];
        if let Some(after_scheme) = rest.strip_prefix("//") {
            if !raw_scheme.eq_ignore_ascii_case("http") && !raw_scheme.eq_ignore_ascii_case("https")
            {
                return Err(DslError::DisallowedScheme {
                    scheme: raw_scheme.to_ascii_lowercase(),
                    url: raw.to_owned(),
                    line: span.line,
                    col: span.col,
                });
            }
            has_explicit_http_authority = true;
            let authority_end = after_scheme
                .find(['/', '?', '#'])
                .unwrap_or(after_scheme.len());
            let authority = &after_scheme[..authority_end];
            if authority.contains('\\') {
                return Err(DslError::InvalidNavigateUrl {
                    url: raw.to_owned(),
                    reason: "authority must not contain backslashes".to_owned(),
                    line: span.line,
                    col: span.col,
                });
            }
            if authority.contains('@') {
                return Err(DslError::UserInfoForbidden {
                    url: raw.to_owned(),
                    line: span.line,
                    col: span.col,
                });
            }
        }
    }

    let parsed = Url::parse(raw).map_err(|e| DslError::InvalidNavigateUrl {
        url: raw.to_owned(),
        reason: e.to_string(),
        line: span.line,
        col: span.col,
    })?;

    if !matches!(parsed.scheme(), "http" | "https") {
        return Err(DslError::DisallowedScheme {
            scheme: parsed.scheme().to_owned(),
            url: raw.to_owned(),
            line: span.line,
            col: span.col,
        });
    }

    if !has_explicit_http_authority {
        return Err(DslError::InvalidNavigateUrl {
            url: raw.to_owned(),
            reason: "http/https URL must use explicit '://' authority separator".to_owned(),
            line: span.line,
            col: span.col,
        });
    }

    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(DslError::UserInfoForbidden {
            url: raw.to_owned(),
            line: span.line,
            col: span.col,
        });
    }

    let (scheme, host, port) =
        extract_origin_tuple(&parsed).ok_or_else(|| DslError::InvalidNavigateUrl {
            url: raw.to_owned(),
            reason: "URL does not have a valid host and port".to_owned(),
            line: span.line,
            col: span.col,
        })?;

    let is_allowed = allowed_origins
        .iter()
        .any(|allowed| allowed.matches_tuple(&scheme, &host, port));

    if !is_allowed {
        return Err(DslError::NavigateOriginNotAllowed {
            url: raw.to_owned(),
            actual_origin: format_canonical_origin(&scheme, &host, port),
            line: span.line,
            col: span.col,
        });
    }

    Ok(parsed.as_str().to_owned())
}

fn extract_origin_tuple(url: &Url) -> Option<(String, String, u16)> {
    match url.origin() {
        Origin::Tuple(scheme, host, port) => {
            let host_str = match host {
                Host::Domain(d) => d,
                Host::Ipv4(ip) => ip.to_string(),
                Host::Ipv6(ip) => format!("[{ip}]"),
            };
            Some((scheme, host_str, port))
        }
        Origin::Opaque(_) => None,
    }
}

fn format_canonical_origin(scheme: &str, host: &str, port: u16) -> String {
    let is_default_port = (scheme == "http" && port == 80) || (scheme == "https" && port == 443);
    if is_default_port {
        format!("{scheme}://{host}")
    } else {
        format!("{scheme}://{host}:{port}")
    }
}
