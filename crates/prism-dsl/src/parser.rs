use crate::ast::{
    ActCommand, PolicyBlock, Program, ReadMode, RepeatBodyStmt, RepeatStmt, ScrollDirection,
    Statement, TargetRef,
};
use crate::error::{DslError, Span};
use crate::lexer::{Lexer, Token, TokenKind};

/// 依據 `contracts/dsl/browser_action_dsl.ebnf` 嚴格解析 DSL 原始碼為 AST。
pub fn parse_dsl(source: &str) -> Result<Program, DslError> {
    let tokens = Lexer::tokenize(source)?;
    let mut parser = Parser { tokens, pos: 0 };
    parser.parse_program()
}

struct Parser {
    tokens: Vec<Token>,
    pos: usize,
}

impl Parser {
    fn peek(&self) -> &Token {
        &self.tokens[self.pos]
    }

    fn bump(&mut self) -> Token {
        let tok = self.tokens[self.pos].clone();
        if self.pos + 1 < self.tokens.len() {
            self.pos += 1;
        }
        tok
    }

    fn expect(&mut self, expected: TokenKind) -> Result<Span, DslError> {
        let tok = self.peek().clone();
        if tok.kind == expected {
            self.bump();
            Ok(tok.span)
        } else {
            Err(self.unexpected_or_forbidden(&tok, &expected.describe()))
        }
    }

    fn unexpected_or_forbidden(&self, tok: &Token, expected: &str) -> DslError {
        if let TokenKind::ForbiddenLoop(kw) = &tok.kind {
            return DslError::UnboundedLoopForbidden {
                keyword: kw.clone(),
                line: tok.span.line,
                col: tok.span.col,
            };
        }
        DslError::UnexpectedToken {
            expected: expected.to_owned(),
            found: tok.kind.describe(),
            line: tok.span.line,
            col: tok.span.col,
        }
    }

    fn expect_string(&mut self) -> Result<(String, Span), DslError> {
        let tok = self.peek().clone();
        match tok.kind {
            TokenKind::StringLit(value) => {
                self.bump();
                Ok((value, tok.span))
            }
            _ => Err(self.unexpected_or_forbidden(&tok, "string literal")),
        }
    }

    fn expect_node_id(&mut self) -> Result<(u32, Span), DslError> {
        let tok = self.peek().clone();
        match tok.kind {
            TokenKind::NodeId(id) => {
                self.bump();
                Ok((id, tok.span))
            }
            _ => Err(self.unexpected_or_forbidden(&tok, "node id ('#<integer>')")),
        }
    }

    fn expect_u32(&mut self) -> Result<(u32, Span), DslError> {
        let tok = self.peek().clone();
        match tok.kind {
            TokenKind::Integer(n) => {
                self.bump();
                let val = u32::try_from(n).map_err(|_| DslError::IntegerOverflow {
                    raw: n.to_string(),
                    line: tok.span.line,
                    col: tok.span.col,
                })?;
                Ok((val, tok.span))
            }
            _ => Err(self.unexpected_or_forbidden(&tok, "non-negative integer")),
        }
    }

    fn expect_u64(&mut self) -> Result<(u64, Span), DslError> {
        let tok = self.peek().clone();
        match tok.kind {
            TokenKind::Integer(n) => {
                self.bump();
                Ok((n, tok.span))
            }
            _ => Err(self.unexpected_or_forbidden(&tok, "non-negative integer")),
        }
    }

    /// `program = policy_block , { statement } ;`
    fn parse_program(&mut self) -> Result<Program, DslError> {
        let policy = self.parse_policy_block()?;
        let mut statements = Vec::new();

        while self.peek().kind != TokenKind::Eof {
            statements.push(self.parse_statement()?);
        }

        Ok(Program { policy, statements })
    }

    /// `policy_block = "policy" , "{" , "allow_origins" , ":" , string_list , ";" , [ "max_steps" , ":" , integer , ";" ] , "}" ;`
    fn parse_policy_block(&mut self) -> Result<PolicyBlock, DslError> {
        let span = self.expect(TokenKind::Policy)?;
        self.expect(TokenKind::LBrace)?;

        self.expect(TokenKind::AllowOrigins)?;
        self.expect(TokenKind::Colon)?;
        let allow_origins = self.parse_string_list()?;
        self.expect(TokenKind::Semicolon)?;

        let max_steps = if self.peek().kind == TokenKind::MaxSteps {
            self.bump();
            self.expect(TokenKind::Colon)?;
            let (steps, _) = self.expect_u32()?;
            self.expect(TokenKind::Semicolon)?;
            Some(steps)
        } else {
            None
        };

        self.expect(TokenKind::RBrace)?;

        Ok(PolicyBlock {
            allow_origins,
            max_steps,
            span,
        })
    }

