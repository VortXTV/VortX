//! Bounded, typed selection on one loaded file. Raw track titles and external filenames stay in the player.
use super::*;

mod format;

const MAX_ROWS: usize = 128;
const NO_TRACKS: &str = "tracks unavailable";

#[derive(Serialize, serde::Deserialize, Clone, Copy, Debug, PartialEq)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Kind {
    Audio,
    Sub,
}

#[derive(Serialize, serde::Deserialize, Debug, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct Row {
    kind: Kind,
    id: u32,
    language: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    format: Option<String>,
    selected: bool,
    default: bool,
    original: bool,
    commentary: bool,
    descriptive: bool,
    forced: bool,
    sdh: bool,
}

fn language(raw: &str, title: &str) -> String {
    if raw.len() > 24 {
        return String::new();
    }
    let raw = match raw.to_ascii_lowercase().as_str() {
        "english" => "en",
        "french" => "fr",
        "spanish" => "es",
        "portuguese" => "pt",
        "chinese" => "zh",
        "serbian" => "sr",
        "japanese" => "ja",
        "german" => "de",
        "italian" => "it",
        "russian" => "ru",
        "korean" => "ko",
        "arabic" => "ar",
        "hindi" => "hi",
        _ => raw,
    };
    let mut parts = raw.split(['-', '_']);
    let base = parts.next().unwrap_or_default();
    let suffix: Vec<_> = parts.take(3).collect();
    let alpha = |part: &str| part.bytes().all(|b| b.is_ascii_alphabetic());
    let script = |part: &str| part.len() == 4 && alpha(part);
    let region = |part: &str| {
        (part.len() == 2 && alpha(part))
            || (part.len() == 3 && part.bytes().all(|b| b.is_ascii_digit()))
    };
    // Do not expose arbitrary extension or private-use subtags as track labels.
    let valid = (2..=3).contains(&base.len())
        && alpha(base)
        && match suffix.as_slice() {
            [] => true,
            [one] => script(one) || region(one),
            [one, two] => script(one) && region(two),
            _ => false,
        };
    if !valid && !raw.is_empty() {
        return String::new();
    }
    if suffix.is_empty() {
        let title = [
            " [sdh]",
            " (sdh)",
            " [cc]",
            " (cc)",
            " sdh",
            " cc",
            " (original)",
            " [original]",
            " (forced)",
            " [forced]",
        ]
        .into_iter()
        .find_map(|suffix| title.strip_suffix(suffix))
        .unwrap_or(title);
        let hint = match title {
            "brazilian portuguese" | "portuguese (brazil)" => Some(("pt-BR", "por")),
            "european portuguese" | "portuguese (portugal)" => Some(("pt-PT", "por")),
            "canadian french" | "french (canada)" => Some(("fr-CA", "fra")),
            "french (france)" => Some(("fr-FR", "fra")),
            "spanish (latin america)" | "latin american spanish" => Some(("es-419", "spa")),
            "spanish (spain)" => Some(("es-ES", "spa")),
            "spanish (mexico)" => Some(("es-MX", "spa")),
            "traditional chinese" | "chinese (traditional)" => Some(("zh-Hant", "zho")),
            "simplified chinese" | "chinese (simplified)" => Some(("zh-Hans", "zho")),
            "chinese (china)" => Some(("zh-CN", "zho")),
            "chinese (taiwan)" => Some(("zh-TW", "zho")),
            "chinese (hong kong)" => Some(("zh-HK", "zho")),
            "serbian (latin)" => Some(("sr-Latn", "srp")),
            "serbian (cyrillic)" => Some(("sr-Cyrl", "srp")),
            "english (australia)" => Some(("en-AU", "eng")),
            "english (canada)" => Some(("en-CA", "eng")),
            "english (us)" | "american english" => Some(("en-US", "eng")),
            "english (uk)" | "british english" => Some(("en-GB", "eng")),
            _ => None,
        };
        if let Some((tag, alias)) = hint {
            if base.is_empty()
                || base.eq_ignore_ascii_case("und")
                || base.eq_ignore_ascii_case(&tag[..2])
                || base.eq_ignore_ascii_case(alias)
                || (alias == "fra" && base.eq_ignore_ascii_case("fre"))
                || (alias == "zho" && base.eq_ignore_ascii_case("chi"))
            {
                return tag.to_owned();
            }
        }
    }
    raw.to_owned()
}

