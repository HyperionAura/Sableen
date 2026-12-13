//! Anonymous device registration and playback resolution.

use super::playback::{self, MAX_MEDIA};
use super::profile::Profile;
use super::sign;
use super::spade;
use super::tt;
use crate::api::hongguo::HongguoMedia;
use crate::api::library::valid_address;
use crate::http::{RangeRedirect, api_clients, can_try_mirror, request_range, routed_clients_with};
use courierust::courierust_body::Body;
use courierust::courierust_http::header::HeaderName;
use courierust::courierust_http::response::Response;
use flate2::Compression;
use flate2::read::MultiGzDecoder;
use flate2::write::GzEncoder;
use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

const API_ORIGIN: &str = "https://api5-normal-sinfonlinea.fqnovel.com";
const REGISTER_ORIGIN: &str = "https://log5-applog-lq.fqnovel.com";
const PLAYBACK_PATH: &str = "/novel/player/multi_video_model/player/v1";
const SERIES_PATH: &str = "/novel/player/video_detail/v1/";
const REGISTER_PATH: &str = "/service/2/device_register/";
const MAX_API_BODY: usize = 8 << 20;
const DEVICE_ATTEMPTS: usize = 3;

struct Pending {
    url: String,
    backup_url: Option<String>,
    size: u32,
    key: Option<Zeroizing<[u8; 16]>>,
    created: Instant,
}

static PENDING: LazyLock<Mutex<HashMap<String, Pending>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[derive(Clone, Debug)]
pub struct SeriesEpisode {
    pub id: String,
    pub number: u32,
    pub title: String,
    pub duration_ms: u32,
    pub playable: bool,
}

pub struct SeriesInfo {
    pub profile: Profile,
    pub id: String,
    pub title: String,
    pub episode_count: u32,
    pub episodes: Vec<SeriesEpisode>,
}

/// Resolves one episode and keeps the derived key in Rust.
///
/// An empty playback body or a device-rejection status rotates the anonymous
/// installation, up to two fresh devices. A malformed model or a transport
/// failure is returned immediately; repeating it would only spend identities.
fn resolve(
    profile_json: &str,
    episode_id: &str,
    route: &str,
) -> Result<(Profile, playback::Playback), String> {
    if !(4..=25).contains(&episode_id.len()) || !episode_id.bytes().all(|b| b.is_ascii_digit()) {
        return Err("invalid Hongguo episode id".into());
    }
    let mut profile = Profile::from_json(profile_json)?;
    let mut last = String::new();
    for attempt in 0..DEVICE_ATTEMPTS {
        if !profile.registered() || profile.ttreq.is_empty() {
            register(&mut profile, route)?;
        }
        match playback(&profile, episode_id, route) {
            Ok(raw) => return Ok((profile, playback::parse(&raw, episode_id)?)),
            Err(Failure::Other(error)) => return Err(error),
            Err(Failure::Empty) if attempt + 1 < DEVICE_ATTEMPTS => {
                last = "the service returned an empty playback model".into();
                reset(&mut profile)?;
            }
            Err(Failure::Rejected) if attempt + 1 < DEVICE_ATTEMPTS => {
                last = "the service rejected the anonymous device".into();
                reset(&mut profile)?;
            }
            Err(Failure::Empty) => {
                return Err(last_or(
                    &last,
                    "the service returned an empty playback model",
                ));
            }
            Err(Failure::Rejected) => {
                return Err(last_or(&last, "the service rejected the anonymous device"));
            }
        }
    }
    Err(last_or(&last, "Hongguo playback is unavailable"))
}

