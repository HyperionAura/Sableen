#[cfg(not(target_arch = "wasm32"))]
use crate::hongguo::api;

/// One resolved Hongguo episode. The content key stays in Rust; `token` is a
/// single-use handle for `start_hongguo_playback`.
pub struct HongguoPlayback {
    pub token: String,
    pub profile_json: String,
    pub stream_url: String,
    pub bytes: u32,
    pub duration_ms: u32,
    pub encrypted: bool,
    pub qualities: Vec<HongguoQuality>,
    pub selected: u32,
}

pub struct HongguoQuality {
    pub width: u32,
    pub height: u32,
}

/// A ready player URL, or a validated CDN address requiring a proxy lookup.
/// Only a pending request has a fresh single-use token.
pub struct HongguoMedia {
    pub url: String,
    pub retry_token: Option<String>,
}

pub struct HongguoEpisode {
    pub id: String,
    pub number: u32,
    pub title: String,
    pub duration_ms: u32,
    pub playable: bool,
}

pub struct HongguoSeries {
    pub profile_json: String,
    pub id: String,
    pub title: String,
    pub episode_count: u32,
    pub episodes: Vec<HongguoEpisode>,
}

/// App keyword search, merged from up to three cursor pages. `results_json`
/// uses the same shape as the public website result, so Flutter ranking and
/// catalog adoption stay shared.
pub struct HongguoSearch {
    pub profile_json: String,
    pub results_json: String,
}

pub fn search_hongguo(
    profile_json: String,
    query: String,
    proxy_route: String,
) -> Result<HongguoSearch, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        let info = crate::hongguo::search::search(&profile_json, &query, &proxy_route)?;
        let (profile_json, results_json) = crate::hongguo::search::encode(info)?;
        Ok(HongguoSearch {
            profile_json,
            results_json,
        })
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (profile_json, query, proxy_route);
        Err("Hongguo app search requires the native client".into())
    }
}

/// Registers an anonymous device when needed, asks the player API for the
/// episode, and derives the content key. No media is fetched yet.
pub fn resolve_hongguo_playback(
    profile_json: String,
    episode_id: String,
    proxy_route: String,
    preferred_short_edge: u32,
) -> Result<HongguoPlayback, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        let prepared = api::prepare(
            &profile_json,
            &episode_id,
            &proxy_route,
            preferred_short_edge,
        )?;
        Ok(HongguoPlayback {
            token: prepared.token,
            profile_json: prepared.profile_json,
            stream_url: prepared.stream_url,
            bytes: prepared.size,
            duration_ms: prepared.duration_ms,
            encrypted: prepared.encrypted,
            qualities: prepared
                .qualities
                .into_iter()
                .map(|(width, height)| HongguoQuality { width, height })
                .collect(),
            selected: prepared.selected,
        })
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (profile_json, episode_id, proxy_route, preferred_short_edge);
        Err("Hongguo app playback requires the native client".into())
    }
}

/// Loads a complete Hongguo episode list from the website or App detail.
/// Returns the guest profile for persistence when App detail is used.
pub fn load_hongguo_series(
    profile_json: String,
    series_id: String,
    proxy_route: String,
) -> Result<HongguoSeries, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        let series = api::series(&profile_json, &series_id, &proxy_route)?;
        Ok(HongguoSeries {
            profile_json: series.profile_json,
            id: series.id,
            title: series.title,
            episode_count: series.episode_count,
            episodes: series
                .episodes
                .into_iter()
                .map(|episode| HongguoEpisode {
                    id: episode.id,
                    number: episode.number,
                    title: episode.title,
                    duration_ms: episode.duration_ms,
                    playable: episode.playable,
                })
                .collect(),
        })
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (profile_json, series_id, proxy_route);
        Err("Hongguo app playback requires the native client".into())
    }
}

/// Registers a fresh anonymous installation and returns its profile JSON.
/// The previous device model is retained when its profile can be parsed.
pub fn rotate_hongguo_profile(profile_json: String, proxy_route: String) -> Result<String, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        crate::hongguo::api::rotate(&profile_json, &proxy_route)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (profile_json, proxy_route);
        Err("Hongguo app playback requires the native client".into())
    }
}

/// Starts the loopback proxy or returns the next URL for this representation.
pub fn start_hongguo_playback(token: String, proxy_route: String) -> Result<HongguoMedia, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        api::start(&token, &proxy_route)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (token, proxy_route);
        Err("Hongguo app playback requires the native client".into())
    }
}

/// Drops a resolved session without starting it.
pub fn discard_hongguo_playback(token: String) {
    #[cfg(not(target_arch = "wasm32"))]
    api::discard(&token);
    #[cfg(target_arch = "wasm32")]
    let _ = token;
}
