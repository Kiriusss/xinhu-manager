// Mirrors the host's GeneralConfig / SwitchKeys. Read only the fields used by
// the panel. Use immutable TOML spans so unrelated bytes are never re-encoded.
use super::Error::{Invalid, Unsupported, WrongValue};
use super::Result;
use serde_json::{json, Value};
use toml_edit::{Document, Item, TableLike};

const SHUANGPIN: &[&str] = &[
    "xiaohe",
    "ziranma",
    "microsoft",
    "sogou",
    "abc",
    "xiaolang",
    "shoudao",
    "jiajia",
    "ziguang",
];
const APPEARANCE: &[&str] = &["system", "light", "dark"];
const VARIANTS: &[&str] = &["off", "taiwan", "hongkong", "standard"];
const FUZZY: &[&str] = &[
    "z_zh", "c_ch", "s_sh", "n_l", "f_h", "l_r", "an_ang", "en_eng", "in_ing", "eng_ong",
];

fn table<'a>(doc: &'a Document<&str>, section: &str) -> Result<Option<&'a dyn TableLike>> {
    doc.as_table()
        .get(section)
        .map(|t| t.as_table_like().ok_or(Invalid))
        .transpose()
}

fn is_shift(name: &str) -> Result<bool> {
    match name {
        "shift" => Ok(true),
        "control" | "ctrl" | "ctrl+alt+space" | "control+alt+space" | "ctrl+space"
        | "control+space" => Ok(false),
        _ => Err(Invalid),
    }
}

fn shift(item: Option<&Item>) -> Result<bool> {
    let Some(item) = item else {
        return Ok(false);
    };
    if let Some(name) = item.as_str() {
        return if matches!(name, "none" | "off" | "disabled") {
            Ok(false)
        } else {
            is_shift(name)
        };
    }
    let mut enabled = false;
    for key in item.as_array().ok_or(Invalid)? {
        enabled |= is_shift(key.as_str().ok_or(Invalid)?)?;
    }
    Ok(enabled)
}

pub fn snapshot(doc: &Document<&str>) -> Result<Value> {
    let general = table(doc, "general")?;
    let get = |key: &str| general.and_then(|g| g.get(key));
    let string = |key: &str| get(key).map_or(Ok(""), |v| v.as_str().ok_or(Invalid));
    let flag = |key: &str, default| get(key).map_or(Ok(default), |v| v.as_bool().ok_or(Invalid));
    let shift = shift(table(doc, "shortcut")?.and_then(|s| s.get("switch_mode")))?;
    let cloud_configured = table(doc, "predict")?
        .and_then(|s| s.get("enabled"))
        .map_or(Ok(false), |v| v.as_bool().ok_or(Invalid))?;
    let fuzzy_table = table(doc, "fuzzy")?;
    let mut fuzzy = serde_json::Map::new();
    for &key in FUZZY {
        let enabled = fuzzy_table
            .and_then(|s| s.get(key))
            .map_or(Ok(false), |v| v.as_bool().ok_or(Invalid))?;
        fuzzy.insert(key.to_owned(), enabled.into());
    }
    let n =
        get("page_size").map_or(Ok(9), |v| v.as_integer().filter(|n| *n >= 0).ok_or(Invalid))?;
    let variant = match string("traditional_variant")?.trim() {
        "" => match get("traditional") {
            Some(item) if item.as_bool() == Some(true) => "taiwan",
            Some(item) if item.as_bool().is_none() => item.as_str().ok_or(Invalid)?.trim(),
            _ => "off",
        },
        key => key,
    };
    let appearance = match get("appearance") {
        Some(item) => item
            .as_str()
            .filter(|s| APPEARANCE.contains(s))
            .ok_or(Invalid)?,
        None => match string("theme")?.trim() {
            key if APPEARANCE.contains(&key) => key,
            _ => "system",
        },
    };
    let key = string("scheme")?.trim();
    let shuangpin = if key.is_empty() {
        string("shuangpin")?.trim()
    } else {
        key
    }
    .to_ascii_lowercase();
    let scheme = match key {
        "" if flag("zhuyin", false)? => "zhuyin",
        "none" | "off" | "wubi" | "wubi86" => "none",
        "zhuyin" => "zhuyin",
        _ if SHUANGPIN.contains(&shuangpin.as_str()) => shuangpin.as_str(),
        "" | "pinyin" => "pinyin",
        _ if key
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, b'-' | b'_')) =>
        {
            "custom"
        }
        _ => "pinyin",
    };
    let vietnamese = match string("double_shift_input")? {
        "vietnamese" => true,
        "off" | "" => false,
        _ => return Err(Invalid),
    };
    Ok(json!({
        "menubarIndicator":flag("menubar_indicator", true)?,
        "fullWidthPunctuation":flag("full_width_punctuation", true)?,
        "englishMode":flag("english_mode", true)?,
        "defaultEnglish":flag("default_english", false)?,
        "rememberModePerApp":flag("remember_mode_per_app", false)?,
        "shiftSwitch":shift,
        "vietnameseSwitch":vietnamese,
        "cloudConfigured":cloud_configured,
        "fuzzy":fuzzy,
        "pageSize":n.clamp(1,10),
        "traditionalVariant":if VARIANTS.contains(&variant) { variant } else { "off" },
        "appearance":appearance,
        "scheme":scheme
    }))
}

