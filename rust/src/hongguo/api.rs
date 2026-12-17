//! Anonymous device registration and playback resolution.

use super::cooldown::{Cooldown, DeviceCooldown};
use super::playback::{self, MAX_MEDIA};
use super::profile::Profile;
use super::sign;
use super::spade;
use super::tt;
use crate::api::discovery::fetch_public_episode_list;
use crate::api::hongguo::HongguoMedia;
use crate::api::library::valid_address;
use crate::http::{
    RangeRedirect, RangeRequest, api_clients, can_try_mirror, request_range, routed_clients_with,
};
use courierust::courierust_body::Body;
use courierust::courierust_http::header::HeaderName;
use courierust::courierust_http::response::Response;
use flate2::read::MultiGzDecoder;
use nextjson::Value;
use std::collections::{HashMap, HashSet};
use std::io::{self, Read};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};
use zeroize::Zeroizing;

const API_ORIGIN: &str = "https://api5-normal-sinfonlinea.fqnovel.com";
const REGISTER_ORIGIN: &str = "https://log5-applog-lq.fqnovel.com";
const TAB_ORIGINS: [&str; 3] = [
    "https://api5-normal-sinfonlineb.fqnovel.com",
    "https://api5-normal-hl.fqnovel.com",
    "https://api5-normal-lf.fqnovel.com",
];
const TAB_PATH: &str = "/reading/bookapi/video_tab/multi_video_model/v1/";
const SERIES_PATH: &str = "/novel/player/video_detail/v1/";
const REGISTER_PATH: &str = "/service/2/device_register/";
const MAX_API_BODY: usize = 8 << 20;
const MAX_EPISODES: u32 = 2000;
static PLAYBACK_COOLDOWN: DeviceCooldown = DeviceCooldown::new();
static SERIES_COOLDOWN: Cooldown = Cooldown::new();
static REGISTRATION_COOLDOWN: Cooldown = Cooldown::new();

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
    pub profile_json: String,
    pub id: String,
    pub title: String,
    pub episode_count: u32,
    pub episodes: Vec<SeriesEpisode>,
}

fn resolve(
    profile_json: &str,
    episode_id: &str,
    route: &str,
) -> Result<(Profile, playback::Playback), String> {
    if !valid_id(episode_id) {
        return Err("invalid Hongguo episode id".into());
    }
    let profile = guest_profile(profile_json, route)?;
    let device = device_key(&profile);
    PLAYBACK_COOLDOWN.check(&device)?;
    let model = playback(&profile, &device, episode_id, route)?;
    Ok((profile, model))
}

/// Loads a complete numeric episode list from the website or the App detail API.
pub fn series(profile_json: &str, series_id: &str, route: &str) -> Result<SeriesInfo, String> {
    load_series(profile_json, series_id, fetch_public_episode_list, || {
        SERIES_COOLDOWN.check()?;
        let profile = guest_profile(profile_json, route)?;
        let raw = retry_series_response(&profile, &SERIES_COOLDOWN, |profile| {
            series_request(profile, series_id, route)
        })?;
        Ok((parse_series(&raw, series_id)?, profile.to_json()?))
    })
}

fn load_series(
    profile_json: &str,
    series_id: &str,
    public: impl FnOnce(&str) -> Result<(String, Vec<String>), String>,
    app: impl FnOnce() -> Result<(ParsedSeries, String), String>,
) -> Result<SeriesInfo, String> {
    if !valid_id(series_id) {
        return Err("invalid Hongguo series id".into());
    }
    let (title, episodes, profile_json) = match public(series_id) {
        Ok((title, ids)) => {
            let episodes = ids
                .into_iter()
                .enumerate()
                .map(|(index, id)| {
                    let number = index as u32 + 1;
                    SeriesEpisode {
                        id,
                        number,
                        title: format!("第{number}集"),
                        duration_ms: 0,
                        playable: true,
                    }
                })
                .collect();
            (title, episodes, profile_json.to_owned())
        }
        Err(_) => {
            let (parsed, profile_json) = app()?;
            (parsed.title, parsed.episodes, profile_json)
        }
    };
    Ok(SeriesInfo {
        profile_json,
        id: series_id.to_owned(),
        title,
        episode_count: episodes.len() as u32,
        episodes,
    })
}

