/// Evaluates simple arithmetic expressions (`+`, `-`, `*`, `/`, `%`, `^`, parentheses).
/// Returns `None` if the input is just a plain number or not a valid math expression.
pub fn eval_math(input: &str) -> Option<String> {
    let trimmed = input.trim();
    if trimmed.is_empty()
        || !trimmed
            .bytes()
            .any(|b| matches!(b, b'+' | b'-' | b'*' | b'/' | b'%' | b'^'))
    {
        return None;
    }

    let tokens = tokenize(trimmed)?;
    let mut pos = 0;
    let value = parse_expr(&tokens, &mut pos)?;
    if pos != tokens.len() || !value.is_finite() {
        return None;
    }
    if (value - value.round()).abs() < 1e-10 && value.abs() < 1e15 {
        Some(format!("{}", value.round() as i64))
    } else {
        let formatted = format!("{value:.6}");
        Some(formatted.trim_end_matches('0').trim_end_matches('.').to_string())
    }
}

#[derive(Debug, Clone, Copy)]
enum Tok {
    Num(f64),
    Op(char),
    LParen,
    RParen,
}

fn tokenize(s: &str) -> Option<Vec<Tok>> {
    let bytes = s.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if b.is_ascii_digit() || b == b'.' {
            let start = i;
            let mut dots = 0;
            while i < bytes.len() && (bytes[i].is_ascii_digit() || bytes[i] == b'.') {
                if bytes[i] == b'.' {
                    dots += 1;
                    if dots > 1 {
                        return None;
                    }
                }
                i += 1;
            }
            let num: f64 = s[start..i].parse().ok()?;
            out.push(Tok::Num(num));
            continue;
        }
        match b {
            b'+' | b'-' | b'*' | b'/' | b'%' | b'^' => {
                out.push(Tok::Op(b as char));
                i += 1;
            }
            b'(' => {
                out.push(Tok::LParen);
                i += 1;
            }
            b')' => {
                out.push(Tok::RParen);
                i += 1;
            }
            _ => return None,
        }
    }
    Some(out)
}

fn parse_expr(toks: &[Tok], pos: &mut usize) -> Option<f64> {
    let mut lhs = parse_term(toks, pos)?;
    while let Some(Tok::Op(op @ ('+' | '-'))) = toks.get(*pos) {
        *pos += 1;
        let rhs = parse_term(toks, pos)?;
        lhs = if *op == '+' { lhs + rhs } else { lhs - rhs };
    }
    Some(lhs)
}

fn parse_term(toks: &[Tok], pos: &mut usize) -> Option<f64> {
    let mut lhs = parse_power(toks, pos)?;
    while let Some(Tok::Op(op @ ('*' | '/' | '%'))) = toks.get(*pos) {
        *pos += 1;
        let rhs = parse_power(toks, pos)?;
        lhs = match op {
            '*' => lhs * rhs,
            '/' => {
                if rhs == 0.0 {
                    return None;
                }
                lhs / rhs
            }
            '%' => {
                if rhs == 0.0 {
                    return None;
                }
                lhs % rhs
            }
            _ => unreachable!(),
        };
    }
    Some(lhs)
}

fn parse_power(toks: &[Tok], pos: &mut usize) -> Option<f64> {
    let base = parse_unary(toks, pos)?;
    if let Some(Tok::Op('^')) = toks.get(*pos) {
        *pos += 1;
        let exp = parse_power(toks, pos)?;
        Some(base.powf(exp))
    } else {
        Some(base)
    }
}

fn parse_unary(toks: &[Tok], pos: &mut usize) -> Option<f64> {
    match toks.get(*pos) {
        Some(Tok::Op('+')) => {
            *pos += 1;
            parse_unary(toks, pos)
        }
        Some(Tok::Op('-')) => {
            *pos += 1;
            Some(-parse_unary(toks, pos)?)
        }
        _ => parse_primary(toks, pos),
    }
}

fn parse_primary(toks: &[Tok], pos: &mut usize) -> Option<f64> {
    match toks.get(*pos) {
        Some(Tok::Num(n)) => {
            *pos += 1;
            Some(*n)
        }
        Some(Tok::LParen) => {
            *pos += 1;
            let val = parse_expr(toks, pos)?;
            if matches!(toks.get(*pos), Some(Tok::RParen)) {
                *pos += 1;
                Some(val)
            } else {
                None
            }
        }
        _ => None,
    }
}
