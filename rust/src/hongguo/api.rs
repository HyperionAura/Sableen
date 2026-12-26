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
use std::sync::{Arc, LazyLock, Mutex, OnceLock};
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
const PLAYBACK_V5_PATH: &str = "/novel/player/multi_video_model/player/v1";
const SERIES_PATH: &str = "/novel/player/video_detail/v1/";
const REGISTER_PATH: &str = "/service/2/device_register/";
const MAX_API_BODY: usize = 8 << 20;
const MAX_EPISODES: u32 = 2000;
const PLAYBACK_CACHE_TTL: Duration = Duration::from_secs(180);
const MAX_PLAYBACK_CACHE: usize = 64;
const PLAYBACK_CACHE_BYTES: usize = 2 << 20;
const MAX_CACHED_MODEL_BYTES: usize = 256 << 10;
const PREFERRED_TAB_TTL: Duration = Duration::from_secs(600);
const MAX_PREFERRED_TABS: usize = 32;
const FRESH_DEVICE_WINDOW: Duration = Duration::from_secs(15);
const FRESH_DEVICE_RETRY_DELAY: Duration = Duration::from_millis(1500);
static PLAYBACK_COOLDOWN: DeviceCooldown = DeviceCooldown::new();
static SERIES_COOLDOWN: Cooldown = Cooldown::new();
static REGISTRATION_COOLDOWN: Cooldown = Cooldown::new();

type PlaybackBody = Arc<Zeroizing<Vec<u8>>>;

struct CachedPlayback {
    raw: PlaybackBody,
    expires: Instant,
}

static PLAYBACK_CACHE: LazyLock<Mutex<HashMap<LookupKey, CachedPlayback>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

type LookupResult = Result<(u32, Vec<playback::Stream>), String>;
#[derive(Clone, Eq, Hash, PartialEq)]
struct LookupKey {
    device: String,
    episode: String,
    route: String,
}

impl LookupKey {
    // The same scope must apply to pending requests and completed models.
    // A credential-bearing proxy route must never enter either registry.
    fn shared(device: &str, episode: &str, route: &str) -> Option<Self> {
        (route.len() <= 4096 && !route.contains('@')).then(|| Self {
            device: device.to_owned(),
            episode: episode.to_owned(),
            route: route.to_owned(),
        })
    }
}

type SharedLookup = Arc<OnceLock<LookupResult>>;
static LOOKUPS: LazyLock<Mutex<HashMap<LookupKey, SharedLookup>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// A swipe can outlive the short wait for a prefetch slot. Share only the
/// underlying model lookup. Each caller still selects its own quality and
/// receives an independent one-use playback token.
struct PlaybackLookup {
    key: LookupKey,
    shared: SharedLookup,
}

impl PlaybackLookup {
    fn join(key: &LookupKey) -> Self {
        let shared = LOOKUPS.lock().map_or_else(
            |_| SharedLookup::default(),
            |mut entries| entries.entry(key.clone()).or_default().clone(),
        );
        Self {
            key: key.clone(),
            shared,
        }
    }

    fn resolve(self, load: impl FnOnce() -> LookupResult) -> LookupResult {
        self.shared.get_or_init(load);
        if let Ok(mut entries) = LOOKUPS.lock()
            && entries
                .get(&self.key)
                .is_some_and(|v| Arc::ptr_eq(v, &self.shared))
        {
            entries.remove(&self.key);
        }
        Arc::unwrap_or_clone(self.shared)
            .into_inner()
            .expect("lookup was initialized")
    }
}

struct PreferredTab {
    origin: usize,
    expires: Instant,
}

static PREFERRED_TABS: LazyLock<Mutex<HashMap<String, PreferredTab>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

struct Pending {
    lookup: Option<LookupKey>,
    url: String,
    backup_url: Option<String>,
    size: u32,
    key: Option<Zeroizing<[u8; 16]>>,
    created: Instant,
}

static PENDING: LazyLock<Mutex<HashMap<String, Pending>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn cached_playback_at(key: &LookupKey, now: Instant) -> Option<PlaybackBody> {
    let mut cache = PLAYBACK_CACHE.lock().ok()?;
    let cached = cache.get(key)?;
    if cached.expires <= now {
        cache.remove(key);
        return None;
    }
    Some(Arc::clone(&cached.raw))
}

