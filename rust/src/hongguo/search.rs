//! Signed App keyword search.
//!
//! The website search API is an undocumented browser endpoint and can answer
//! 502 while App playback remains healthy. The App search API is signed by the
//! same anonymous installation as playback. It returns search tabs; tab 11 is
//! the video tab and includes both short dramas and animated series. This module
//! keeps only series rows and drops upstream substitutions that do not contain
//! any of the query terms.

use super::api::{check_business_limit, decode, guest_profile};
use super::cooldown::Cooldown;
use super::profile::Profile;
use super::sign;
use super::tt;
use crate::api::discovery::{PublicSearch, PublicTitle};
use crate::api::library::valid_address;
use crate::http::api_clients;
use courierust::courierust_http::header::HeaderName;
use courierust::courierust_http::method::Method;
use nextjson::{Decoder, NsonDeserialize, Value};
use std::collections::HashSet;
use std::time::Duration;
use url::Url;

const SEARCH_ORIGIN: &str = "https://api5-normal-sinfonlinea.fqnovel.com";
const SEARCH_PATH: &str = "/reading/bookapi/search/tab/v";
const SEARCH_TAB: u64 = 11;
const SEARCH_UA: &str =
    "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)";
const MAX_BODY: usize = 4 << 20;
const MAX_TITLES: usize = 100;
const MAX_EPISODES: u32 = 2000;
static SEARCH_COOLDOWN: Cooldown = Cooldown::new();

#[derive(Clone, Debug)]
pub struct SearchTitle {
    pub id: String,
    pub title: String,
    pub tags: Vec<String>,
    pub cover: Option<String>,
    pub description: Option<String>,
    pub episode_count: Option<u32>,
}

pub struct SearchInfo {
    pub profile: Profile,
    pub query: String,
    pub pages: u32,
    pub has_more: bool,
    pub titles: Vec<SearchTitle>,
}

#[derive(Clone, Default)]
struct Cursor {
    search_id: String,
    passback: String,
    offset: u64,
}

pub fn search(profile_json: &str, query: &str, route: &str) -> Result<SearchInfo, String> {
    let query = query.trim();
    if query.is_empty() || query.chars().count() > 80 || query.chars().any(char::is_control) {
        return Err("invalid App search query".into());
    }
    SEARCH_COOLDOWN.check()?;
    let profile = guest_profile(profile_json, route)?;
    let start = Cursor::default();
    let mut first = parse(&request(&profile, query, &start, route)?, query)?;
    // A valid empty tab can be temporary immediately after initial registration.
    if first.titles.is_empty() && !first.has_rows {
        std::thread::sleep(Duration::from_millis(350));
        if let Ok(raw) = request(&profile, query, &start, route)
            && let Ok(retry) = parse(&raw, query)
        {
            first = retry;
        }
    }
    let mut titles = first.titles;
    let mut cursor = first.cursor;
    let mut has_more = first.has_more;
    let mut pages = 1;
    while has_more && pages < 3 {
        let Ok(raw) = request(&profile, query, &cursor, route) else {
            break;
        };
        let Ok(next) = parse(&raw, query) else {
            break;
        };
        if next.titles.is_empty() {
            has_more = next.has_more;
            break;
        }
        titles.extend(next.titles);
        titles.truncate(MAX_TITLES);
        cursor = next.cursor;
        has_more = next.has_more;
        pages += 1;
    }
    Ok(SearchInfo {
        profile,
        query: query.to_owned(),
        pages,
        has_more,
        titles,
    })
}

struct ParsedSearch {
    has_more: bool,
    cursor: Cursor,
    has_rows: bool,
    titles: Vec<SearchTitle>,
}