/// Loads a complete episode list through the anonymous player detail API.
/// This is the source of truth for titles whose local catalogs only carry
/// guest page keys. A successful call returns the refreshed profile so the
/// caller can persist the same guest installation.
pub fn series(profile_json: &str, series_id: &str, route: &str) -> Result<SeriesInfo, String> {
    if !(4..=30).contains(&series_id.len()) || !series_id.bytes().all(|b| b.is_ascii_digit()) {
        return Err("invalid Hongguo series id".into());
    }
    let mut profile = Profile::from_json(profile_json)?;
    let mut last = String::new();
    for attempt in 0..DEVICE_ATTEMPTS {
        if !profile.registered() || profile.ttreq.is_empty() {
            register(&mut profile, route)?;
        }
        match series_request(&profile, series_id, route) {
            Ok(raw) => {
                let parsed = parse_series(&raw, series_id)?;
                return Ok(SeriesInfo {
                    profile,
                    id: parsed.id,
                    title: parsed.title,
                    episode_count: parsed.episode_count,
                    episodes: parsed.episodes,
                });
            }
            Err(Failure::Other(error)) => return Err(error),
            Err(Failure::Empty) if attempt + 1 < DEVICE_ATTEMPTS => {
                last = "the service returned an empty series model".into();
                reset(&mut profile)?;
            }
            Err(Failure::Rejected) if attempt + 1 < DEVICE_ATTEMPTS => {
                last = "the service rejected the anonymous device".into();
                reset(&mut profile)?;
            }
            Err(Failure::Empty) => {
                return Err(last_or(&last, "the service returned an empty series model"));
            }
            Err(Failure::Rejected) => {
                return Err(last_or(&last, "the service rejected the anonymous device"));
            }
        }
    }
    Err(last_or(&last, "Hongguo series is unavailable"))
}

struct ParsedSeries {
    id: String,
    title: String,
    episode_count: u32,
    episodes: Vec<SeriesEpisode>,
}

fn series_body(series_id: &str) -> String {
    format!(
        r#"{{"series_id":"{series_id}","biz_param":{{"caller_scene":"single_col","detail_page_version":0,"from_video_id":"","need_all_video_definition":false,"need_mp4_align":false,"source":4,"video_id_type":1}}}}"#
    )
}

fn series_request(
    profile: &Profile,
    series_id: &str,
    route: &str,
) -> Result<Zeroizing<Vec<u8>>, Failure> {
    let body = series_body(series_id);
    let now = tt::now_millis();
    let signed = sign::sign_standard(profile, sign::device_pairs(profile), body.as_bytes(), now)
        .map_err(Failure::Other)?;
    let url = format!("{API_ORIGIN}{SERIES_PATH}?{}", signed.query);
    let mut headers = signed.headers;
    headers.push(("User-Agent".into(), sign::standard_user_agent(profile)));
    headers.push(("Accept".into(), "application/json".into()));
    headers.push(("x-xs-from-web".into(), "0".into()));
    headers.push(("x-ss-dp".into(), "8662".into()));
    headers.push(("lc".into(), "101".into()));
    headers.push((
        "x-reading-request".into(),
        reading_request(tt::now_millis()),
    ));
    headers.push(("x-tt-request-tag".into(), "t=0;n=0".into()));
    headers.push(("sdk-version".into(), "2".into()));
    headers.push(("passport-sdk-version".into(), "50561".into()));
    headers.push(("x-vc-bdturing-sdk-version".into(), "3.7.2.cn".into()));
    headers.push(("x-ss-req-ticket".into(), ticket(&signed.query)));
    if !profile.ttreq.is_empty() {
        headers.push(("Cookie".into(), profile.cookie_header()));
    }
    headers.push(("cache-control".into(), "no-store".into()));

    let mut error = String::from("no supported system proxy route");
    for client in api_clients(route, MAX_API_BODY) {
        let mut request = client.request(&url, courierust::courierust_http::method::Method::POST);
        for (name, value) in &headers {
            let name = HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| Failure::Other("invalid Hongguo request header".into()))?;
            request = request.header(name, value.clone());
        }
        match request.body(body.clone()).send() {
            Ok(response) => {
                let status = response.status.as_u16();
                if matches!(status, 429 | 500..=599) {
                    error = format!("Hongguo series HTTP {status}");
                    continue;
                }
                if !(200..300).contains(&status) {
                    return Err(Failure::Other(format!("Hongguo series HTTP {status}")));
                }
                let raw = decode(response, MAX_API_BODY).map_err(Failure::Other)?;
                if raw.iter().all(u8::is_ascii_whitespace) {
                    return Err(Failure::Empty);
                }
                if playback::device_rejected(&raw) {
                    return Err(Failure::Rejected);
                }
                return Ok(Zeroizing::new(raw));
            }
            Err(value) => error = format!("series request failed ({:?})", value.kind),
        }
    }
    Err(Failure::Other(error))
}

fn ticket(query: &str) -> String {
    query
        .split('&')
        .find_map(|pair| pair.strip_prefix("_rticket="))
        .unwrap_or_default()
        .to_owned()
}

