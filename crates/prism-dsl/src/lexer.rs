use crate::error::{DslError, Span};

/// 原始碼大小硬上限（64 KiB），防止過大惡意輸入耗盡解析記憶體。
pub const MAX_SOURCE_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TokenKind {
    // Keywords
    Policy,
    AllowOrigins,
    MaxSteps,
    Use,
    Read,
    Reader,
    AxTree,
    Click,
    Type,
    Select,
    Scroll,
    Up,
    Down,
    Press,
    Navigate,
    Wait,
    Ms,
    Repeat,

    // Forbidden unbounded loop keywords (explicitly classified for precise error reporting)
    ForbiddenLoop(String),

    // Target aliases
    ActiveTab,
    SidePanel,

    // Literals
    NodeId(u32),
    Integer(u64),
    StringLit(String),

    // Punctuation
    LBrace,
    RBrace,
    LBracket,
    RBracket,
    Colon,
    Semicolon,
    Comma,

    // Unrecognized identifier
    Ident(String),

    Eof,
}

impl TokenKind {
    pub(crate) fn describe(&self) -> String {
        match self {
            Self::Policy => "'policy'".to_owned(),
            Self::AllowOrigins => "'allow_origins'".to_owned(),
            Self::MaxSteps => "'max_steps'".to_owned(),
            Self::Use => "'use'".to_owned(),
            Self::Read => "'read'".to_owned(),
            Self::Reader => "'reader'".to_owned(),
            Self::AxTree => "'axtree'".to_owned(),
            Self::Click => "'click'".to_owned(),
            Self::Type => "'type'".to_owned(),
            Self::Select => "'select'".to_owned(),
            Self::Scroll => "'scroll'".to_owned(),
            Self::Up => "'up'".to_owned(),
            Self::Down => "'down'".to_owned(),
            Self::Press => "'press'".to_owned(),
            Self::Navigate => "'navigate'".to_owned(),
            Self::Wait => "'wait'".to_owned(),
            Self::Ms => "'ms'".to_owned(),
            Self::Repeat => "'repeat'".to_owned(),
            Self::ForbiddenLoop(kw) => format!("'{kw}'"),
            Self::ActiveTab => "'@active_tab'".to_owned(),
            Self::SidePanel => "'@sidepanel'".to_owned(),
            Self::NodeId(id) => format!("#{id}"),
            Self::Integer(n) => format!("integer '{n}'"),
            Self::StringLit(_) => "string literal".to_owned(),
            Self::LBrace => "'{'".to_owned(),
            Self::RBrace => "'}'".to_owned(),
            Self::LBracket => "'['".to_owned(),
            Self::RBracket => "']'".to_owned(),
            Self::Colon => "':'".to_owned(),
            Self::Semicolon => "';'".to_owned(),
            Self::Comma => "','".to_owned(),
            Self::Ident(ident) => format!("identifier '{ident}'"),
            Self::Eof => "end of file".to_owned(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Token {
    pub(crate) kind: TokenKind,
    pub(crate) span: Span,
}

pub(crate) struct Lexer<'a> {
    chars: std::iter::Peekable<std::str::Chars<'a>>,
    line: usize,
    col: usize,
}

impl<'a> Lexer<'a> {
    pub(crate) fn tokenize(source: &'a str) -> Result<Vec<Token>, DslError> {
        if source.len() > MAX_SOURCE_BYTES {
            return Err(DslError::SourceTooLarge {
                size: source.len(),
                max: MAX_SOURCE_BYTES,
            });
        }

        let mut lexer = Self {
            chars: source.chars().peekable(),
            line: 1,
            col: 1,
        };
        let mut tokens = Vec::new();

        loop {
            lexer.skip_whitespace_and_comments()?;
            let span = Span::new(lexer.line, lexer.col);

            let Some(&ch) = lexer.chars.peek() else {
                tokens.push(Token {
                    kind: TokenKind::Eof,
                    span,
                });
                break;
            };

            let kind = match ch {
                '{' => {
                    lexer.bump();
                    TokenKind::LBrace
                }
                '}' => {
                    lexer.bump();
                    TokenKind::RBrace
                }
                '[' => {
                    lexer.bump();
                    TokenKind::LBracket
                }
                ']' => {
                    lexer.bump();
                    TokenKind::RBracket
                }
                ':' => {
                    lexer.bump();
                    TokenKind::Colon
                }
                ';' => {
                    lexer.bump();
                    TokenKind::Semicolon
                }
                ',' => {
                    lexer.bump();
                    TokenKind::Comma
                }
                '"' => lexer.lex_string(span)?,
                '#' => lexer.lex_node_id(span)?,
                '@' => lexer.lex_target_alias(span)?,
                c if c.is_ascii_digit() => lexer.lex_integer(span)?,
                c if is_ident_start(c) => lexer.lex_ident(),
                other => {
                    return Err(DslError::UnexpectedChar {
                        ch: other,
                        line: span.line,
                        col: span.col,
                    });
                }
            };

            tokens.push(Token { kind, span });
        }

        Ok(tokens)
    }

    fn bump(&mut self) -> Option<char> {
        let ch = self.chars.next()?;
        if ch == '\n' {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        Some(ch)
    }

    fn skip_whitespace_and_comments(&mut self) -> Result<(), DslError> {
        loop {
            while let Some(&ch) = self.chars.peek() {
                if ch.is_whitespace() {
                    self.bump();
                } else {
                    break;
                }
            }

            let Some(&ch) = self.chars.peek() else {
                return Ok(());
            };

            if ch == '/' {
                let start = Span::new(self.line, self.col);
                let mut lookahead = self.chars.clone();
                lookahead.next();
                if lookahead.peek() == Some(&'/') {
                    // Single-line `//` comment
                    self.bump();
                    self.bump();
                    while let Some(&c) = self.chars.peek() {
                        if c == '\n' {
                            break;
                        }
                        self.bump();
                    }
                    continue;
                }
                return Err(DslError::UnexpectedChar {
                    ch: '/',
                    line: start.line,
                    col: start.col,
                });
            }

            if ch == '(' {
                let start = Span::new(self.line, self.col);
                let mut lookahead = self.chars.clone();
                lookahead.next();
                if lookahead.peek() == Some(&'*') {
                    // EBNF block comment `(* ... *)` with nesting support
                    self.bump();
                    self.bump();
                    self.skip_block_comment(start)?;
                    continue;
                }
                return Err(DslError::UnexpectedChar {
                    ch: '(',
                    line: start.line,
                    col: start.col,
                });
            }

            return Ok(());
        }
    }

    fn skip_block_comment(&mut self, start: Span) -> Result<(), DslError> {
        let mut depth: usize = 1;

        while depth > 0 {
            let Some(ch) = self.bump() else {
                return Err(DslError::UnterminatedComment {
                    line: start.line,
                    col: start.col,
                });
            };

            if ch == '(' && self.chars.peek() == Some(&'*') {
                self.bump();
                depth += 1;
            } else if ch == '*' && self.chars.peek() == Some(&')') {
                self.bump();
                depth -= 1;
            }
        }

        Ok(())
    }

    fn lex_string(&mut self, start: Span) -> Result<TokenKind, DslError> {
        // Consume opening '"'
        self.bump();
        let mut out = String::new();

        loop {
            let cur = Span::new(self.line, self.col);
            let Some(ch) = self.bump() else {
                return Err(DslError::UnterminatedString {
                    line: start.line,
                    col: start.col,
                });
            };

            match ch {
                '"' => return Ok(TokenKind::StringLit(out)),
                '\n' | '\r' => {
                    return Err(DslError::UnescapedNewlineInString {
                        line: cur.line,
                        col: cur.col,
                    });
                }
                '\\' => {
                    let esc_span = Span::new(self.line, self.col);
                    let Some(escaped) = self.bump() else {
                        return Err(DslError::UnterminatedString {
                            line: start.line,
                            col: start.col,
                        });
                    };
                    match escaped {
                        '"' => out.push('"'),
                        '\\' => out.push('\\'),
                        'n' => out.push('\n'),
                        'r' => out.push('\r'),
                        't' => out.push('\t'),
                        '\n' | '\r' => {
                            return Err(DslError::UnescapedNewlineInString {
                                line: esc_span.line,
                                col: esc_span.col,
                            });
                        }
                        other => {
                            return Err(DslError::InvalidEscapeSequence {
                                escape: other,
                                line: esc_span.line,
                                col: esc_span.col,
                            });
                        }
                    }
                }
                other => out.push(other),
            }
        }
    }

    fn lex_node_id(&mut self, start: Span) -> Result<TokenKind, DslError> {
        // Consume '#'
        self.bump();
        let mut digits = String::new();
        while let Some(&c) = self.chars.peek() {
            if c.is_ascii_digit() {
                digits.push(c);
                self.bump();
            } else {
                break;
            }
        }

        if digits.is_empty() {
            return Err(DslError::InvalidNodeIdSyntax {
                line: start.line,
                col: start.col,
            });
        }

        let id = digits
            .parse::<u32>()
            .map_err(|_| DslError::IntegerOverflow {
                raw: format!("#{digits}"),
                line: start.line,
                col: start.col,
            })?;

        Ok(TokenKind::NodeId(id))
    }

    fn lex_target_alias(&mut self, start: Span) -> Result<TokenKind, DslError> {
        // Consume '@'
        self.bump();
        let mut alias = String::new();
        while let Some(&c) = self.chars.peek() {
            if c.is_ascii_alphanumeric() || c == '_' {
                alias.push(c);
                self.bump();
            } else {
                break;
            }
        }

        match alias.as_str() {
            "active_tab" => Ok(TokenKind::ActiveTab),
            "sidepanel" => Ok(TokenKind::SidePanel),
            _ => Err(DslError::InvalidTargetAlias {
                alias,
                line: start.line,
                col: start.col,
            }),
        }
    }

    fn lex_integer(&mut self, start: Span) -> Result<TokenKind, DslError> {
        let mut digits = String::new();
        while let Some(&c) = self.chars.peek() {
            if c.is_ascii_digit() {
                digits.push(c);
                self.bump();
            } else {
                break;
            }
        }

        let value = digits
            .parse::<u64>()
            .map_err(|_| DslError::IntegerOverflow {
                raw: digits,
                line: start.line,
                col: start.col,
            })?;

        Ok(TokenKind::Integer(value))
    }

    fn lex_ident(&mut self) -> TokenKind {
        let mut ident = String::new();
        while let Some(&c) = self.chars.peek() {
            if is_ident_continue(c) {
                ident.push(c);
                self.bump();
            } else {
                break;
            }
        }

        match ident.as_str() {
            "policy" => TokenKind::Policy,
            "allow_origins" => TokenKind::AllowOrigins,
            "max_steps" => TokenKind::MaxSteps,
            "use" => TokenKind::Use,
            "read" => TokenKind::Read,
            "reader" => TokenKind::Reader,
            "axtree" => TokenKind::AxTree,
            "click" => TokenKind::Click,
            "type" => TokenKind::Type,
            "select" => TokenKind::Select,
            "scroll" => TokenKind::Scroll,
            "up" => TokenKind::Up,
            "down" => TokenKind::Down,
            "press" => TokenKind::Press,
            "navigate" => TokenKind::Navigate,
            "wait" => TokenKind::Wait,
            "ms" => TokenKind::Ms,
            "repeat" => TokenKind::Repeat,
            "while" | "loop" | "for" => TokenKind::ForbiddenLoop(ident),
            _ => TokenKind::Ident(ident),
        }
    }
}

fn is_ident_start(ch: char) -> bool {
    ch.is_ascii_alphabetic() || ch == '_'
}

fn is_ident_continue(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || ch == '_'
}
