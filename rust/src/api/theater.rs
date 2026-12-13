use nextjson::{NsonDeserialize, Value};
use url::Url;

const SEARCH_LIMIT: usize = 10;
const SEARCH_LENGTH: usize = 80;

pub enum SearchHistoryAction {
    Add,
    Remove,
    Clear,
}

pub fn update_search_history(
    history: Vec<String>,
    action: SearchHistoryAction,
    keyword: String,
) -> Vec<String> {
    if matches!(action, SearchHistoryAction::Clear) {
        return Vec::new();
    }
    let keyword = keyword.trim();
    let eligible = |text: &str| {
        !text.is_empty()
            && text.chars().count() <= SEARCH_LENGTH
            && !text.chars().any(char::is_control)
    };
    let mut entries: Vec<String> = Vec::new();
    let mut recognized = std::collections::HashSet::new();
    if eligible(keyword) {
        recognized.insert(keyword.to_lowercase());
        if matches!(action, SearchHistoryAction::Add) {
            entries.push(keyword.to_owned());
        }
    }
    for entry in history {
        let text = entry.trim();
        if eligible(text) && recognized.insert(text.to_lowercase()) {
            entries.push(text.to_owned());
        }
        if entries.len() == SEARCH_LIMIT {
            break;
        }
    }
    entries
}

#[derive(NsonDeserialize)]
pub struct DanmakuCue {
    pub time_ms: u32,
    pub text: String,
}

pub fn parse_danmaku(json: String) -> Result<Vec<DanmakuCue>, String> {
    if json.len() > 512 << 10 {
        return Err("comments size".into());
    }
    let mut cues: Vec<DanmakuCue> = nextjson::from_str(&json).map_err(|_| "comments JSON")?;
    if cues.len() > 3000 {
        return Err("comments count".into());
    }
    for cue in &mut cues {
        let text = cue.text.trim();
        if text.is_empty() || text.chars().count() > 80 || text.chars().any(char::is_control) {
            return Err("comment text".into());
        }
        cue.text = text.to_owned();
    }
    cues.sort_by_key(|cue| cue.time_ms);
    Ok(cues)
}

fn publisher_url(value: &str, host: &str, path: &str) -> Option<Url> {
    let uri = Url::parse(value).ok()?;
    (uri.scheme() == "https"
        && uri.host_str() == Some(host)
        && uri.port().is_none()
        && uri.username().is_empty()
        && uri.password().is_none()
        && uri.fragment().is_none()
        && uri.path().starts_with(path))
    .then_some(uri)
}

fn public_media_url(value: &str, suffix: &str) -> Option<Url> {
    publisher_url(value, "zshipricf.farsunpteltd.net", "/playlet-hls/")
        .filter(|uri| uri.path().ends_with(suffix))
}

#[cfg(not(target_arch = "wasm32"))]
fn publisher_page_url(value: &str) -> Option<Url> {
    publisher_url(value, "www.flickreels.net", "/")
        .filter(|uri| uri.query().is_none())
        .filter(|uri| {
            ["/playlist/", "/tc/playlist/"]
                .iter()
                .any(|prefix| uri.path().starts_with(prefix))
        })
}

pub fn fetch_publisher_playlist(
    page: String,
    expected_name: String,
    duration_ms: u32,
    proxy_route: String,
) -> Result<String, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        let uri = publisher_page_url(&page).ok_or("publisher page URL")?;
        let html = crate::http::read_publisher_text(
            uri.as_str(),
            "text/html",
            crate::http::MAX_PAGE,
            &proxy_route,
        )?;
        parse_publisher_playlist(html, expected_name, duration_ms)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (page, expected_name, duration_ms, proxy_route);
        Err("publisher HLS uses the native client".into())
    }
}

#[derive(Debug, PartialEq)]
pub struct PublisherSegment {
    pub url: String,
    pub seconds: f64,
}

pub fn fetch_publisher_segments(
    playlist: String,
    duration_ms: u32,
    proxy_route: String,
) -> Result<Vec<PublisherSegment>, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        let uri = public_media_url(&playlist, ".m3u8").ok_or("publisher playlist URL")?;
        let text = crate::http::read_publisher_text(uri.as_str(), "*/*", 256 << 10, &proxy_route)?;
        parse_publisher_segments(text, playlist, duration_ms)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (playlist, duration_ms, proxy_route);
        Err("publisher HLS uses the native client".into())
    }
}