fn parse_series(raw: &[u8], requested: &str) -> Result<ParsedSeries, String> {
    let envelope: nextjson::Value =
        nextjson::nextdecode(raw).map_err(|_| "series response is not JSON")?;
    if let Some(code) = envelope.get("code") {
        let code = match code {
            nextjson::Value::String(text) => text.trim().to_owned(),
            value => value
                .as_i64()
                .map(|number| number.to_string())
                .or_else(|| value.as_u64().map(|number| number.to_string()))
                .unwrap_or_default(),
        };
        if !code.is_empty() && code != "0" {
            return Err(format!("series service code {code}"));
        }
    }
    let data = envelope
        .get("data")
        .and_then(|value| value.get("video_data"))
        .ok_or("series response has no video data")?;
    let id = data
        .get("series_id_str")
        .and_then(value_text)
        .or_else(|| data.get("series_id").and_then(value_text))
        .unwrap_or_else(|| requested.to_owned());
    if id != requested {
        return Err("series response id does not match the request".into());
    }
    let title = data
        .get("series_title")
        .and_then(nextjson::Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_owned();
    let intro = data
        .get("series_intro")
        .and_then(nextjson::Value::as_str)
        .unwrap_or_default()
        .trim();
    let count = data
        .get("episode_cnt")
        .and_then(number_value)
        .and_then(|value| u32::try_from(value).ok())
        .unwrap_or(0);
    let list = data
        .get("video_list")
        .and_then(nextjson::Value::as_array)
        .ok_or("series response has no episode list")?;
    let mut shared: Option<&str> = None;
    let mut shared_title = list.len() > 1;
    for item in list {
        let candidate = item
            .get("title")
            .and_then(nextjson::Value::as_str)
            .map(str::trim)
            .unwrap_or_default();
        if let Some(first) = shared {
            if candidate != first {
                shared_title = false;
                break;
            }
        } else {
            shared = Some(candidate);
        }
    }
    let mut episodes = Vec::with_capacity(list.len());
    let mut ids = std::collections::HashSet::new();
    for item in list {
        let Some(id) = item.get("vid").and_then(value_text) else {
            continue;
        };
        if !(4..=30).contains(&id.len()) || !id.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let number = item
            .get("vid_index")
            .and_then(number_value)
            .and_then(|value| u32::try_from(value).ok())
            .unwrap_or(0);
        if number == 0 || !ids.insert(id.clone()) {
            continue;
        }
        let raw_title = item
            .get("title")
            .and_then(nextjson::Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_owned();
        let duration_ms = item
            .get("duration")
            .and_then(number_value)
            .and_then(|value| u32::try_from(value).ok())
            .unwrap_or(0)
            .saturating_mul(1000);
        let playable = item.get("disable_play").and_then(nextjson::Value::as_bool) != Some(true);
        let generated = raw_title.is_empty()
            || raw_title == intro
            || (shared_title && shared == Some(raw_title.as_str()));
        episodes.push(SeriesEpisode {
            id,
            number,
            title: if generated {
                format!("第{number}集")
            } else {
                raw_title
            },
            duration_ms,
            playable,
        });
    }
    episodes.sort_by_key(|episode| episode.number);
    if episodes.is_empty() {
        return Err("series response contains no playable episode records".into());
    }
    Ok(ParsedSeries {
        id,
        title: if title.is_empty() {
            requested.to_owned()
        } else {
            title
        },
        episode_count: count.max(episodes.len() as u32),
        episodes,
    })
}

fn value_text(value: &nextjson::Value) -> Option<String> {
    value
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            value
                .as_u64()
                .map(|number| number.to_string())
                .or_else(|| value.as_i64().map(|number| number.to_string()))
        })
}

fn number_value(value: &nextjson::Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
}

pub(super) fn reset(profile: &mut Profile) -> Result<(), String> {
    let device = profile.device.clone();
    *profile = Profile::new()?;
    profile.device = device;
    std::thread::sleep(Duration::from_millis(300));
    Ok(())
}

fn last_or(last: &str, fallback: &str) -> String {
    if last.is_empty() {
        fallback.into()
    } else {
        last.into()
    }
}