fn request(
    profile: &Profile,
    query: &str,
    cursor: &Cursor,
    route: &str,
) -> Result<Vec<u8>, String> {
    SEARCH_COOLDOWN.check()?;
    let now = tt::now_millis();
    let signed = sign::sign_search(
        profile,
        query,
        cursor.offset,
        &cursor.search_id,
        &cursor.passback,
        now,
    )?;
    let url = format!("{SEARCH_ORIGIN}{SEARCH_PATH}?{}", signed.query);
    let mut error = String::from("no supported system proxy route");
    for client in api_clients(route, MAX_BODY) {
        SEARCH_COOLDOWN.check()?;
        let mut request = client
            .request(&url, Method::GET)
            .header("User-Agent", SEARCH_UA)
            .header(
                "Accept",
                "application/json; charset=utf-8,application/x-protobuf",
            )
            .header("Accept-Encoding", "identity")
            .header("x-ss-req-ticket", signed.ticket.clone())
            .header("x-tt-request-tag", "t=0;n=0")
            .header("sdk-version", "2")
            .header("passport-sdk-version", "50561")
            .header("x-xs-from-web", "0")
            .header("x-tt-dt", "")
            .header("Cookie", profile.cookie_header())
            .header("cache-control", "no-store");
        for (name, value) in &signed.headers {
            let name =
                HeaderName::from_bytes(name.as_bytes()).map_err(|_| "invalid App search header")?;
            request = request.header(name, value.clone());
        }
        match request.send() {
            Ok(response) => {
                SEARCH_COOLDOWN.check_response(&response)?;
                let status = response.status.as_u16();
                if matches!(status, 500..=599) {
                    error = format!("App search HTTP {status}");
                    continue;
                }
                if !(200..300).contains(&status) {
                    return Err(format!("App search HTTP {status}"));
                }
                let raw = decode(response, MAX_BODY)?;
                if raw.iter().all(u8::is_ascii_whitespace) {
                    SEARCH_COOLDOWN.open()?;
                    return Err("EMPTY_RESPONSE: Hongguo returned no App search response".into());
                }
                check_business_limit(&raw, &SEARCH_COOLDOWN)?;
                return Ok(raw);
            }
            Err(value) => error = format!("App search request failed ({:?})", value.kind),
        }
    }
    Err(error)
}

fn parse(raw: &[u8], query: &str) -> Result<ParsedSearch, String> {
    let doc: Value = Value::nextdecode(&mut Decoder::new(raw)).map_err(|_| "App search JSON")?;
    if doc
        .get("code")
        .and_then(|value| {
            value
                .as_i64()
                .or_else(|| value.as_str().and_then(|text| text.parse().ok()))
        })
        .is_some_and(|code| code != 0)
    {
        return Err("App search business error".into());
    }
    let tabs = doc
        .get("search_tabs")
        .or_else(|| doc.get("data")?.get("search_tabs"))
        .and_then(Value::as_array)
        .ok_or("App search schema")?;
    let tab = tabs
        .iter()
        .find(|tab| tab.get("tab_type").and_then(number) == Some(SEARCH_TAB))
        .ok_or("App search has no short-drama tab")?;
    let rows = tab
        .get("data")
        .and_then(Value::as_array)
        .ok_or("App search tab data")?;
    let terms = search_terms(query);
    let mut seen = HashSet::new();
    let mut titles = Vec::new();
    let mut recognized = 0usize;
    for cell in rows {
        for video in videos(cell) {
            let Some(id) = text(video, "series_id")
                .or_else(|| text(cell, "series_id"))
                .filter(|id| numeric(id, 6, 30))
            else {
                continue;
            };
            let title = nested_text(cell, "search_high_light", "title", "text")
                .or_else(|| text(video, "title"))
                .or_else(|| text(video, "series_title"))
                .or_else(|| text(cell, "cell_name"))
                .map(|title| plain_text(&title))
                .filter(|title| {
                    !title.is_empty() && title.len() <= 384 && !title.chars().any(char::is_control)
                });
            let Some(title) = title else {
                continue;
            };
            recognized += 1;
            if !seen.insert(id.clone()) || !matches(&terms, &title, cell, video) {
                continue;
            }
            let tags = tags(video);
            let cover = cover_url(text(video, "cover").or_else(|| text(video, "series_cover")));
            let description = text(video, "series_intro")
                .or_else(|| text(video, "video_desc"))
                .or_else(|| text(cell, "series_intro"))
                .map(|text| plain_text(&text))
                .filter(|text| !text.is_empty() && text.len() <= 2400);
            titles.push(SearchTitle {
                id,
                title,
                tags,
                cover,
                description,
                episode_count: episode_count(video),
            });
            if titles.len() == MAX_TITLES {
                break;
            }
        }
        if titles.len() == MAX_TITLES {
            break;
        }
    }
    if recognized == 0 && !rows.is_empty() {
        return Err("App search schema changed".into());
    }
    let cursor = Cursor {
        search_id: text(tab, "search_id")
            .filter(|value| value.len() <= 256 && !value.chars().any(char::is_control))
            .unwrap_or_default(),
        passback: text(tab, "passback")
            .filter(|value| value.len() <= 256 && !value.chars().any(char::is_control))
            .unwrap_or_default(),
        offset: tab
            .get("next_offset")
            .and_then(number)
            .filter(|offset| *offset <= 100_000)
            .unwrap_or(0),
    };
    let has_more = tab.get("has_more").and_then(Value::as_bool) == Some(true)
        && !titles.is_empty()
        && (cursor.offset > 0 || !cursor.search_id.is_empty() || !cursor.passback.is_empty());
    Ok(ParsedSearch {
        has_more,
        cursor,
        has_rows: !rows.is_empty(),
        titles,
    })
}