fn cache_playback_at(key: &LookupKey, raw: Vec<u8>, now: Instant) {
    // Count the allocation, including spare capacity left by decompression.
    // A large model can still be played without retaining it for another open.
    let raw = Zeroizing::new(raw);
    let Ok(mut cache) = PLAYBACK_CACHE.lock() else {
        return;
    };
    cache.retain(|_, cached| cached.expires > now);
    cache.remove(key);
    if raw.capacity() > MAX_CACHED_MODEL_BYTES {
        return;
    }
    let mut bytes = raw.capacity() + cache.values().map(|v| v.raw.capacity()).sum::<usize>();
    while cache.len() >= MAX_PLAYBACK_CACHE || bytes > PLAYBACK_CACHE_BYTES {
        let Some(evict) = cache
            .iter()
            .min_by_key(|(_, cached)| cached.expires)
            .map(|(id, _)| id.clone())
        else {
            break;
        };
        if let Some(removed) = cache.remove(&evict) {
            bytes -= removed.raw.capacity();
        }
    }
    cache.insert(
        key.clone(),
        CachedPlayback {
            raw: Arc::new(raw),
            expires: now + PLAYBACK_CACHE_TTL,
        },
    );
}

fn forget_playback(key: Option<&LookupKey>) {
    if let Some(key) = key
        && let Ok(mut cache) = PLAYBACK_CACHE.lock()
    {
        cache.remove(key);
    }
}

fn lookup_cached_playback(key: &LookupKey) -> Option<(u32, Vec<playback::Stream>)> {
    let raw = cached_playback_at(key, Instant::now())?;
    if let Ok(model) = playback::parse(&raw, &key.episode) {
        let duration_ms = model.duration_ms;
        let streams = model.playable();
        if !streams.is_empty() {
            return Some((duration_ms, streams));
        }
    }
    forget_playback(Some(key));
    None
}

fn ordered_tab_origins_at(device: &str, now: Instant) -> [&'static str; 3] {
    let mut order = TAB_ORIGINS;
    let Ok(mut preferred) = PREFERRED_TABS.lock() else {
        return order;
    };
    preferred.retain(|_, tab| tab.expires > now);
    if let Some(tab) = preferred.get(device)
        && let Some(origin) = TAB_ORIGINS.get(tab.origin)
        && let Some(position) = order.iter().position(|candidate| candidate == origin)
    {
        order.swap(0, position);
    }
    order
}

fn ordered_tab_origins(device: &str) -> [&'static str; 3] {
    ordered_tab_origins_at(device, Instant::now())
}

fn remember_tab_origin_at(device: &str, origin: &str, now: Instant) {
    let Some(index) = TAB_ORIGINS
        .iter()
        .position(|candidate| *candidate == origin)
    else {
        return;
    };
    let Ok(mut preferred) = PREFERRED_TABS.lock() else {
        return;
    };
    preferred.retain(|_, tab| tab.expires > now);
    preferred.remove(device);
    while preferred.len() >= MAX_PREFERRED_TABS {
        let Some(evict) = preferred
            .iter()
            .min_by_key(|(_, tab)| tab.expires)
            .map(|(id, _)| id.clone())
        else {
            break;
        };
        preferred.remove(&evict);
    }
    preferred.insert(
        device.to_owned(),
        PreferredTab {
            origin: index,
            expires: now + PREFERRED_TAB_TTL,
        },
    );
}

fn remember_tab_origin(device: &str, origin: &str) {
    remember_tab_origin_at(device, origin, Instant::now());
}

fn is_fresh_device(created_at: u64, now_secs: u64) -> bool {
    now_secs.saturating_sub(created_at) < FRESH_DEVICE_WINDOW.as_secs()
}

fn current_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

#[derive(Clone, Debug)]
pub struct SeriesEpisode {
    pub id: String,
    pub number: u32,
    pub title: String,
    pub duration_ms: u32,
    pub playable: bool,
}

pub struct SeriesInfo {
    pub id: String,
    pub title: String,
    pub episode_count: u32,
    pub episodes: Vec<SeriesEpisode>,
}

pub fn public_series(series_id: &str) -> Result<Option<SeriesInfo>, String> {
    load_public_series(series_id, fetch_public_episode_list)
}

fn load_public_series(
    series_id: &str,
    public: impl FnOnce(&str) -> Result<(String, Vec<String>), String>,
) -> Result<Option<SeriesInfo>, String> {
    if !valid_id(series_id) {
        return Err("invalid Hongguo series id".into());
    }
    let Ok((title, ids)) = public(series_id) else {
        return Ok(None);
    };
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
        .collect::<Vec<_>>();
    Ok(Some(SeriesInfo {
        id: series_id.to_owned(),
        title,
        episode_count: episodes.len() as u32,
        episodes,
    }))
}