fn sdh_title(title: &str) -> bool {
    let words: Vec<_> = title
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect();
    for (i, word) in words.iter().enumerate() {
        let length = match *word {
            "sdh" | "cc" => 1,
            "hearing" if words.get(i + 1) == Some(&"impaired") => 2,
            "closed" if matches!(words.get(i + 1), Some(&"caption" | &"captions")) => 2,
            "hard" if words[i..].starts_with(&["hard", "of", "hearing"]) => 3,
            _ => continue,
        };
        return !(i > 0 && matches!(words[i - 1], "no" | "not" | "non" | "without"))
            && !matches!(words.get(i + length), Some(&"off" | &"free" | &"disabled"));
    }
    false
}

fn inventory(player: &Transport) -> Result<Vec<Row>, String> {
    let data = player.get("track-list")?;
    let tracks = data
        .as_array()
        .filter(|rows| rows.len() <= MAX_ROWS)
        .ok_or(NO_TRACKS)?;
    let mut rows = Vec::<Row>::new();
    for item in tracks {
        let kind = match item["type"].as_str() {
            Some("audio") => Kind::Audio,
            Some("sub") => Kind::Sub,
            _ => continue,
        };
        let selected = item["selected"].as_bool().ok_or(NO_TRACKS)?;
        if item.get("external").is_some_and(|flag| !flag.is_boolean()) {
            return Err(NO_TRACKS.into());
        }
        if item["external"] == true || item.get("external-filename").is_some() {
            if selected {
                return Err(NO_TRACKS.into());
            }
            continue;
        }
        let id = item["id"]
            .as_u64()
            .filter(|id| (1..=i32::MAX as u64).contains(id))
            .ok_or(NO_TRACKS)? as u32;
        if rows
            .iter()
            .any(|row| row.kind == kind && (row.id == id || row.selected && selected))
            || (selected
                && kind == Kind::Sub
                && (item["main-selection"] == 1 || player.get("sub-visibility")? != true))
        {
            return Err(NO_TRACKS.into());
        }
        let title = item["title"]
            .as_str()
            .filter(|t| t.len() <= 256)
            .unwrap_or_default()
            .trim()
            .to_ascii_lowercase();
        let word = |token| {
            title
                .split(|c: char| !c.is_alphanumeric())
                .any(|part| part == token)
        };
        rows.push(Row {
            id,
            kind,
            selected,
            format: if kind == Kind::Sub {
                item["codec"]
                    .as_str()
                    .and_then(format::subtitle_format)
                    .map(str::to_owned)
            } else {
                None
            },
            language: language(item["lang"].as_str().unwrap_or_default(), &title),
            default: item["default"] == true,
            original: item["original"] == true || word("original"),
            commentary: item["commentary"] == true || word("commentary"),
            descriptive: item["visual-impaired"] == true
                || title.contains("audio description")
                || word("ad"),
            forced: item["forced"] == true || word("forced"),
            sdh: item["hearing-impaired"] == true || sdh_title(&title),
        });
    }
    if player.get("eof-reached")? != false
        || player.get("playback-abort")? != false
        || !player.playing(player.entry, player.deadline)?
    {
        return Err(NO_TRACKS.into());
    }
    Ok(rows)
}

pub(crate) fn list(session: &str) -> Result<Vec<Row>, String> {
    let player = Transport::capture(Some(session))?;
    let _gate = player.state.tracks.try_lock().map_err(|_| NO_TRACKS)?;
    inventory(&player)
}

pub(crate) fn choose(
    session: &str,
    expected: &[Row],
    kind: Kind,
    id: u32,
) -> Result<Vec<Row>, String> {
    let disable = kind == Kind::Sub && id == 0;
    if expected.is_empty()
        || expected.len() > MAX_ROWS
        || !expected
            .iter()
            .any(|row| row.kind == kind && (disable || row.id == id))
    {
        return Err(NO_TRACKS.into());
    }
    let player = Transport::capture(Some(session))?;
    let _gate = player.state.tracks.try_lock().map_err(|_| NO_TRACKS)?;
    if inventory(&player)? != expected
        || (kind == Kind::Sub && !disable && player.get("sub-visibility")? != true)
    {
        return Err(NO_TRACKS.into());
    }
    let key = match kind {
        Kind::Audio => "file-local-options/aid",
        Kind::Sub => "file-local-options/sid",
    };
    let value = if disable { json!("no") } else { json!(id) };
    player.exchange(json!(["set_property", key, value]), player.deadline)?;
    let rows = inventory(&player)?;
    if rows
        .iter()
        .find(|row| row.kind == kind && row.selected)
        .map(|row| row.id)
        != (!disable).then_some(id)
    {
        return Err(NO_TRACKS.into());
    }
    Ok(rows)
}
