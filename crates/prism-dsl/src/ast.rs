use serde::{Deserialize, Serialize};

use crate::error::Span;

/// 解析後的完整 DSL 程式 AST：`program = policy_block , { statement } ;`
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Program {
    pub policy: PolicyBlock,
    pub statements: Vec<Statement>,
}

/// 策略宣告區塊：`policy { allow_origins: [...]; [max_steps: N;] }`
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PolicyBlock {
    pub allow_origins: Vec<String>,
    pub max_steps: Option<u32>,
    pub span: Span,
}

/// 頂層語句。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Statement {
    Use { target: TargetRef, span: Span },
    Read { mode: ReadMode, span: Span },
    Act { action: ActCommand, span: Span },
    Wait { duration_ms: u64, span: Span },
    Repeat(RepeatStmt),
}

/// 目標分頁參照：`"@active_tab" | "@sidepanel" | string_literal`
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum TargetRef {
    ActiveTab,
    SidePanel,
    TabId(String),
}

/// 頁面讀取模式：`"reader" | "axtree"`
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ReadMode {
    Reader,
    AxTree,
}

/// 捲動方向：`"up" | "down"`
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ScrollDirection {
    Up,
    Down,
}

/// 原子瀏覽器操作指令。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ActCommand {
    Click {
        node_id: u32,
    },
    Type {
        node_id: u32,
        text: String,
    },
    Select {
        node_id: u32,
        value: String,
    },
    Scroll {
        direction: ScrollDirection,
        amount: u32,
    },
    Press {
        key: String,
    },
    Navigate {
        url: String,
    },
}

/// 有界重複區塊：`repeat <integer> { { act_stmt | wait_stmt } }`
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RepeatStmt {
    pub count: u32,
    pub body: Vec<RepeatBodyStmt>,
    pub span: Span,
}

/// `repeat` 區塊內唯一允許的語句種類（型別層面禁止巢狀 `repeat`、`use`、`read`）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum RepeatBodyStmt {
    Act { action: ActCommand, span: Span },
    Wait { duration_ms: u64, span: Span },
}