    /// `string_list = "[" , [ string_literal , { "," , string_literal } ] , "]" ;`
    fn parse_string_list(&mut self) -> Result<Vec<String>, DslError> {
        self.expect(TokenKind::LBracket)?;
        let mut items = Vec::new();

        if self.peek().kind != TokenKind::RBracket {
            let (first, _) = self.expect_string()?;
            items.push(first);

            while self.peek().kind == TokenKind::Comma {
                self.bump();
                let (item, _) = self.expect_string()?;
                items.push(item);
            }
        }

        self.expect(TokenKind::RBracket)?;
        Ok(items)
    }

    /// `statement = target_stmt | read_stmt | act_stmt | wait_stmt | repeat_stmt ;`
    fn parse_statement(&mut self) -> Result<Statement, DslError> {
        let tok = self.peek().clone();
        match tok.kind {
            TokenKind::Use => self.parse_target_stmt(),
            TokenKind::Read => self.parse_read_stmt(),
            TokenKind::Click
            | TokenKind::Type
            | TokenKind::Select
            | TokenKind::Scroll
            | TokenKind::Press
            | TokenKind::Navigate => {
                let (action, span) = self.parse_act_stmt()?;
                Ok(Statement::Act { action, span })
            }
            TokenKind::Wait => {
                let (duration_ms, span) = self.parse_wait_stmt()?;
                Ok(Statement::Wait { duration_ms, span })
            }
            TokenKind::Repeat => Ok(Statement::Repeat(self.parse_repeat_stmt()?)),
            TokenKind::ForbiddenLoop(kw) => Err(DslError::UnboundedLoopForbidden {
                keyword: kw,
                line: tok.span.line,
                col: tok.span.col,
            }),
            _ => Err(DslError::UnexpectedToken {
                expected: "statement ('use', 'read', action, 'wait', or 'repeat')".to_owned(),
                found: tok.kind.describe(),
                line: tok.span.line,
                col: tok.span.col,
            }),
        }
    }

    /// `target_stmt = "use" , ( "@active_tab" | "@sidepanel" | string_literal ) , ";" ;`
    fn parse_target_stmt(&mut self) -> Result<Statement, DslError> {
        let span = self.expect(TokenKind::Use)?;
        let tok = self.peek().clone();
        let target = match tok.kind {
            TokenKind::ActiveTab => {
                self.bump();
                TargetRef::ActiveTab
            }
            TokenKind::SidePanel => {
                self.bump();
                TargetRef::SidePanel
            }
            TokenKind::StringLit(tab_id) => {
                self.bump();
                TargetRef::TabId(tab_id)
            }
            _ => {
                return Err(self.unexpected_or_forbidden(
                    &tok,
                    "'@active_tab', '@sidepanel', or tab id string literal",
                ));
            }
        };
        self.expect(TokenKind::Semicolon)?;
        Ok(Statement::Use { target, span })
    }

    /// `read_stmt = "read" , ( "reader" | "axtree" ) , ";" ;`
    fn parse_read_stmt(&mut self) -> Result<Statement, DslError> {
        let span = self.expect(TokenKind::Read)?;
        let tok = self.peek().clone();
        let mode = match tok.kind {
            TokenKind::Reader => {
                self.bump();
                ReadMode::Reader
            }
            TokenKind::AxTree => {
                self.bump();
                ReadMode::AxTree
            }
            _ => return Err(self.unexpected_or_forbidden(&tok, "'reader' or 'axtree'")),
        };
        self.expect(TokenKind::Semicolon)?;
        Ok(Statement::Read { mode, span })
    }

