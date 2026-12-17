use super::discovery::PublicSearch;
#[cfg(not(target_arch = "wasm32"))]
use crate::hongguo::api;

/// One resolved Hongguo episode. The content key stays in Rust; `token` is a
/// single-use handle for `start_hongguo_playback`.
pub struct HongguoPlayback {
    pub token: String,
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
    pub id: String,
    pub title: String,
    pub episode_count: u32,
    pub episodes: Vec<HongguoEpisode>,
}

pub fn ensure_hongguo_profile(profile_json: String, proxy_route: String) -> Result<String, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        api::ensure_profile(&profile_json, &proxy_route)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (profile_json, proxy_route);
        Err("Hongguo guest registration requires the native client".into())
    }
}

pub fn search_hongguo(
    profile_json: String,
    query: String,
    proxy_route: String,
) -> Result<PublicSearch, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        crate::hongguo::search::search(&profile_json, &query, &proxy_route)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (profile_json, query, proxy_route);
        Err("Hongguo app search requires the native client".into())
    }
}

/// Resolves the episode and derives its content key before fetching media.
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

pub fn load_hongguo_public_series(series_id: String) -> Result<Option<HongguoSeries>, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        Ok(api::public_series(&series_id)?.map(convert_series))
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = series_id;
        Err("Hongguo series lookup requires the native client".into())
    }
}

pub fn load_hongguo_app_series(
    profile_json: String,
    series_id: String,
    proxy_route: String,
) -> Result<HongguoSeries, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        Ok(convert_series(api::app_series(
            &profile_json,
            &series_id,
            &proxy_route,
        )?))
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (profile_json, series_id, proxy_route);
        Err("Hongguo series lookup requires the native client".into())
    }
}

#[cfg(not(target_arch = "wasm32"))]
fn convert_series(series: api::SeriesInfo) -> HongguoSeries {
    HongguoSeries {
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