pub(super) fn register(profile: &mut Profile, route: &str) -> Result<(), String> {
    let now = tt::now_millis();
    let body = tt::body(profile, now)?;
    let url = format!(
        "{REGISTER_ORIGIN}{REGISTER_PATH}?req_id={}&tt_data=a",
        profile.req_id
    );
    let user_agent = format!(
        "com.phoenix.read/{} (Linux; U; Android {}; zh_CN; {}; Build/{}; Cronet/TTNetVersion:8d40f833 2026-03-03 QuicVersion:21ac1950 2025-11-18)",
        tt::VERSION_CODE,
        profile.device.os_version,
        profile.device.model,
        profile.device.build
    );
    let stub = tt::content_md5(&body);
    let mut response = None;
    let mut error = String::from("no supported system proxy route");
    for client in routed_clients_with(route, tt::MAX_REGISTRATION_BODY, Duration::from_secs(10)) {
        let request = client
            .request(&url, courierust::courierust_http::method::Method::POST)
            .header("User-Agent", user_agent.clone())
            .header("Accept", "application/json; charset=utf-8")
            .header("Content-Type", "application/octet-stream;tt-data=a")
            .header("log-encode-type", "gzip")
            .header("sdk-version", "2")
            .header("passport-sdk-version", "5051452")
            .header("x-vc-bdturing-sdk-version", "4.0.3.cn")
            .header("x-ss-dp", "8662")
            .header("X-SS-STUB", stub.clone())
            .header("cache-control", "no-store")
            .body(body.clone());
        match request.send() {
            Ok(value) if matches!(value.status.as_u16(), 429 | 500..=599) => {
                error = format!("anonymous registration HTTP {}", value.status.as_u16());
            }
            Ok(value) => {
                response = Some(value);
                break;
            }
            Err(value) => error = format!("registration request failed ({:?})", value.kind),
        }
    }
    let response = response.ok_or(error)?;
    let status = response.status.as_u16();
    let cookies = cookies(&response);
    if !(200..300).contains(&status) {
        return Err(format!("anonymous registration HTTP {status}"));
    }
    let raw = decode(response, tt::MAX_REGISTRATION_BODY)?;
    let registered = tt::parse_registration(&raw)?;
    profile.device_id = registered.device_id;
    profile.install_id = registered.install_id;
    let cookie_required = cookies.saw_cookie;
    if let Some(value) = cookies.ttreq {
        profile.ttreq = value;
    }
    if let Some(value) = cookies.store_region {
        profile.store_region = value;
    }
    if let Some(value) = cookies.store_region_src {
        profile.store_region_src = value;
    }
    profile.validate()?;
    if !profile.registered() {
        return Err("anonymous registration returned no guest identity".into());
    }
    if cookie_required && profile.ttreq.is_empty() {
        return Err("anonymous registration returned cookies without a guest ticket".into());
    }
    Ok(())
}

struct Cookies {
    saw_cookie: bool,
    ttreq: Option<String>,
    store_region: Option<String>,
    store_region_src: Option<String>,
}

fn cookies(response: &Response<Body>) -> Cookies {
    let mut result = Cookies {
        saw_cookie: false,
        ttreq: None,
        store_region: None,
        store_region_src: None,
    };
    for value in response.headers.get_all("set-cookie") {
        let Ok(text) = value.to_str() else {
            continue;
        };
        let Some(pair) = text.split(';').next() else {
            continue;
        };
        let Some((name, value)) = pair.split_once('=') else {
            continue;
        };
        let value = value.trim();
        if value.is_empty()
            || value.len() > 4096
            || value.chars().any(|c| c.is_control() || c == ';')
        {
            continue;
        }
        result.saw_cookie = true;
        match name.trim().to_ascii_lowercase().as_str() {
            "ttreq" => result.ttreq = Some(value.to_owned()),
            "store-region" => result.store_region = Some(value.to_owned()),
            "store-region-src" => result.store_region_src = Some(value.to_owned()),
            _ => {}
        }
    }
    result
}

#[derive(Debug)]
enum Failure {
    Empty,
    Rejected,
    Other(String),
}