fn videos(cell: &Value) -> Vec<&Value> {
    match cell.get("video_data") {
        Some(Value::Array(values)) => values.iter().collect(),
        Some(value @ Value::Object(_)) => vec![value],
        _ => Vec::new(),
    }
}

fn matches(terms: &[String], title: &str, cell: &Value, video: &Value) -> bool {
    if terms.is_empty() {
        return true;
    }
    let mut metadata = String::new();
    metadata.push_str(title);
    metadata.push(' ');
    for (source, key) in [
        (video, "series_intro"),
        (video, "video_desc"),
        (cell, "series_intro"),
    ] {
        if let Some(value) = text(source, key) {
            metadata.push_str(&plain_text(&value));
            metadata.push(' ');
        }
    }
    for tag in tags(video) {
        metadata.push_str(&tag);
        metadata.push(' ');
    }
    if let Some(list) = video.get("celebrities").and_then(Value::as_array) {
        for person in list {
            if let Some(name) = text(person, "nickname").or_else(|| text(person, "name")) {
                metadata.push_str(&name);
                metadata.push(' ');
            }
        }
    }
    if let Some(highlight) = cell.get("search_high_light") {
        metadata.push_str(&plain_text(&value_text(highlight)));
    }
    let metadata = metadata.to_lowercase();
    terms.iter().all(|term| metadata.contains(term))
}

fn search_terms(query: &str) -> Vec<String> {
    query
        .split_whitespace()
        .map(|term| term.to_lowercase())
        .filter(|term| !term.is_empty())
        .collect()
}

fn value_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(values) => values.iter().map(value_text).collect::<Vec<_>>().join(" "),
        Value::Object(fields) => fields
            .iter()
            .filter(|(key, _)| {
                matches!(
                    *key,
                    "name" | "nickname" | "tag_name" | "title" | "text" | "sub_title"
                )
            })
            .map(|(_, value)| value_text(value))
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

fn cover_url(value: Option<String>) -> Option<String> {
    let raw = value?;
    let Ok(url) = Url::parse(&raw) else {
        return None;
    };
    let trusted = url.host_str().is_some_and(|host| {
        host.eq_ignore_ascii_case("byteimg.com")
            || host.ends_with(".byteimg.com")
            || host.eq_ignore_ascii_case("fqnovelpic.com")
            || host.ends_with(".fqnovelpic.com")
    });
    if trusted && url.path().starts_with("/novel-pic/") {
        let base = url.path().split('~').next().unwrap_or_default();
        let lower = base.to_ascii_lowercase();
        let base = [".heic", ".jpeg", ".jpg", ".png", ".webp"]
            .into_iter()
            .find_map(|extension| {
                lower
                    .ends_with(extension)
                    .then(|| &base[..base.len() - extension.len()])
            })
            .unwrap_or(base);
        let normalized = format!("https://p3-novel.byteimg.com{base}~tplv-shrink:640:0.image");
        return valid_address(&normalized).then_some(normalized);
    }
    valid_address(&raw).then_some(raw)
}