struct ParsedSeries {
    title: String,
    episodes: Vec<SeriesEpisode>,
}

fn retry_series_response<T>(
    profile: &Profile,
    cooldown: &Cooldown,
    mut request: impl FnMut(&Profile) -> Result<T, Failure>,
) -> Result<T, String> {
    cooldown.check()?;
    let result = match request(profile) {
        Err(Failure::Empty) => {
            cooldown.check()?;
            request(profile)
        }
        response => response,
    };
    match result {
        Ok(raw) => Ok(raw),
        Err(Failure::Other(error)) => Err(error),
        Err(Failure::Empty) => {
            cooldown.open()?;
            Err("EMPTY_RESPONSE: Hongguo returned no series detail".into())
        }
    }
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
        SERIES_COOLDOWN.check().map_err(Failure::Other)?;
        let mut request = client.request(&url, courierust::courierust_http::method::Method::POST);
        for (name, value) in &headers {
            let name = HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| Failure::Other("invalid Hongguo request header".into()))?;
            request = request.header(name, value.clone());
        }
        match request.body(body.clone()).send() {
            Ok(response) => {
                SERIES_COOLDOWN
                    .check_response(&response)
                    .map_err(Failure::Other)?;
                let status = response.status.as_u16();
                if matches!(status, 500..=599) {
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
                check_business_limit(&raw, &SERIES_COOLDOWN).map_err(Failure::Other)?;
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
    let envelope: Value = nextjson::nextdecode(raw).map_err(|_| "series response is not JSON")?;
    if envelope
        .get("code")
        .is_some_and(|code| number_value(code) != Some(0))
    {
        return Err("series service rejected the request".into());
    }
    let data = envelope
        .get("data")
        .and_then(|value| value.get("video_data"))
        .ok_or("series response has no video data")?;
    let mut identities = ["series_id_str", "series_id"]
        .into_iter()
        .filter_map(|field| data.get(field))
        .filter(|value| !value.is_null() && value.as_str() != Some(""))
        .peekable();
    if identities.peek().is_none()
        || !identities.all(|value| decimal_id(value).as_deref() == Some(requested))
    {
        return Err("series response id does not match the request".into());
    }
    let title = data
        .get("series_title")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_owned();
    let intro = data
        .get("series_intro")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim();
    let count = data
        .get("episode_cnt")
        .and_then(number_value)
        .and_then(|value| u32::try_from(value).ok())
        .filter(|count| (1..=MAX_EPISODES).contains(count))
        .ok_or("invalid series episode count")?;
    let list = data
        .get("video_list")
        .and_then(Value::as_array)
        .ok_or("series response has no episode list")?;
    if list.len() != count as usize {
        return Err("series episode count does not match the list".into());
    }
    let mut shared: Option<&str> = None;
    let mut shared_title = list.len() > 1;
    for item in list {
        let candidate = item
            .get("title")
            .and_then(Value::as_str)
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
    let mut ids = HashSet::with_capacity(list.len());
    let mut numbers = HashSet::with_capacity(list.len());
    for item in list {
        let id = item
            .get("vid")
            .and_then(decimal_id)
            .ok_or("invalid episode id")?;
        if !ids.insert(id.clone()) {
            return Err("duplicate episode id".into());
        }
        let number = item
            .get("vid_index")
            .and_then(number_value)
            .and_then(|value| u32::try_from(value).ok())
            .filter(|number| (1..=count).contains(number))
            .ok_or("invalid episode index")?;
        if !numbers.insert(number) {
            return Err("duplicate episode index".into());
        }
        let raw_title = item
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_owned();
        let duration_ms = item
            .get("duration")
            .and_then(number_value)
            .and_then(|value| u32::try_from(value).ok())
            .unwrap_or(0)
            .saturating_mul(1000);
        let playable = item.get("disable_play").and_then(Value::as_bool) != Some(true);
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
    Ok(ParsedSeries { title, episodes })
}

fn valid_id(value: &str) -> bool {
    (4..=30).contains(&value.len()) && value.bytes().all(|b| b.is_ascii_digit())
}

fn decimal_id(value: &Value) -> Option<String> {
    let id = match value {
        Value::String(text) => text.trim().to_owned(),
        Value::Number(number) if !number.is_f64() => number.as_u128()?.to_string(),
        _ => return None,
    };
    valid_id(&id).then_some(id)
}

fn number_value(value: &Value) -> Option<u64> {
    match value {
        Value::String(text) => text.trim().parse().ok(),
        Value::Number(number) if !number.is_f64() => number.as_u64(),
        _ => None,
    }
}

pub(super) fn business_rejection(raw: &[u8]) -> Option<u64> {
    let value = nextjson::nextdecode::<Value>(raw).ok()?;
    let base = value.get("BaseResp");
    let codes = [
        value.get("code"),
        value.get("status_code"),
        base.and_then(|base| base.get("StatusCode")),
        base.and_then(|base| base.get("status_code")),
    ];
    codes
        .into_iter()
        .flatten()
        .filter_map(number_value)
        .find(|code| matches!(code, 110001 | 263175 | 263176))
}

pub(super) fn business_error(code: u64) -> String {
    format!("BUSINESS_REJECTED {code}: Hongguo rejected the anonymous session")
}

pub(super) fn check_business_limit(raw: &[u8], cooldown: &Cooldown) -> Result<(), String> {
    let Some(code) = business_rejection(raw) else {
        return Ok(());
    };
    cooldown.open()?;
    Err(business_error(code))
}

pub(super) fn guest_profile(profile_json: &str, route: &str) -> Result<Profile, String> {
    let mut profile = Profile::from_json(profile_json)?;
    if !profile.registered() || profile.ttreq.is_empty() {
        register(&mut profile, route)?;
    }
    Ok(profile)
}

fn device_key(profile: &Profile) -> String {
    format!("{}:{}", profile.cdid, profile.install_id)
}

fn fresh_profile(profile_json: &str) -> Result<Profile, String> {
    let mut profile = Profile::new()?;
    if let Ok(previous) = Profile::from_json(profile_json) {
        profile.device = previous.device;
    }
    Ok(profile)
}

/// Creates and registers a fresh anonymous installation. The phone model is
/// retained when the previous profile is readable; all installation IDs are new.
pub fn rotate(profile_json: &str, route: &str) -> Result<String, String> {
    let mut profile = fresh_profile(profile_json)?;
    register(&mut profile, route)?;
    profile.to_json()
}

fn register(profile: &mut Profile, route: &str) -> Result<(), String> {
    REGISTRATION_COOLDOWN.check()?;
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
        REGISTRATION_COOLDOWN.check()?;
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
            Ok(value) => {
                REGISTRATION_COOLDOWN.check_response(&value)?;
                if matches!(value.status.as_u16(), 500..=599) {
                    error = format!("anonymous registration HTTP {}", value.status.as_u16());
                    continue;
                }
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
    Other(String),
}

fn playback(
    profile: &Profile,
    device: &str,
    episode_id: &str,
    route: &str,
) -> Result<playback::Playback, String> {
    PLAYBACK_COOLDOWN.check(device)?;
    let mut last = String::from("no supported system proxy route");
    let mut all_empty = true;
    let mut attempted = false;
    'domains: for origin in TAB_ORIGINS {
        let signed = sign::sign_video_tab(profile, episode_id, tt::now_millis())?;
        let url = format!("{origin}{TAB_PATH}?{}", signed.query);
        let mut headers = signed.headers;
        headers.push(("User-Agent".into(), sign::VIDEO_TAB_USER_AGENT.to_owned()));
        headers.push(("Accept".into(), "application/json; charset=utf-8".into()));
        if !profile.ttreq.is_empty() {
            headers.push(("Cookie".into(), profile.cookie_header()));
        }
        headers.push(("cache-control".into(), "no-store".into()));
        for client in api_clients(route, MAX_API_BODY) {
            PLAYBACK_COOLDOWN.check(device)?;
            let mut request =
                client.request(&url, courierust::courierust_http::method::Method::GET);
            for (name, value) in &headers {
                let name = HeaderName::from_bytes(name.as_bytes())
                    .map_err(|_| "invalid Hongguo request header")?;
                request = request.header(name, value.clone());
            }
            attempted = true;
            match request.send() {
                Ok(response) => {
                    PLAYBACK_COOLDOWN.check_response(device, &response)?;
                    let status = response.status.as_u16();
                    if !(200..300).contains(&status) {
                        all_empty = false;
                        last = format!("Hongguo playback HTTP {status}");
                        continue 'domains;
                    }
                    let raw = match decode(response, MAX_API_BODY) {
                        Ok(raw) => raw,
                        Err(error) => {
                            all_empty = false;
                            last = error;
                            continue 'domains;
                        }
                    };
                    if raw.iter().all(u8::is_ascii_whitespace) {
                        last = "Hongguo playback returned an empty response".into();
                        continue 'domains;
                    }
                    all_empty = false;
                    if let Some(code) = business_rejection(&raw) {
                        PLAYBACK_COOLDOWN.open(device)?;
                        return Err(business_error(code));
                    }
                    match playback::parse(&raw, episode_id) {
                        Ok(model) => return Ok(model),
                        Err(error) => {
                            last = error;
                            continue 'domains;
                        }
                    }
                }
                Err(value) => {
                    all_empty = false;
                    last = format!("playback request failed ({:?})", value.kind);
                }
            }
        }
    }
    if all_empty && attempted {
        return Err(PLAYBACK_COOLDOWN.open_error(device)?);
    }
    Err(last)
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
    if !gzip || body.is_empty() {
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
        let response = match request_range(&client, url, "0-0", RangeRequest::Probe) {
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
    use flate2::Compression;
    use flate2::write::GzEncoder;
    use std::io::Write;

    const SERIES_ID: &str = "7706110640078736408";
    const COMPLETE_SERIES: &str = r#"{"code":0,"data":{"video_data":{
        "series_id_str":"7706110640078736408","series_id":7706110640078736408,
        "episode_cnt":2,"video_list":[
          {"vid":18446744073709551617,"vid_index":"2","disable_play":true},
          {"vid":"18446744073709551616","vid_index":1}
        ]}}}"#;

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
    fn complete_series_preserves_long_ids_in_release_order() {
        let series = parse_series(COMPLETE_SERIES.as_bytes(), SERIES_ID).unwrap();
        assert_eq!(series.episodes[0].id, "18446744073709551616");
        assert!(series.episodes[0].playable);
        assert_eq!(series.episodes[1].id, "18446744073709551617");
        assert!(!series.episodes[1].playable);
    }

    #[test]
    fn incomplete_or_conflicting_series_is_rejected_as_a_whole() {
        for (from, to, expected) in [
            (
                r#""series_id_str":"7706110640078736408","series_id":7706110640078736408,"#,
                "",
                "series response id does not match the request",
            ),
            (
                r#""series_id":7706110640078736408"#,
                r#""series_id":7706110640078736409"#,
                "series response id does not match the request",
            ),
            (
                r#""episode_cnt":2"#,
                r#""episode_cnt":3"#,
                "series episode count does not match the list",
            ),
            (
                r#""episode_cnt":2"#,
                r#""episode_cnt":2.0"#,
                "invalid series episode count",
            ),
            (
                "18446744073709551617",
                "18446744073709551616",
                "duplicate episode id",
            ),
            (
                "18446744073709551617",
                "1.844674407370955e19",
                "invalid episode id",
            ),
            (
                r#""vid_index":"2""#,
                r#""vid_index":1"#,
                "duplicate episode index",
            ),
            (
                r#""vid_index":"2""#,
                r#""vid_index":3"#,
                "invalid episode index",
            ),
        ] {
            let raw = COMPLETE_SERIES.replace(from, to);
            assert_eq!(
                parse_series(raw.as_bytes(), SERIES_ID).err().as_deref(),
                Some(expected)
            );
        }
    }

    #[test]
    fn episode_lookup_uses_the_app_only_after_the_website_misses() {
        let public = load_series(
            "existing",
            SERIES_ID,
            |_| Ok(("Public title".into(), vec!["7706112726304558105".into()])),
            || panic!("complete public list must not access the App"),
        )
        .unwrap();
        assert_eq!(public.profile_json, "existing");
        assert_eq!(public.episode_count, 1);

        let app = load_series(
            "existing",
            SERIES_ID,
            |_| Err("no public list".into()),
            || {
                Ok((
                    parse_series(COMPLETE_SERIES.as_bytes(), SERIES_ID)?,
                    "registered".into(),
                ))
            },
        )
        .unwrap();
        assert_eq!(app.profile_json, "registered");
        assert_eq!(app.id, SERIES_ID);
        assert_eq!(app.episode_count, 2);
    }

    #[test]
    #[ignore = "live Hongguo API; requires network access"]
    fn live_series_detail_returns_episode_ids() {
        let mut profile = Profile::new().unwrap();
        register(&mut profile, "DIRECT").unwrap();
        let raw = series_request(&profile, "7706110640078736408", "DIRECT").unwrap();
        let parsed = parse_series(&raw, "7706110640078736408").unwrap();
        println!(
            "series={SERIES_ID} title={} listed={} first={:?} first_title={:?}",
            parsed.title,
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
    fn fresh_profile_rotates_the_installation_and_keeps_the_phone() {
        let old = Profile::new().unwrap();
        let old_json = old.to_json().unwrap();
        let fresh = fresh_profile(&old_json).unwrap();
        assert_ne!(fresh.cdid, old.cdid);
        assert_ne!(fresh.openudid, old.openudid);
        assert_ne!(fresh.clientudid, old.clientudid);
        assert_ne!(fresh.req_id, old.req_id);
        assert_eq!(fresh.device.model, old.device.model);
        assert_eq!(fresh.device.build, old.device.build);
        assert!(!fresh.registered());
        assert_ne!(device_key(&old), device_key(&fresh));

        let fallback = fresh_profile("not a profile").unwrap();
        assert_eq!(fallback.device.model, Profile::new().unwrap().device.model);
        assert!(!fallback.registered());
    }

    #[test]
    #[ignore = "live Hongguo API; requires network access"]
    fn live_rotation_registers_a_fresh_profile() {
        let old = Profile::new().unwrap();
        let old_json = old.to_json().unwrap();
        let rotated = rotate(&old_json, "DIRECT").unwrap();
        let fresh = Profile::from_json(&rotated).unwrap();
        assert!(fresh.registered());
        assert_ne!(fresh.cdid, old.cdid);
        assert_eq!(fresh.device.model, old.device.model);
    }

    #[test]
    fn empty_detail_retries_once_with_the_same_guest_and_then_opens_cooldown() {
        let profile = Profile::new().unwrap();
        let cooldown = Cooldown::new();
        let mut calls = 0;
        let result = retry_series_response(&profile, &cooldown, |attempt| {
            assert!(std::ptr::eq(attempt, &profile));
            calls += 1;
            if calls == 1 {
                Err(Failure::Empty)
            } else {
                Ok(COMPLETE_SERIES)
            }
        });
        assert_eq!(result.unwrap(), COMPLETE_SERIES);
        assert_eq!(calls, 2);

        let result = retry_series_response::<()>(&profile, &cooldown, |_| {
            calls += 1;
            Err(Failure::Empty)
        });
        assert!(result.unwrap_err().starts_with("EMPTY_RESPONSE:"));
        assert_eq!(calls, 4);
        let result =
            retry_series_response::<()>(&profile, &cooldown, |_| panic!("still cooling down"));
        assert!(result.unwrap_err().starts_with("RATE_LIMIT_COOLDOWN:"));
    }

    #[test]
    fn business_rejection_does_not_repeat_the_detail_request() {
        let profile = Profile::new().unwrap();
        let cooldown = Cooldown::new();
        let mut calls = 0;
        let result = retry_series_response::<()>(&profile, &cooldown, |_| {
            calls += 1;
            check_business_limit(br#"{"BaseResp":{"StatusCode":"110001"}}"#, &cooldown)
                .map_err(Failure::Other)
        });
        assert!(result.unwrap_err().starts_with("BUSINESS_REJECTED 110001:"));
        assert_eq!(calls, 1);
        assert!(cooldown.check().is_err());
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
        assert!(decode(response(&[]), plain.len()).unwrap().is_empty());
        assert!(decode(response(&compressed), plain.len() - 1).is_err());
        assert!(decode(response(&compressed.repeat(2)), plain.len()).is_err());
        assert!(decode(response(&compressed[..compressed.len() - 1]), plain.len()).is_err());
    }
}