fn playback(
    profile: &Profile,
    episode_id: &str,
    route: &str,
) -> Result<Zeroizing<Vec<u8>>, Failure> {
    let body = playback_body(episode_id).map_err(Failure::Other)?;
    let now = tt::now_millis();
    let signed = sign::sign(profile, &body, now).map_err(Failure::Other)?;
    let url = format!("{API_ORIGIN}{PLAYBACK_PATH}?{}", signed.query);
    let mut headers = signed.headers;
    headers.push(("User-Agent".into(), sign::user_agent(profile)));
    headers.push((
        "Accept".into(),
        "application/json; charset=utf-8,application/x-protobuf".into(),
    ));
    headers.push(("x-xs-from-web".into(), "0".into()));
    headers.push(("Content-Encoding".into(), "gzip".into()));
    headers.push(("x-ss-dp".into(), "8662".into()));
    headers.push(("lc".into(), "101".into()));
    headers.push((
        "x-reading-request".into(),
        reading_request(tt::now_millis()),
    ));
    if !profile.ttreq.is_empty() {
        headers.push(("Cookie".into(), profile.cookie_header()));
    }
    headers.push(("cache-control".into(), "no-store".into()));

    let mut error = String::from("no supported system proxy route");
    for client in api_clients(route, MAX_API_BODY) {
        let mut request = client.request(&url, courierust::courierust_http::method::Method::POST);
        for (name, value) in &headers {
            let name = HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| Failure::Other("invalid Hongguo request header".into()))?;
            request = request.header(name, value.clone());
        }
        match request.body(body.clone()).send() {
            Ok(response) => {
                let status = response.status.as_u16();
                if matches!(status, 429 | 500..=599) {
                    error = format!("Hongguo playback HTTP {status}");
                    continue;
                }
                if !(200..300).contains(&status) {
                    return Err(Failure::Other(format!("Hongguo playback HTTP {status}")));
                }
                let raw = decode(response, MAX_API_BODY).map_err(Failure::Other)?;
                if raw.iter().all(u8::is_ascii_whitespace) {
                    return Err(Failure::Empty);
                }
                if playback::device_rejected(&raw) {
                    return Err(Failure::Rejected);
                }
                return Ok(Zeroizing::new(raw));
            }
            Err(value) => error = format!("playback request failed ({:?})", value.kind),
        }
    }
    Err(Failure::Other(error))
}

fn playback_body(episode_id: &str) -> Result<Vec<u8>, String> {
    let json = format!(
        r#"{{"biz_param":{{"detail_page_version":0,"device_level":1,"disable_digg_stat":false,"disable_video_relate_book":false,"need_all_video_definition":true,"need_mp4_align":false,"use_os_player":false,"use_server_dns":false,"video_platform":1024}},"mixed_video_id_map":{{"1004":["{episode_id}"]}},"dr_scene":"player"}}"#
    );
    let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
    encoder
        .write_all(json.as_bytes())
        .map_err(|_| "playback body compression failed")?;
    encoder
        .finish()
        .map_err(|_| "playback body compression failed".to_owned())
}

pub(super) fn decode(response: Response<Body>, limit: usize) -> Result<Vec<u8>, String> {
    let gzip = match response.headers.get("content-encoding") {
        None => false,
        Some(header) => match header.to_str() {
            Ok(value) if value.eq_ignore_ascii_case("identity") => false,
            Ok(value) if value.eq_ignore_ascii_case("gzip") => true,
            _ => return Err("unsupported service response encoding".into()),
        },
    };
    let body = response
        .body
        .collect_limited(limit)
        .map_err(|_| "invalid or oversized service response")?
        .into_vec();
    if !gzip {
        return Ok(body);
    }
    let mut decoder = MultiGzDecoder::new(body.as_slice()).take(limit as u64 + 1);
    let mut out = Vec::new();
    decoder
        .read_to_end(&mut out)
        .map_err(|_| "invalid gzip response")?;
    if out.len() > limit {
        return Err("oversized gzip response".into());
    }
    Ok(out)
}

fn reading_request(now: i64) -> String {
    let mut bytes = [0u8; 4];
    let random = if getrandom::fill(&mut bytes).is_ok() {
        u32::from_le_bytes(bytes) & 0x7fff_ffff
    } else {
        0
    };
    format!("{now}-{random}")
}