pub fn app_series(profile_json: &str, series_id: &str, route: &str) -> Result<SeriesInfo, String> {
    if !valid_id(series_id) {
        return Err("invalid Hongguo series id".into());
    }
    let profile = Profile::registered_from_json(profile_json)?;
    let raw = retry_series_response(&profile, &SERIES_COOLDOWN, |profile| {
        series_request(profile, series_id, route)
    })?;
    let parsed = parse_series(&raw, series_id)?;
    Ok(SeriesInfo {
        id: series_id.to_owned(),
        title: parsed.title,
        episode_count: parsed.episodes.len() as u32,
        episodes: parsed.episodes,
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

pub fn ensure_profile(profile_json: &str, route: &str) -> Result<String, String> {
    ensure_profile_with(profile_json, |profile| register(profile, route))
}

fn ensure_profile_with(
    profile_json: &str,
    register: impl FnOnce(Profile) -> Result<Profile, String>,
) -> Result<String, String> {
    let profile = match Profile::from_json(profile_json) {
        Ok(profile) => profile,
        Err(_) => Profile::new()?,
    };
    if profile.registered() {
        return Ok(profile_json.to_owned());
    }
    register(profile)?.to_json()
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
    register(fresh_profile(profile_json)?, route)?.to_json()
}

fn register(profile: Profile, route: &str) -> Result<Profile, String> {
    REGISTRATION_COOLDOWN.check()?;
    let now = tt::now_millis();
    let body = tt::body(&profile, now)?;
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
                let status = value.status.as_u16();
                if (500..=599).contains(&status) {
                    error = format!("anonymous registration HTTP {status}");
                    continue;
                }
                if !(200..300).contains(&status) {
                    return Err(format!("anonymous registration HTTP {status}"));
                }
                return finish_registration(profile, value, &REGISTRATION_COOLDOWN);
            }
            Err(value) => error = format!("registration request failed ({:?})", value.kind),
        }
    }
    Err(error)
}

fn finish_registration(
    mut profile: Profile,
    response: Response<Body>,
    cooldown: &Cooldown,
) -> Result<Profile, String> {
    let cookies = cookies(&response);
    let raw = decode(response, tt::MAX_REGISTRATION_BODY)?;
    if raw.iter().all(u8::is_ascii_whitespace) {
        cooldown.open()?;
        return Err("EMPTY_RESPONSE: Hongguo returned no guest registration".into());
    }
    check_business_limit(&raw, cooldown)?;
    let registered = tt::parse_registration(&raw)?;
    if cookies.saw_cookie && cookies.ttreq.is_none() {
        return Err("anonymous registration returned cookies without a guest ticket".into());
    }
    profile.device_id = registered.device_id;
    profile.install_id = registered.install_id;
    profile.ttreq = cookies.ttreq.unwrap_or_default();
    profile.store_region = cookies.store_region.unwrap_or_default();
    profile.store_region_src = cookies.store_region_src.unwrap_or_default();
    profile.validate()?;
    Ok(profile)
}

#[derive(Default)]
struct Cookies {
    saw_cookie: bool,
    ttreq: Option<String>,
    store_region: Option<String>,
    store_region_src: Option<String>,
}

fn cookies(response: &Response<Body>) -> Cookies {
    let mut result = Cookies::default();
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
        let name = name.trim();
        if name.is_empty() {
            continue;
        }
        result.saw_cookie = true;
        let slot = match name.to_ascii_lowercase().as_str() {
            "ttreq" => &mut result.ttreq,
            "store-region" => &mut result.store_region,
            "store-region-src" => &mut result.store_region_src,
            _ => continue,
        };
        let value = value.trim();
        *slot = (!value.is_empty() && value.len() <= 4096 && !value.chars().any(char::is_control))
            .then(|| value.to_owned());
    }
    result
}

#[derive(Debug)]
enum Failure {
    Empty,
    Other(String),
}

fn safe_api_redirect(base: &str, location: &str) -> Option<String> {
    let base = url::Url::parse(base).ok()?;
    let target = base.join(location).ok()?;
    if target.scheme() != "https"
        || !target.username().is_empty()
        || target.password().is_some()
        || !matches!(target.port(), None | Some(443))
    {
        return None;
    }
    let host = target.host_str()?.to_ascii_lowercase();
    let allowed = host == "fqnovel.com"
        || host.ends_with(".fqnovel.com")
        || host == "snssdk.com"
        || host.ends_with(".snssdk.com");
    allowed.then(|| target.to_string())
}

