// Preserve all unrelated bytes, including provider details and comments.
use super::Error::{Invalid, Unsupported};
use super::Result;
use toml_edit::{Document, TableLike};

fn table<'a>(doc: &'a Document<&str>, section: &str) -> Result<Option<&'a dyn TableLike>> {
    doc.as_table()
        .get(section)
        .map(|t| t.as_table_like().ok_or(Invalid))
        .transpose()
}

// Only accepts internal keys and validated literals. The caller re-parses the result.
pub(super) fn set_literal(
    raw: &str,
    doc: &Document<&str>,
    section: &str,
    key: &str,
    literal: &str,
) -> Result<String> {
    let item = table(doc, section)?.and_then(|t| t.get(key));
    let mut output = raw.to_owned();
    let lf = if raw.contains("\r\n") { "\r\n" } else { "\n" };
    if let Some(old) = item {
        output.replace_range(old.span().ok_or(Unsupported)?, literal);
    } else {
        let line = format!("{key} = {literal}{lf}");
        match doc.as_table().get(section) {
            Some(t) if t.is_inline_table() => {
                let start = t.span().ok_or(Unsupported)?.start;
                if !raw[start..].starts_with('{') {
                    return Err(Unsupported);
                }
                let separator = if t.as_inline_table().ok_or(Unsupported)?.is_empty() {
                    " "
                } else {
                    ","
                };
                output.insert_str(start + 1, &format!(" {key} = {literal}{separator}"));
            }
            Some(t) if t.as_table().is_some_and(|t| t.is_dotted()) => {
                // Preserve a possible BOM and keep dotted assignments in the root table.
                let start = raw.len() - raw.trim_start_matches('\u{feff}').len();
                output.insert_str(start, &format!("{section}.{line}"));
            }
            Some(t) => {
                let normal = t
                    .as_table()
                    .filter(|t| !t.is_implicit() && !t.is_dotted())
                    .ok_or(Unsupported)?;
                let start = normal.span().ok_or(Unsupported)?.start;
                if let Some(newline) = raw[start..].find('\n') {
                    output.insert_str(start + newline + 1, &line);
                } else {
                    output.push_str(lf);
                    output.push_str(&line);
                }
            }
            None => {
                if !output.is_empty() && !output.ends_with('\n') {
                    output.push_str(lf);
                }
                output.push_str(&format!("[{section}]{lf}{line}"));
            }
        }
    }
    Ok(output)
}