fn size(url: &str, route: &str) -> io::Result<u32> {
    if !valid_address(url) {
        return Err(io::Error::other(
            "resolved media URL is not a public HTTPS address",
        ));
    }
    let mut last = None;
    for client in routed_clients_with(route, 64 << 10, Duration::from_secs(10)) {
        let response = match request_range(&client, url, "0-0", None) {
            Ok(response) => response,
            Err(error) if can_try_mirror(&error) => {
                last = Some(error);
                continue;
            }
            Err(error) => return Err(error),
        };
        return response
            .headers
            .get("content-range")
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.strip_prefix("bytes 0-0/"))
            .and_then(|total| total.parse::<u32>().ok())
            .filter(|total| (1..=MAX_MEDIA).contains(total))
            .ok_or_else(|| io::Error::other("invalid media size probe Content-Range"));
    }
    Err(last.unwrap_or_else(|| io::Error::other("no supported system proxy route")))
}

fn store_pending(pending: Pending) -> Result<String, String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|_| "secure random unavailable")?;
    let token = hex::encode(bytes);
    let mut sessions = PENDING
        .lock()
        .map_err(|_| "Hongguo session lock poisoned")?;
    sessions.retain(|_, value| value.created.elapsed() < Duration::from_secs(120));
    sessions.insert(token.clone(), pending);
    Ok(token)
}

pub struct Prepared {
    pub token: String,
    pub profile_json: String,
    pub stream_url: String,
    pub size: u32,
    pub duration_ms: u32,
    pub encrypted: bool,
    pub qualities: Vec<(u32, u32)>,
    pub selected: u32,
}

pub fn prepare(
    profile_json: &str,
    episode_id: &str,
    route: &str,
    preferred: u32,
) -> Result<Prepared, String> {
    let (profile, model) = resolve(profile_json, episode_id, route)?;
    let duration_ms = model.duration_ms;
    let mut streams = model.playable();
    let index = playback::select(&streams, preferred)
        .ok_or("no playable Hongguo representation for this client")?;
    let qualities = streams
        .iter()
        .filter(|s| s.short_edge() > 0)
        .map(|s| (s.width, s.height))
        .collect();
    let stream = streams.swap_remove(index);
    let selected = stream.short_edge();
    let profile_json = profile.to_json()?;
    let stream_url = stream.url;
    let size = stream.size;
    let encrypted = stream.encrypted;
    let token = store_pending(Pending {
        url: stream_url.clone(),
        backup_url: stream.backup_url,
        size,
        key: if encrypted {
            Some(spade::derive(stream.key_material.as_str())?)
        } else {
            None
        },
        created: Instant::now(),
    })?;
    Ok(Prepared {
        token,
        profile_json,
        stream_url,
        size,
        duration_ms,
        encrypted,
        qualities,
        selected,
    })
}

/// Consume the token before network I/O. Each origin can dispatch to its CDN
/// once. Changing hosts requires a fresh proxy lookup and preserves the TTL.
pub fn start(token: &str, route: &str) -> Result<HongguoMedia, String> {
    let pending = {
        let mut sessions = PENDING
            .lock()
            .map_err(|_| "Hongguo session lock poisoned")?;
        sessions.remove(token)
    }
    .ok_or("Hongguo playback session expired or was already started")?;
    if pending.created.elapsed() > Duration::from_secs(120) {
        return Err("Hongguo playback session expired".into());
    }
    let Some(key) = pending.key.as_ref() else {
        return Ok(HongguoMedia {
            url: pending.url,
            retry_token: None,
        });
    };
    let bytes = match pending.size {
        0 => size(&pending.url, route),
        1..=MAX_MEDIA => Ok(pending.size),
        _ => return Err("media size is outside the supported range".into()),
    };
    match bytes.and_then(|size| crate::cenc::open_with_key(pending.url, size, key, route)) {
        Ok(url) => Ok(HongguoMedia {
            url,
            retry_token: None,
        }),
        Err(error) => {
            let (url, backup_url) = if can_try_mirror(&error) {
                (pending.backup_url.ok_or_else(|| error.to_string())?, None)
            } else {
                let RangeRedirect(url) = error
                    .downcast::<RangeRedirect>()
                    .map_err(|e| e.to_string())?;
                (url, pending.backup_url)
            };
            let retry_token = store_pending(Pending {
                url: url.clone(),
                backup_url,
                ..pending
            })?;
            Ok(HongguoMedia {
                url,
                retry_token: Some(retry_token),
            })
        }
    }
}