    /// `act_stmt`
    fn parse_act_stmt(&mut self) -> Result<(ActCommand, Span), DslError> {
        let tok = self.bump();
        let span = tok.span;

        let cmd = match tok.kind {
            TokenKind::Click => {
                let (node_id, _) = self.expect_node_id()?;
                self.expect(TokenKind::Semicolon)?;
                ActCommand::Click { node_id }
            }
            TokenKind::Type => {
                let (node_id, _) = self.expect_node_id()?;
                let (text, _) = self.expect_string()?;
                self.expect(TokenKind::Semicolon)?;
                ActCommand::Type { node_id, text }
            }
            TokenKind::Select => {
                let (node_id, _) = self.expect_node_id()?;
                let (value, _) = self.expect_string()?;
                self.expect(TokenKind::Semicolon)?;
                ActCommand::Select { node_id, value }
            }
            TokenKind::Scroll => {
                let dir_tok = self.peek().clone();
                let direction = match dir_tok.kind {
                    TokenKind::Up => {
                        self.bump();
                        ScrollDirection::Up
                    }
                    TokenKind::Down => {
                        self.bump();
                        ScrollDirection::Down
                    }
                    _ => return Err(self.unexpected_or_forbidden(&dir_tok, "'up' or 'down'")),
                };
                let (amount, _) = self.expect_u32()?;
                self.expect(TokenKind::Semicolon)?;
                ActCommand::Scroll { direction, amount }
            }
            TokenKind::Press => {
                let (key, _) = self.expect_string()?;
                self.expect(TokenKind::Semicolon)?;
                ActCommand::Press { key }
            }
            TokenKind::Navigate => {
                let (url, _) = self.expect_string()?;
                self.expect(TokenKind::Semicolon)?;
                ActCommand::Navigate { url }
            }
            other => {
                return Err(DslError::UnexpectedToken {
                    expected: "action keyword".to_owned(),
                    found: other.describe(),
                    line: span.line,
                    col: span.col,
                });
            }
        };

        Ok((cmd, span))
    }

    /// `wait_stmt = "wait" , integer , "ms" , ";" ;`
    fn parse_wait_stmt(&mut self) -> Result<(u64, Span), DslError> {
        let span = self.expect(TokenKind::Wait)?;
        let (duration_ms, _) = self.expect_u64()?;
        self.expect(TokenKind::Ms)?;
        self.expect(TokenKind::Semicolon)?;
        Ok((duration_ms, span))
    }

    /// `repeat_stmt = "repeat" , integer , "{" , { act_stmt | wait_stmt } , "}" ;`
    fn parse_repeat_stmt(&mut self) -> Result<RepeatStmt, DslError> {
        let span = self.expect(TokenKind::Repeat)?;
        let (count, _) = self.expect_u32()?;
        self.expect(TokenKind::LBrace)?;

        let mut body = Vec::new();
        while self.peek().kind != TokenKind::RBrace {
            let tok = self.peek().clone();
            match tok.kind {
                TokenKind::Click
                | TokenKind::Type
                | TokenKind::Select
                | TokenKind::Scroll
                | TokenKind::Press
                | TokenKind::Navigate => {
                    let (action, stmt_span) = self.parse_act_stmt()?;
                    body.push(RepeatBodyStmt::Act {
                        action,
                        span: stmt_span,
                    });
                }
                TokenKind::Wait => {
                    let (duration_ms, stmt_span) = self.parse_wait_stmt()?;
                    body.push(RepeatBodyStmt::Wait {
                        duration_ms,
                        span: stmt_span,
                    });
                }
                TokenKind::Repeat => {
                    return Err(DslError::NestedRepeatForbidden {
                        line: tok.span.line,
                        col: tok.span.col,
                    });
                }
                TokenKind::ForbiddenLoop(kw) => {
                    return Err(DslError::UnboundedLoopForbidden {
                        keyword: kw,
                        line: tok.span.line,
                        col: tok.span.col,
                    });
                }
                TokenKind::Use | TokenKind::Read => {
                    return Err(DslError::InvalidRepeatStatement {
                        found: tok.kind.describe(),
                        line: tok.span.line,
                        col: tok.span.col,
                    });
                }
                _ => {
                    return Err(DslError::UnexpectedToken {
                        expected: "action, 'wait', or '}'".to_owned(),
                        found: tok.kind.describe(),
                        line: tok.span.line,
                        col: tok.span.col,
                    });
                }
            }
        }

        self.expect(TokenKind::RBrace)?;
        Ok(RepeatStmt { count, body, span })
    }
}