fn tags(video: &Value) -> Vec<String> {
    let list = video
        .get("tags")
        .or_else(|| video.get("category_list"))
        .and_then(Value::as_array);
    let mut tags = Vec::new();
    for value in list.into_iter().flatten() {
        let label = value
            .as_str()
            .map(str::to_owned)
            .or_else(|| text(value, "name"))
            .or_else(|| text(value, "tag_name"))
            .or_else(|| text(value, "title"));
        let Some(label) = label.map(|label| label.trim().to_owned()) else {
            continue;
        };
        if !label.is_empty()
            && label.len() <= 72
            && !label.chars().any(char::is_control)
            && !tags.iter().any(|previous| previous == &label)
        {
            tags.push(label);
        }
        if tags.len() == 12 {
            break;
        }
    }
    tags
}

fn episode_count(video: &Value) -> Option<u32> {
    [
        Some(video.get("episode_cnt")),
        Some(video.get("episode_count")),
    ]
    .into_iter()
    .flatten()
    .flatten()
    .find_map(|value| {
        value
            .as_u64()
            .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
    })
    .and_then(|count| u32::try_from(count).ok())
    .filter(|count| (1..=MAX_EPISODES).contains(count))
}

fn nested_text(value: &Value, first: &str, second: &str, third: &str) -> Option<String> {
    value
        .get(first)?
        .get(second)?
        .get(third)
        .and_then(Value::as_str)
        .map(str::to_owned)
}

fn number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
}

fn text(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
}