pub fn discard(token: &str) {
    if let Ok(mut sessions) = PENDING.lock() {
        sessions.remove(token);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_disconnected_origin_can_hand_off_once_without_renewing_the_session() {
        let proxy = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let route = format!("PROXY {}", proxy.local_addr().unwrap());
        drop(proxy);
        let created = Instant::now();
        let mirror = "https://mirror.example/episode";
        let token = store_pending(Pending {
            url: "https://origin.example/episode".into(),
            backup_url: Some(mirror.into()),
            size: 4096,
            key: Some(Zeroizing::new([0; 16])),
            created,
        })
        .unwrap();
        let next = start(&token, &route).unwrap();
        assert_eq!(next.url, mirror);
        let retry = next.retry_token.unwrap();
        assert_ne!(token, retry);
        assert!(start(&token, &route).is_err());
        assert_eq!(PENDING.lock().unwrap()[&retry].created, created);
        assert!(start(&retry, &route).is_err());
        assert!(!PENDING.lock().unwrap().contains_key(&retry));
    }

    #[test]
    fn series_replaces_synopsis_titles_with_episode_numbers() {
        let raw = br#"{"code":"0","data":{"video_data":{
          "series_id":"7706110640078736408",
          "series_title":"Test series",
          "series_intro":"The same synopsis on every row",
          "episode_cnt":3,
          "video_list":[
            {"vid":"7706112726304558105","vid_index":1,"duration":12,"title":"The same synopsis on every row"},
            {"vid":"7706112723335007257","vid_index":2,"duration":13,"title":"The same synopsis on every row"},
            {"vid":"7706112299437657113","vid_index":3,"duration":14,"title":"The same synopsis on every row"}
          ]
        }}}"#;
        let parsed = parse_series(raw, "7706110640078736408").unwrap();
        assert_eq!(
            parsed
                .episodes
                .iter()
                .map(|e| e.title.as_str())
                .collect::<Vec<_>>(),
            ["第1集", "第2集", "第3集"]
        );
        assert_eq!(parsed.episodes[2].duration_ms, 14000);
    }

    #[test]
    #[ignore = "live Hongguo API; requires network access"]
    fn live_series_detail_returns_episode_ids() {
        let mut profile = Profile::new().unwrap();
        register(&mut profile, "DIRECT").unwrap();
        let raw = series_request(&profile, "7706110640078736408", "DIRECT").unwrap();
        let parsed = parse_series(&raw, "7706110640078736408").unwrap();
        println!(
            "series={} title={} count={} listed={} first={:?} first_title={:?}",
            parsed.id,
            parsed.title,
            parsed.episode_count,
            parsed.episodes.len(),
            parsed
                .episodes
                .first()
                .map(|e| (e.number, e.id.as_str()))
                .unwrap_or((0, "")),
            parsed
                .episodes
                .first()
                .map(|e| e.title.as_str())
                .unwrap_or("")
        );
        assert!(parsed.episodes.len() > 3);
        assert!(parsed.episodes.iter().all(|e| e.id.len() >= 4));
        assert_eq!(parsed.episodes[0].title, "第1集");
        assert!(
            parsed
                .episodes
                .iter()
                .all(|e| e.title.starts_with('第') && e.title.ends_with('集'))
        );
    }

    #[test]
    fn reset_rotates_the_installation_and_keeps_the_phone() {
        let mut profile = Profile::new().unwrap();
        let old_cdid = profile.cdid.clone();
        let model = profile.device.model.clone();
        reset(&mut profile).unwrap();
        assert_ne!(profile.cdid, old_cdid);
        assert_eq!(profile.device.model, model);
        assert!(!profile.registered());
    }

    #[test]
    fn gzip_response_checks_the_decoded_length_and_trailer() {
        let plain = [b'x'; 256];
        let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
        encoder.write_all(&plain).unwrap();
        let compressed = encoder.finish().unwrap();
        let response = |data: &[u8]| {
            let mut response = Response::with_status(200.into());
            response
                .headers
                .insert("content-encoding".into(), "gzip".into());
            response.body = data.to_vec().into();
            response
        };
        assert_eq!(decode(response(&compressed), plain.len()).unwrap(), plain);
        assert!(decode(response(&compressed), plain.len() - 1).is_err());
        assert!(decode(response(&compressed.repeat(2)), plain.len()).is_err());
        assert!(decode(response(&compressed[..compressed.len() - 1]), plain.len()).is_err());
    }
}