fn duration_seconds(value: &str) -> Option<f64> {
    let rest = value.strip_prefix("PT")?;
    let (minutes, seconds) = match rest.split_once('M') {
        Some((minutes, rest)) if (1..=4).contains(&minutes.len()) && decimal_digits(minutes) => {
            (minutes.parse::<u32>().ok()?, rest)
        }
        Some(_) => return None,
        None => (0, rest),
    };
    let seconds = if seconds.is_empty() {
        0
    } else {
        let seconds = seconds.strip_suffix('S')?;
        if !(1..=2).contains(&seconds.len()) || !decimal_digits(seconds) {
            return None;
        }
        seconds.parse::<u32>().ok()?
    };
    Some(f64::from(minutes) * 60.0 + f64::from(seconds))
}

fn decimal_digits(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit())
}

pub fn parse_publisher_playlist(
    html: String,
    expected_name: String,
    duration_ms: u32,
) -> Result<String, String> {
    if html.len() > 2 << 20 || duration_ms == 0 {
        return Err("publisher page".into());
    }
    let mut found = None;
    static SCRIPTS: std::sync::LazyLock<regex_lite::Regex> = std::sync::LazyLock::new(|| {
        regex_lite::Regex::new(r#"(?is)<script\b[^>]*\s+type\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script\s*>"#).unwrap()
    });
    for script in SCRIPTS.captures_iter(&html) {
        let Ok(video) = nextjson::from_str::<Value>(&script[1]) else {
            continue;
        };
        if video.get("@type").and_then(Value::as_str) != Some("VideoObject") {
            continue;
        }
        let Some(name) = video.get("name").and_then(Value::as_str) else {
            continue;
        };
        let Some(seconds) = video
            .get("duration")
            .and_then(Value::as_str)
            .and_then(duration_seconds)
        else {
            continue;
        };
        let Some(uri) = video
            .get("contentUrl")
            .and_then(Value::as_str)
            .and_then(|url| public_media_url(url, ".m3u8"))
        else {
            continue;
        };
        if name.split_whitespace().collect::<Vec<_>>().join(" ") != expected_name
            || seconds <= 0.0
            || (f64::from(duration_ms) - seconds * 1000.0).abs() > 1000.0
        {
            continue;
        }
        if found.as_ref().is_some_and(|previous| previous != &uri) {
            return Err("ambiguous public stream".into());
        }
        found = Some(uri);
    }
    found
        .map(|uri| uri.to_string())
        .ok_or_else(|| "missing public stream".into())
}

pub fn parse_publisher_segments(
    text: String,
    playlist: String,
    duration_ms: u32,
) -> Result<Vec<PublisherSegment>, String> {
    let playlist = public_media_url(&playlist, ".m3u8").ok_or("publisher playlist URL")?;
    if text.len() > 256 << 10 || duration_ms == 0 {
        return Err("publisher playlist size".into());
    }
    let mut lines = text.trim().lines();
    if lines.next() != Some("#EXTM3U") || lines.next_back() != Some("#EXT-X-ENDLIST") {
        return Err("incomplete publisher playlist".into());
    }
    let mut paths = std::collections::HashSet::new();
    let mut segments = Vec::new();
    let mut pending = None;
    let mut seconds = 0.0;
    for line in lines.filter(|line| !line.is_empty()) {
        if segments.is_empty()
            && pending.is_none()
            && [
                "#EXT-X-VERSION:",
                "#EXT-X-TARGETDURATION:",
                "#EXT-X-MEDIA-SEQUENCE:",
            ]
            .iter()
            .any(|prefix| {
                line.strip_prefix(prefix)
                    .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
            })
        {
            continue;
        }
        if line.starts_with('#') {
            if pending.is_some() {
                return Err("missing segment URL".into());
            }
            let (length, _) = line
                .strip_prefix("#EXTINF:")
                .and_then(|line| line.split_once(','))
                .ok_or("unsupported playlist tag")?;
            if !length.split_once('.').map_or_else(
                || decimal_digits(length),
                |(whole, fraction)| decimal_digits(whole) && decimal_digits(fraction),
            ) {
                return Err("invalid segment duration".into());
            }
            let time: f64 = length.parse().map_err(|_| "invalid segment duration")?;
            if !time.is_finite() || time <= 0.0 {
                return Err("invalid segment duration".into());
            }
            pending = Some(time);
            continue;
        }
        if segments.len() >= 512 || line.bytes().any(|b| b <= 32 || b == 127 || b == b'\\') {
            return Err("invalid segment URL".into());
        }
        let uri = playlist.join(line).map_err(|_| "invalid segment URL")?;
        public_media_url(uri.as_str(), ".ts").ok_or("unsafe segment URL")?;
        if !paths.insert(uri.path().to_owned()) {
            return Err("duplicate media segment".into());
        }
        let duration = pending.take().ok_or("missing segment duration")?;
        seconds += duration;
        segments.push(PublisherSegment {
            url: uri.to_string(),
            seconds: duration,
        });
    }
    if pending.is_some()
        || segments.is_empty()
        || (seconds * 1000.0 - f64::from(duration_ms)).abs() > 1000.0
    {
        return Err("publisher playlist duration".into());
    }
    Ok(segments)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn publisher_pages_accept_both_public_locales() {
        assert!(
            publisher_page_url("https://www.flickreels.net/playlist/title/16829/episode-1")
                .is_some()
        );
        assert!(
            publisher_page_url("https://www.flickreels.net/tc/playlist/劇目/15266/episode-2")
                .is_some()
        );
        assert!(publisher_page_url("https://www.flickreels.net/detail/title/16829").is_none());
    }

    #[test]
    fn public_hls_validates_duration_and_segment_origin() {
        let playlist = "https://zshipricf.farsunpteltd.net/playlet-hls/episode.m3u8?token=playlist";
        let manifest = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:10.000000,\nfirst.ts?token=first\n#EXTINF:5.480000,\nsecond.ts?token=second\n#EXT-X-ENDLIST\n";
        let parse =
            |text: String, duration| parse_publisher_segments(text, playlist.into(), duration);
        assert_eq!(
            parse(manifest.into(), 15480).unwrap(),
            [
                PublisherSegment {
                    url: "https://zshipricf.farsunpteltd.net/playlet-hls/first.ts?token=first"
                        .into(),
                    seconds: 10.0
                },
                PublisherSegment {
                    url: "https://zshipricf.farsunpteltd.net/playlet-hls/second.ts?token=second"
                        .into(),
                    seconds: 5.48
                },
            ]
        );
        assert!(parse(manifest.into(), 120000).is_err());
        for (old, new) in [
            ("#EXT-X-ENDLIST", ""),
            ("#EXTINF:5.480000,\n", ""),
            ("second.ts", "first.ts"),
            ("second.ts", "https://example.org/second.ts"),
            ("second.ts", "../second.ts"),
            ("second.ts", "second.m3u8"),
            ("#EXTINF:5.480000,", "#EXT-X-KEY:METHOD=AES-128"),
        ] {
            assert!(parse(manifest.replacen(old, new, 1), 15480).is_err());
        }
        let page = format!(
            r#"<SCRIPT TYPE='application/ld+json'>{{"@type":"VideoObject","name":"第  1 集","contentUrl":"{playlist}","duration":"PT15S"}}</SCRIPT>"#
        );
        assert_eq!(
            parse_publisher_playlist(page.clone(), "第 1 集".into(), 15480).unwrap(),
            playlist
        );
        assert!(parse_publisher_playlist(page, "第 2 集".into(), 15480).is_err());
    }

    #[test]
    fn search_history_promotes_deduplicates_and_deletes() {
        let history = (1..=10).map(|i| format!("剧{i}")).collect();
        let next = update_search_history(history, SearchHistoryAction::Add, "新剧".into());
        assert_eq!(next.len(), 10);
        assert_eq!(next[0], "新剧");
        assert_eq!(next[9], "剧9");
        let next = update_search_history(next, SearchHistoryAction::Add, " 剧3 ".into());
        assert_eq!(next[0], "剧3");
        assert_eq!(next.iter().filter(|entry| *entry == "剧3").count(), 1);
        let next = update_search_history(next, SearchHistoryAction::Remove, "剧3".into());
        assert!(next.iter().all(|entry| entry != "剧3"));
        assert!(update_search_history(next, SearchHistoryAction::Clear, String::new()).is_empty());
    }

    #[test]
    fn timed_comments_are_sorted_and_validate_text() {
        let cues = parse_danmaku(
            r#"[{"time_ms":2500,"text":" 后 "},{"time_ms":1000,"text":"先"}]"#.into(),
        )
        .unwrap();
        assert_eq!(cues[0].time_ms, 1000);
        assert_eq!(cues[1].text, "后");
        assert!(parse_danmaku(r#"[{"time_ms":10,"text":"\n"}]"#.into()).is_err());
        assert!(parse_danmaku(r#"[{"time_ms":-1,"text":"内容"}]"#.into()).is_err());
    }
}