fn plain_text(value: &str) -> String {
    let mut text = String::with_capacity(value.len());
    let mut tag = false;
    for ch in value.chars() {
        match ch {
            '<' => tag = true,
            '>' => tag = false,
            _ if !tag => text.push(ch),
            _ => {}
        }
    }
    text.replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn numeric(value: &str, min: usize, max: usize) -> bool {
    (min..=max).contains(&value.len()) && value.bytes().all(|byte| byte.is_ascii_digit())
}

/// Search result encoded for the Flutter bridge. The field names match
/// `PublicSearch`, so both providers share ranking and catalog adoption.
pub fn encode(info: SearchInfo) -> Result<(String, String), String> {
    let profile = info.profile;
    let titles: Vec<PublicTitle> = info
        .titles
        .into_iter()
        .map(|title| PublicTitle {
            id: title.id,
            title: title.title,
            tags: title.tags,
            cover: title.cover,
            description: title.description,
            episode_count: title.episode_count,
            guest_keys: Vec::new(),
            comic: false,
        })
        .collect();
    let results = PublicSearch {
        query: info.query,
        page: info.pages,
        total: u32::try_from(titles.len()).unwrap_or(u32::MAX),
        pages: info.pages,
        has_more: info.has_more,
        titles,
    };
    let results_json =
        nextjson::to_string(&results).map_err(|_| "App search encoding".to_owned())?;
    Ok((profile.to_json()?, results_json))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PAYLOAD: &str = r#"{
      "code":0,
      "search_tabs":[{
        "tab_type":11,
        "has_more":true,
        "next_offset":20,
        "search_id":"search-id",
        "data":[
          {"cell_name":"cell",
           "search_high_light":{"title":{"text":"<em>我只想当纨绔</em>，却成一代权臣"}},
           "video_data":[{"series_id":"7692348059732151321","title":"我只想当纨绔，却成一代权臣",
             "series_intro":"权谋逆袭","episode_cnt":"488","cover":"https://p.example/a.webp",
             "tags":[{"name":"古装"},{"name":"权谋"},{"name":"古装"}]}]},
          {"video_data":[{"series_id":"7692348059732151321","title":"重复"}]},
          {"video_data":[{"series_id":"7700000000000000001","title":"无关热门剧"}]},
          {"video_data":[{"book_id":"7700000000000000002"}]}
        ]
      }]
    }"#;

    #[test]
    fn search_parses_short_drama_tab_rows() {
        let parsed = parse(PAYLOAD.as_bytes(), "我只想当纨绔").unwrap();
        assert!(parsed.has_more);
        assert_eq!(parsed.cursor.offset, 20);
        assert_eq!(parsed.cursor.search_id, "search-id");
        assert_eq!(parsed.titles.len(), 1);
        assert_eq!(parsed.titles[0].id, "7692348059732151321");
        assert_eq!(parsed.titles[0].title, "我只想当纨绔，却成一代权臣");
        assert_eq!(parsed.titles[0].tags, ["古装", "权谋"]);
        assert_eq!(parsed.titles[0].episode_count, Some(488));
        assert_eq!(parsed.titles[0].description.as_deref(), Some("权谋逆袭"));
    }

    #[test]
    fn encoded_search_matches_the_public_result_contract() {
        let parsed = parse(PAYLOAD.as_bytes(), "我只想当纨绔").unwrap();
        let (profile, json) = encode(SearchInfo {
            profile: Profile::new().unwrap(),
            query: "我只想当纨绔".into(),
            pages: 1,
            has_more: false,
            titles: parsed.titles,
        })
        .unwrap();
        assert!(profile.contains(r#""version":1"#));
        let decoded = crate::api::discovery::decode_public_search(json).unwrap();
        assert_eq!(decoded.query, "我只想当纨绔");
        assert_eq!(decoded.titles.len(), 1);
        assert_eq!(decoded.titles[0].episode_count, Some(488));
        assert_eq!(
            decoded.titles[0].cover.as_deref(),
            Some("https://p.example/a.webp")
        );
    }

    #[test]
    fn search_cover_urls_become_public_jpeg_variants() {
        assert_eq!(
            cover_url(Some(
                "https://p9-novel.byteimg.com/novel-pic/a~tplv-shrink:9:9.heic".into()
            ))
            .as_deref(),
            Some("https://p3-novel.byteimg.com/novel-pic/a~tplv-shrink:640:0.image")
        );
        assert_eq!(
            cover_url(Some("https://images.example/poster.webp".into())).as_deref(),
            Some("https://images.example/poster.webp")
        );
        assert!(cover_url(Some("http://images.example/poster.webp".into())).is_none());
    }

    #[test]
    fn search_rejects_unrecognized_payloads() {
        assert!(parse(br#"{"code":0,"search_tabs":[]}"#, "剧").is_err());
        assert!(parse(b"{}", "剧").is_err());
    }

    #[test]
    #[ignore = "live Hongguo App search; requires network access"]
    fn live_search_registers_and_finds_the_keyword_title() {
        let info = search("", "我只想当纨绔", "DIRECT").unwrap();
        for title in &info.titles {
            println!(
                "{} | {} | {:?} | {}",
                title.id,
                title.title,
                title.episode_count,
                title.description.as_deref().unwrap_or("")
            );
        }
        println!(
            "query={} pages={} count={} has_more={}",
            info.query,
            info.pages,
            info.titles.len(),
            info.has_more
        );
        assert!(
            info.titles
                .iter()
                .any(|title| title.title.contains("我只想当纨绔")),
            "titles: {:?}",
            info.titles
                .iter()
                .map(|title| &title.title)
                .collect::<Vec<_>>()
        );
    }

    #[test]
    fn signed_search_points_at_the_app_api() {
        let profile = Profile::new().unwrap();
        let signed =
            sign::sign_search(&profile, "我只想当纨绔", 0, "", "", 1_763_460_000_000).unwrap();
        assert!(signed.query.contains("tab_type=11"));
        assert!(signed.query.contains("count=20"));
        assert!(signed.query.contains("offset=0"));
        assert!(signed.query.contains("ts=1763460000"));
        assert!(signed.query.contains("_rticket="));
        assert!(signed.headers.iter().any(|(name, _)| name == "x-argus"));
    }
}
