use std::collections::{BTreeSet, HashMap};

/// Most option ids one answer carries. The server refuses more
pub const MAX_OPTION_IDS: usize = 20;

const MAX_OPTION_ID_CHARS: usize = 128;
const ANSWER_LINK: &str = "coproduct-action:answer";

/// Whether `value` can travel as an option id: 1 to 128 characters from
/// `A-Z a-z 0-9 _ . : -`. A space is not allowed, so a sentence never passes
pub fn is_option_id(value: &str) -> bool {
    (1..=MAX_OPTION_ID_CHARS).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

/// The choice options a screen's HTML authors, by question key: the `value` of
/// each radio and checkbox `input`, the `value` of each `option` inside a named
/// `select`, and each parameter of a `coproduct-action:answer` link. A text
/// field, a textarea and a native request result are not choices, so a key
/// only they write is absent
pub fn choice_options(screen_html: &str) -> HashMap<String, BTreeSet<String>> {
    let mut options: HashMap<String, BTreeSet<String>> = HashMap::new();
    let mut select_name: Option<String> = None;
    for tag in tags(screen_html) {
        match tag.name.as_str() {
            "input" => {
                let kind = tag.attr("type").unwrap_or_default().to_ascii_lowercase();
                if (kind == "radio" || kind == "checkbox")
                    && let (Some(name), Some(value)) = (tag.attr("name"), tag.attr("value"))
                {
                    options.entry(name).or_default().insert(value);
                }
            }
            "select" => select_name = tag.attr("name"),
            "/select" => select_name = None,
            "option" => {
                if let (Some(name), Some(value)) = (select_name.clone(), tag.attr("value")) {
                    options.entry(name).or_default().insert(value);
                }
            }
            "a" => {
                if let Some(href) = tag.attr("href")
                    && let Some(rest) = href.strip_prefix(ANSWER_LINK)
                {
                    let query = rest.strip_prefix('?').unwrap_or_default();
                    for (key, value) in form_urlencoded::parse(query.as_bytes()) {
                        options
                            .entry(key.into_owned())
                            .or_default()
                            .insert(value.into_owned());
                    }
                }
            }
            _ => {}
        }
    }
    options
}

struct Tag {
    /// Lowercase. An end tag starts with `/`
    name: String,
    /// Lowercase names, entity-decoded values
    attrs: Vec<(String, String)>,
}

impl Tag {
    fn attr(&self, name: &str) -> Option<String> {
        self.attrs
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.clone())
    }
}

/// Start and end tags in document order. Comments and the text between tags
/// are skipped. This is a tag scanner, not an HTML parser: it reads authored
/// markup well enough to find choice inputs, and a tag it cannot read is skipped
fn tags(html: &str) -> Vec<Tag> {
    let mut found = Vec::new();
    let mut rest = html;
    while let Some(open) = rest.find('<') {
        rest = &rest[open + 1..];
        if let Some(after) = rest.strip_prefix("!--") {
            rest = after.find("-->").map_or("", |end| &after[end + 3..]);
            continue;
        }
        let (body, next) = split_tag(rest);
        rest = next;
        if let Some(tag) = parse_tag(body) {
            found.push(tag);
        }
    }
    found
}

/// Split at the first `>` outside a quoted attribute value
fn split_tag(s: &str) -> (&str, &str) {
    let mut quote: Option<char> = None;
    for (i, c) in s.char_indices() {
        match quote {
            Some(q) if c == q => quote = None,
            Some(_) => {}
            None if c == '"' || c == '\'' => quote = Some(c),
            None if c == '>' => return (&s[..i], &s[i + 1..]),
            None => {}
        }
    }
    (s, "")
}

fn parse_tag(body: &str) -> Option<Tag> {
    let body = body.trim_end().trim_end_matches('/');
    let (closing, body) = match body.strip_prefix('/') {
        Some(rest) => (true, rest),
        None => (false, body),
    };
    let name_end = body
        .find(|c: char| c.is_whitespace() || c == '/')
        .unwrap_or(body.len());
    let name = body[..name_end].to_ascii_lowercase();
    if name.is_empty() || !name.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
        return None;
    }
    let mut attrs = Vec::new();
    let mut rest = &body[name_end..];
    loop {
        rest = rest.trim_start_matches(|c: char| c.is_whitespace() || c == '/');
        if rest.is_empty() {
            break;
        }
        let key_end = rest
            .find(|c: char| c.is_whitespace() || c == '=' || c == '/')
            .unwrap_or(rest.len());
        let key = rest[..key_end].to_ascii_lowercase();
        rest = rest[key_end..].trim_start();
        let mut value = String::new();
        if let Some(after) = rest.strip_prefix('=') {
            let after = after.trim_start();
            match after.chars().next() {
                Some(q) if q == '"' || q == '\'' => {
                    let inner = &after[1..];
                    let end = inner.find(q).unwrap_or(inner.len());
                    value = inner[..end].to_string();
                    rest = inner.get(end + 1..).unwrap_or_default();
                }
                _ => {
                    let end = after.find(char::is_whitespace).unwrap_or(after.len());
                    value = after[..end].to_string();
                    rest = &after[end..];
                }
            }
        }
        if !key.is_empty() {
            attrs.push((key, decode_entities(&value)));
        }
    }
    let name = if closing { format!("/{name}") } else { name };
    Some(Tag { name, attrs })
}

/// Decode the five entities an author's attribute value can hold. `&amp;`
/// matters most, because it separates the parameters of an answer link
fn decode_entities(value: &str) -> String {
    value
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
}