fn playback_request(
    profile: &Profile,
    episode_id: &str,
    origin: &str,
    now_millis: i64,
) -> Result<(String, Vec<(String, String)>), String> {
    let signed = sign::sign_video_tab(profile, episode_id, now_millis)?;
    let url = format!("{origin}{TAB_PATH}?{}", signed.query);
    let mut headers = signed.headers;
    headers.push(("User-Agent".into(), sign::VIDEO_TAB_USER_AGENT.to_owned()));
    headers.push((
        "Accept".into(),
        "application/json; charset=utf-8,application/x-protobuf".into(),
    ));
    headers.push((
        "Content-Type".into(),
        "application/json; charset=UTF-8".into(),
    ));
    headers.push(("sdk-version".into(), "2".into()));
    headers.push(("x-xs-from-web".into(), "0".into()));
    headers.push(("passport-sdk-version".into(), "5051452".into()));
    headers.push(("x-ss-dp".into(), "8662".into()));
    if !profile.ttreq.is_empty() {
        headers.push(("Cookie".into(), profile.cookie_header()));
    }
    headers.push(("cache-control".into(), "no-store".into()));
    Ok((url, headers))
}

struct PlaybackV5Request {
    url: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

fn playback_v5_request(
    profile: &Profile,
    episode_id: &str,
    now_millis: i64,
) -> Result<PlaybackV5Request, String> {
    let body = playback::model_request_body(episode_id)?;
    let signed = sign::sign_playback_v5(profile, &body, now_millis)?;
    let mut headers = signed.headers;
    headers.push(("User-Agent".into(), sign::playback_user_agent(profile)));
    headers.push((
        "Accept".into(),
        "application/json; charset=utf-8,application/x-protobuf".into(),
    ));
    headers.push(("x-xs-from-web".into(), "0".into()));
    headers.push(("Content-Encoding".into(), "gzip".into()));
    headers.push(("x-ss-dp".into(), "8662".into()));
    headers.push(("lc".into(), "101".into()));
    headers.push(("x-reading-request".into(), reading_request(now_millis)));
    if !profile.ttreq.is_empty() {
        headers.push(("Cookie".into(), profile.cookie_header()));
    }
    headers.push(("cache-control".into(), "no-store".into()));
    Ok(PlaybackV5Request {
        url: format!("{API_ORIGIN}{PLAYBACK_V5_PATH}?{}", signed.query),
        headers,
        body,
    })
}

enum V5Outcome {
    Model(Vec<u8>),
    Empty,
    Unusable(String),
}

fn fetch_playback_v5(
    profile: &Profile,
    device: &str,
    episode_id: &str,
    route: &str,
) -> Result<V5Outcome, String> {
    for attempt in 0..2 {
        PLAYBACK_COOLDOWN.check(device)?;
        let payload = playback_v5_request(profile, episode_id, tt::now_millis())?;
        let mut empty = false;
        let mut failure = None;
        for client in api_clients(route, MAX_API_BODY) {
            PLAYBACK_COOLDOWN.check(device)?;
            let mut request = client.request(
                &payload.url,
                courierust::courierust_http::method::Method::POST,
            );
            for (name, value) in &payload.headers {
                let name = HeaderName::from_bytes(name.as_bytes())
                    .map_err(|_| "invalid Hongguo request header")?;
                request = request.header(name, value.clone());
            }
            match request.body(payload.body.clone()).send() {
                Ok(response) => {
                    PLAYBACK_COOLDOWN.check_response(device, &response)?;
                    let status = response.status.as_u16();
                    if !(200..300).contains(&status) {
                        failure = Some(format!("Hongguo playback HTTP {status}"));
                        continue;
                    }
                    let raw = match decode(response, MAX_API_BODY) {
                        Ok(raw) => raw,
                        Err(error) => {
                            failure = Some(error);
                            continue;
                        }
                    };
                    if raw.iter().all(u8::is_ascii_whitespace) {
                        empty = true;
                        continue;
                    }
                    if let Some(code) = business_rejection(&raw) {
                        PLAYBACK_COOLDOWN.open(device)?;
                        return Err(business_error(code));
                    }
                    return Ok(V5Outcome::Model(raw));
                }
                Err(error) => {
                    failure = Some(format!("playback request failed ({:?})", error.kind));
                }
            }
        }
        if let Some(error) = failure {
            return Ok(V5Outcome::Unusable(error));
        }
        if empty {
            if attempt == 0 {
                std::thread::sleep(Duration::from_millis(300));
                continue;
            }
            return Ok(V5Outcome::Empty);
        }
        return Ok(V5Outcome::Unusable(
            "no supported system proxy route".into(),
        ));
    }
    Ok(V5Outcome::Empty)
}

fn fetch_playback(
    profile: &Profile,
    device: &str,
    episode_id: &str,
    route: &str,
    lookup: Option<&LookupKey>,
) -> LookupResult {
    if let Some(cached) = lookup.and_then(lookup_cached_playback) {
        return Ok(cached);
    }
    PLAYBACK_COOLDOWN.check(device)?;
    let mut last: String;
    let mut all_empty = true;
    let mut attempted: bool;
    let mut incompatible = false;
    let fresh_device = is_fresh_device(profile.created_at, current_secs());
    let mut retried_fresh = false;
    loop {
        let v5 = fetch_playback_v5(profile, device, episode_id, route)?;
        attempted = true;
        match v5 {
            V5Outcome::Empty => {
                last = "Hongguo playback returned an empty response".into();
            }
            V5Outcome::Unusable(error) => {
                all_empty = false;
                last = error;
            }
            V5Outcome::Model(raw) => {
                all_empty = false;
                match playback::parse(&raw, episode_id) {
                    Ok(model) => {
                        let duration_ms = model.duration_ms;
                        let streams = model.playable();
                        if !streams.is_empty() {
                            if let Some(key) = lookup {
                                cache_playback_at(key, raw, Instant::now());
                            }
                            return Ok((duration_ms, streams));
                        }
                        incompatible = true;
                        last = "playback model has no playable URL".into();
                    }
                    Err(error) => last = error,
                }
            }
        }
        'domains: for origin in ordered_tab_origins(device) {
            let (url, headers) = playback_request(profile, episode_id, origin, tt::now_millis())?;
            for client in api_clients(route, MAX_API_BODY) {
                PLAYBACK_COOLDOWN.check(device)?;
                let mut current = url.clone();
                let mut redirects = 0;
                loop {
                    let mut request =
                        client.request(&current, courierust::courierust_http::method::Method::GET);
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
                            if matches!(status, 301 | 302 | 303 | 307 | 308) {
                                if redirects < 4
                                    && let Some(next) = response
                                        .headers
                                        .get("location")
                                        .and_then(|value| value.to_str().ok())
                                        .and_then(|location| safe_api_redirect(&current, location))
                                {
                                    redirects += 1;
                                    current = next;
                                    continue;
                                }
                                all_empty = false;
                                last = format!("Hongguo playback HTTP {status}");
                                continue 'domains;
                            }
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
                                Ok(model) => {
                                    let duration_ms = model.duration_ms;
                                    let streams = model.playable();
                                    if !streams.is_empty() {
                                        if let Some(key) = lookup {
                                            cache_playback_at(key, raw, Instant::now());
                                        }
                                        remember_tab_origin(device, origin);
                                        return Ok((duration_ms, streams));
                                    }
                                    incompatible = true;
                                }
                                Err(error) => last = error,
                            }
                            continue 'domains;
                        }
                        Err(value) => {
                            all_empty = false;
                            last = format!("playback request failed ({:?})", value.kind);
                            break;
                        }
                    }
                }
            }
        }
        if all_empty && attempted && fresh_device && !retried_fresh {
            retried_fresh = true;
            std::thread::sleep(FRESH_DEVICE_RETRY_DELAY);
            continue;
        }
        break;
    }
    if all_empty && attempted {
        return Err(PLAYBACK_COOLDOWN.open_error(device)?);
    }
    if incompatible {
        return Err(
            "NO_COMPATIBLE_RENDITION: no playable Hongguo representation for this client".into(),
        );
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
        let response = match request_range(&client, url, "0-0", RangeRequest::Probe, Ok) {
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
    if !valid_id(episode_id) {
        return Err("invalid Hongguo episode id".into());
    }
    let profile = Profile::registered_from_json(profile_json)?;
    let device = device_key(&profile);
    let lookup = LookupKey::shared(&device, episode_id, route);
    let load = || fetch_playback(&profile, &device, episode_id, route, lookup.as_ref());
    let (duration_ms, mut streams) = match &lookup {
        Some(key) => PlaybackLookup::join(key).resolve(load),
        None => load(),
    }?;
    let index = playback::select(&streams, preferred)
        .ok_or("no playable Hongguo representation for this client")?;
    let qualities = streams
        .iter()
        .filter(|s| s.short_edge() > 0)
        .map(|s| (s.width, s.height))
        .collect();
    let stream = streams.swap_remove(index);
    let selected = stream.short_edge();
    let stream_url = stream.url;
    let size = stream.size;
    let encrypted = stream.encrypted;
    let token = store_pending(Pending {
        lookup,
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
        _ => {
            forget_playback(pending.lookup.as_ref());
            return Err("media size is outside the supported range".into());
        }
    };
    let pending_url = pending.url.clone();
    match bytes.and_then(|size| crate::cenc::open_with_key(pending_url, size, key, route)) {
        Ok(url) => Ok(HongguoMedia {
            url,
            retry_token: None,
        }),
        Err(error) => {
            let (url, backup_url) = if can_try_mirror(&error) {
                let Some(backup_url) = pending.backup_url.clone() else {
                    forget_playback(pending.lookup.as_ref());
                    return Err(error.to_string());
                };
                (backup_url, None)
            } else {
                match error.downcast::<RangeRedirect>() {
                    Ok(RangeRedirect(url)) => (url, pending.backup_url.clone()),
                    Err(error) => {
                        forget_playback(pending.lookup.as_ref());
                        return Err(error.to_string());
                    }
                }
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

    #[test]
    fn foreground_and_prefetch_join_only_the_same_pending_lookup() {
        let scoped = |device, episode, route| {
            PlaybackLookup::join(&LookupKey::shared(device, episode, route).unwrap())
        };
        let join = || scoped("device-a", "episode-a", "DIRECT");
        let first = join();
        let second = join();
        for other in [
            scoped("device-b", "episode-a", "DIRECT"),
            scoped("device-a", "episode-b", "DIRECT"),
            scoped("device-a", "episode-a", "PROXY localhost:8000"),
        ] {
            assert!(!Arc::ptr_eq(&first.shared, &other.shared));
            assert!(other.resolve(|| Err("unavailable".into())).is_err());
        }
        let result = first.resolve(|| Ok((1234, vec![]))).unwrap();
        let retry = join();
        assert_eq!(
            second.resolve(|| panic!("duplicate request")).unwrap().0,
            result.0
        );
        let waiting = join();
        assert!(retry.resolve(|| Err("empty".into())).is_err());
        assert_eq!(
            waiting
                .resolve(|| panic!("duplicate retry"))
                .err()
                .as_deref(),
            Some("empty")
        );
        assert!(join().resolve(|| Ok((4321, vec![]))).is_ok());
    }

    const SERIES_ID: &str = "7706110640078736408";
    const COMPLETE_SERIES: &str = r#"{"code":0,"data":{"video_data":{
        "series_id_str":"7706110640078736408","series_id":7706110640078736408,
        "episode_cnt":2,"video_list":[
          {"vid":18446744073709551617,"vid_index":"2","disable_play":true},
          {"vid":"18446744073709551616","vid_index":1}
        ]}}}"#;

    #[test]
    fn playback_request_uses_the_player_query_and_signing_headers() {
        let mut profile = Profile::new().unwrap();
        profile.device_id = "9007199254740993".into();
        profile.install_id = "9007199254740995".into();
        profile.ttreq = "guest-ticket".into();
        let origin = "https://api5-normal-sinfonlineb.fqnovel.com";
        let (url, headers) =
            playback_request(&profile, "7706112726304558105", origin, 1_763_460_000_123).unwrap();
        assert!(url.starts_with(&format!(
            "{origin}{TAB_PATH}?aid=8662&app_name=novelread&version_code=74332&version_name=7.4.3.32"
        )));
        assert!(url.contains("&iid=9007199254740995&cdid="));
        assert!(url.contains("&device_id=9007199254740993&video_id=7706112726304558105"));
        assert!(url.contains("&from_video_id=&ts=1763460000&_rticket=1763460000123"));
        let header = |name: &str| {
            headers
                .iter()
                .find_map(|(key, value)| (key == name).then_some(value.as_str()))
        };
        assert_eq!(header("x-khronos"), Some("1763460000"));
        assert_eq!(header("x-ss-req-ticket"), Some("1763460000000"));
        assert!(!header("x-argus").unwrap_or_default().is_empty());
        assert!(!header("x-ladon").unwrap_or_default().is_empty());
        assert!(
            header("User-Agent")
                .unwrap()
                .starts_with("com.phoenix.read/71332 ")
        );
        assert_eq!(
            header("Accept"),
            Some("application/json; charset=utf-8,application/x-protobuf")
        );
        assert_eq!(
            header("Content-Type"),
            Some("application/json; charset=UTF-8")
        );
        assert_eq!(header("sdk-version"), Some("2"));
        assert_eq!(header("x-xs-from-web"), Some("0"));
        assert_eq!(header("passport-sdk-version"), Some("5051452"));
        assert_eq!(header("x-ss-dp"), Some("8662"));
        assert_eq!(header("Cookie"), Some(profile.cookie_header().as_str()));
        assert_eq!(header("cache-control"), Some("no-store"));
        for obsolete in ["x-medusa", "x-helios", "x-ss-stub"] {
            assert_eq!(header(obsolete), None);
        }
        let (_, next) =
            playback_request(&profile, "7706112726304558105", origin, 1_763_460_000_123).unwrap();
        let value = |headers: &[(String, String)], name: &str| {
            headers
                .iter()
                .find_map(|(key, value)| (key == name).then_some(value.clone()))
                .unwrap()
        };
        assert_ne!(value(&headers, "x-argus"), value(&next, "x-argus"));
        assert_ne!(value(&headers, "x-ladon"), value(&next, "x-ladon"));
    }

    #[test]
    fn playback_cache_and_preferred_routes_are_bounded_and_expire() {
        let direct = |id: &str| LookupKey::shared("device-a", id, "DIRECT").unwrap();
        let key = direct("12345");
        let now = Instant::now();
        let raw = br#"{"code":"0","data":{"video_model_data":{"12345":{"video_model":{"video_duration":12,"video_list":[{"main_url":"https://cdn.example/cached.mp4","vwidth":720,"vheight":1280,"size":100,"codec_type":"h264"}]}}}}}"#;
        cache_playback_at(&key, raw.to_vec(), now);
        let first = cached_playback_at(&key, now).unwrap();
        assert!(Arc::ptr_eq(&first, &cached_playback_at(&key, now).unwrap()));
        assert!(LookupKey::shared("device-a", "12345", "PROXY name:pass@localhost:8000").is_none());
        for other in [
            LookupKey::shared("device-b", "12345", "DIRECT").unwrap(),
            LookupKey::shared("device-a", "12345", "PROXY localhost:8000").unwrap(),
        ] {
            assert!(cached_playback_at(&other, now).is_none());
            forget_playback(Some(&other));
        }
        let (duration, streams) = lookup_cached_playback(&key).unwrap();
        assert_eq!(duration, 12_000);
        assert_eq!(streams[0].url, "https://cdn.example/cached.mp4");
        assert!(cached_playback_at(&key, now + PLAYBACK_CACHE_TTL).is_none());

        for index in 0..(MAX_PLAYBACK_CACHE + 2) {
            cache_playback_at(
                &direct(&format!("cache-test-{index}")),
                raw.to_vec(),
                now + Duration::from_secs(index as u64),
            );
        }
        assert!(
            cached_playback_at(&direct("cache-test-0"), now + Duration::from_secs(1)).is_none()
        );
        let newest = direct(&format!("cache-test-{}", MAX_PLAYBACK_CACHE + 1));
        assert!(cached_playback_at(&newest, now + Duration::from_secs(1)).is_some());
        for index in 0..(MAX_PLAYBACK_CACHE + 2) {
            forget_playback(Some(&direct(&format!("cache-test-{index}"))));
        }

        let count = PLAYBACK_CACHE_BYTES / MAX_CACHED_MODEL_BYTES;
        for index in 0..=count {
            let mut body = Vec::with_capacity(MAX_CACHED_MODEL_BYTES);
            body.extend_from_slice(raw);
            cache_playback_at(
                &direct(&format!("budget-{index}")),
                body,
                now + Duration::from_secs(index as u64),
            );
        }
        assert!(cached_playback_at(&direct("budget-0"), now).is_none());
        assert!(cached_playback_at(&direct("budget-1"), now).is_some());
        cache_playback_at(&key, vec![0; MAX_CACHED_MODEL_BYTES + 1], now);
        assert!(cached_playback_at(&key, now).is_none());
        for index in 1..=count {
            forget_playback(Some(&direct(&format!("budget-{index}"))));
        }

        let device = "preferred-test-device";
        remember_tab_origin_at(device, TAB_ORIGINS[2], now);
        assert_eq!(
            ordered_tab_origins_at(device, now + Duration::from_secs(1))[0],
            TAB_ORIGINS[2]
        );
        assert_eq!(
            ordered_tab_origins_at(device, now + PREFERRED_TAB_TTL)[0],
            TAB_ORIGINS[0]
        );
        if let Ok(mut preferred) = PREFERRED_TABS.lock() {
            preferred.remove(device);
        }
        assert!(is_fresh_device(100, 110));
        assert!(!is_fresh_device(100, 115));
        assert!(is_fresh_device(100, 99));
    }

    #[test]
    fn api_redirects_stay_on_trusted_https_hosts() {
        let base = "https://api5-normal-sinfonlineb.fqnovel.com/reading/bookapi/video_tab/multi_video_model/v1/?a=1";
        assert_eq!(
            safe_api_redirect(base, "/next?q=2").as_deref(),
            Some("https://api5-normal-sinfonlineb.fqnovel.com/next?q=2")
        );
        assert_eq!(
            safe_api_redirect(base, "https://redirect.snssdk.com/path?q=1").as_deref(),
            Some("https://redirect.snssdk.com/path?q=1")
        );
        for invalid in [
            "http://api5-normal-sinfonlineb.fqnovel.com/next",
            "https://evil.example/next",
            "https://api5-normal-sinfonlineb.fqnovel.com.evil.example/next",
            "https://api5-normal-sinfonlineb.fqnovel.com:8443/next",
            "https://user@api5-normal-sinfonlineb.fqnovel.com/next",
        ] {
            assert_eq!(safe_api_redirect(base, invalid), None, "{invalid}");
        }
        assert_eq!(
            safe_api_redirect(
                base,
                "https://api5-normal-sinfonlineb.fqnovel.com.evil.example/https://api5-normal-sinfonlineb.fqnovel.com/next"
            ),
            None
        );
    }

    #[test]
    fn a_disconnected_origin_can_hand_off_once_without_renewing_the_session() {
        let proxy = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let route = format!("PROXY {}", proxy.local_addr().unwrap());
        drop(proxy);
        let created = Instant::now();
        let mirror = "https://mirror.example/episode";
        let token = store_pending(Pending {
            lookup: LookupKey::shared("device-test", "episode-test", &route),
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
    fn public_episode_lookup_returns_a_distinct_miss_for_app_fallback() {
        let public = load_public_series(SERIES_ID, |_| {
            Ok(("Public title".into(), vec!["7706112726304558105".into()]))
        })
        .unwrap()
        .unwrap();
        assert_eq!(public.id, SERIES_ID);
        assert_eq!(public.episode_count, 1);
        assert!(public.episodes[0].playable);
        assert!(
            load_public_series(SERIES_ID, |_| Err("no public list".into()))
                .unwrap()
                .is_none()
        );
        assert!(load_public_series("invalid", |_| panic!("invalid id")).is_err());
        assert!(app_series("", SERIES_ID, "DIRECT").is_err());
    }

    #[test]
    fn registered_profile_is_reused_and_corrupt_storage_is_repaired() {
        let saved = ensure_profile_with("{broken", |profile| {
            assert!(!profile.registered());
            finish_registration(profile, registration_response(), &Cooldown::new())
        })
        .unwrap();
        assert_eq!(
            Profile::registered_from_json(&saved).unwrap().install_id,
            "9007199254740995"
        );
        assert_eq!(
            ensure_profile_with(&saved, |_| panic!("registered guest reused")).unwrap(),
            saved
        );
    }

    fn registration_response() -> Response<Body> {
        let mut response = Response::with_status(200.into());
        response.body = br#"{"device_id":9007199254740993,"install_id_str":"9007199254740995"}"#
            .to_vec()
            .into();
        response
    }

    #[test]
    fn only_cookies_from_the_new_registration_are_saved() {
        let mut previous = Profile::new().unwrap();
        previous.ttreq = "old-ticket".into();
        previous.store_region = "old-region".into();
        let mut response = registration_response();
        response
            .headers
            .insert("set-cookie".into(), "ttreq=new-ticket; Path=/".into());
        let registered = finish_registration(previous.clone(), response, &Cooldown::new()).unwrap();
        assert_eq!(registered.device_id, "9007199254740993");
        assert_eq!(registered.ttreq, "new-ticket");
        assert!(registered.store_region.is_empty());

        let mut incomplete = registration_response();
        incomplete
            .headers
            .insert("set-cookie".into(), "store-region=cn; Path=/".into());
        assert!(
            finish_registration(previous.clone(), incomplete, &Cooldown::new())
                .unwrap_err()
                .contains("without a guest ticket")
        );

        let mut cleared = registration_response();
        cleared
            .headers
            .append("set-cookie".into(), "ttreq=old-ticket; Path=/".into());
        cleared
            .headers
            .append("set-cookie".into(), "ttreq=; Max-Age=0; Path=/".into());
        assert!(finish_registration(previous, cleared, &Cooldown::new()).is_err());
    }

    #[test]
    fn registration_rejection_or_empty_body_opens_cooldown() {
        for (raw, expected) in [
            (
                r#"{"status_code":110001,"device_id":123,"install_id":456}"#,
                "BUSINESS_REJECTED 110001:",
            ),
            (" \r\n", "EMPTY_RESPONSE:"),
        ] {
            let cooldown = Cooldown::new();
            let mut response = registration_response();
            response.body = raw.as_bytes().to_vec().into();
            let result = finish_registration(Profile::new().unwrap(), response, &cooldown);
            assert!(result.unwrap_err().starts_with(expected));
            assert!(
                cooldown
                    .check()
                    .unwrap_err()
                    .starts_with("RATE_LIMIT_COOLDOWN:")
            );
        }
    }

    #[test]
    #[ignore = "live Hongguo API; requires network access"]
    fn live_series_detail_returns_episode_ids() {
        let profile = register(Profile::new().unwrap(), "DIRECT").unwrap();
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