// Preserve comments even inside multiline arrays and preserve keys of other platforms.
fn update_switch(raw: &str, item: &Item, enable: bool) -> Result<String> {
    let span = item.span().ok_or(Unsupported)?;
    if let Some(name) = item.as_str() {
        return Ok(if !enable {
            "[]".into()
        } else if matches!(name, "none" | "off" | "disabled") {
            r#"["shift"]"#.into()
        } else {
            format!(r#"[{}, "shift"]"#, &raw[span])
        });
    }
    let array = item.as_array().ok_or(Invalid)?;
    let mut output = raw[span.clone()].to_owned();
    if enable {
        output.insert_str(
            1,
            if array.is_empty() {
                r#""shift""#
            } else {
                r#""shift", "#
            },
        );
    } else {
        let mut removals = Vec::new();
        for key in array {
            if key.as_str() != Some("shift") {
                continue;
            }
            let r = key.span().ok_or(Unsupported)?;
            removals.push(r.start - span.start..r.end - span.start);
            // A previous comma can stay as a valid trailing comma. Skip comment lines.
            for (offset, line) in
                raw[r.end..span.end]
                    .split_inclusive('\n')
                    .scan(r.end, |start, line| {
                        let pos = *start;
                        *start += line.len();
                        Some((pos, line))
                    })
            {
                let text = line.trim_start();
                if text.is_empty() || text.starts_with('#') {
                    continue;
                }
                if text.starts_with(',') {
                    let i = offset + line.len() - text.len() - span.start;
                    removals.push(i..i + 1);
                }
                break;
            }
        }
        for r in removals.into_iter().rev() {
            output.replace_range(r, "");
        }
    }
    Ok(output)
}

pub fn patch(raw: &str, field: &str, value: &str) -> Result<String> {
    let doc = Document::parse(raw).map_err(|_| Invalid)?;
    let current = snapshot(&doc)?;
    let bool_value = || {
        value
            .parse::<bool>()
            .map(Value::from)
            .map_err(|_| WrongValue)
    };
    let fuzzy_key = field.strip_prefix("fuzzy.").filter(|k| FUZZY.contains(k));
    let (key, requested) = if let Some(key) = fuzzy_key {
        (key, bool_value()?)
    } else {
        match field {
            "menubarIndicator" => ("menubar_indicator", bool_value()?),
            "fullWidthPunctuation" => ("full_width_punctuation", bool_value()?),
            "defaultEnglish" => ("default_english", bool_value()?),
            "englishMode" => ("english_mode", bool_value()?),
            "rememberModePerApp" => ("remember_mode_per_app", bool_value()?),
            "shiftSwitch" => ("switch_mode", bool_value()?),
            "pageSize" => (
                "page_size",
                Value::from(
                    value
                        .parse::<u8>()
                        .ok()
                        .filter(|n| (1..=10).contains(n))
                        .ok_or(WrongValue)?,
                ),
            ),
            "scheme" if matches!(value, "pinyin" | "zhuyin") || SHUANGPIN.contains(&value) => {
                ("scheme", Value::from(value))
            }
            "appearance" if APPEARANCE.contains(&value) => ("appearance", Value::from(value)),
            "traditionalVariant" if VARIANTS.contains(&value) => {
                ("traditional_variant", Value::from(value))
            }
            _ => return Err(WrongValue),
        }
    };
    let matches = |snapshot: &Value| match fuzzy_key {
        Some(k) => snapshot["fuzzy"][k] == requested,
        None => snapshot[field] == requested,
    };
    if matches(&current) {
        return Ok(raw.to_owned());
    }
    let section = if fuzzy_key.is_some() {
        "fuzzy"
    } else if key == "switch_mode" {
        "shortcut"
    } else {
        "general"
    };
    let item = table(&doc, section)?.and_then(|t| t.get(key));
    let literal = if key == "switch_mode" {
        match item {
            Some(old) => update_switch(raw, old, requested.as_bool().ok_or(WrongValue)?)?,
            None => r#"["shift"]"#.into(),
        }
    } else {
        // The allowlist above restricts strings to ASCII identifiers.
        requested.to_string()
    };
    let output = set_literal(raw, &doc, section, key, &literal)?;
    let after = Document::parse(output.as_str()).map_err(|_| Unsupported)?;
    if !matches(&snapshot(&after)?) {
        return Err(Unsupported);
    }
    Ok(output)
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
