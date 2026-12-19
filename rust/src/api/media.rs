/// Open a seekable loopback stream for a CENC MP4 with publisher-supplied content keys.
pub fn open_cenc_playback(
    source: String,
    size: u32,
    keys_json: String,
    proxy_route: String,
) -> Result<String, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        crate::cenc::open(source, size, keys_json, &proxy_route).map_err(|e| e.to_string())
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (source, size, keys_json, proxy_route);
        Err("local CENC playback requires the native player".into())
    }
}

/// Open a stream using a temporary license from the publisher's Clear Key endpoint.
pub fn open_licensed_cenc_playback(
    source: String,
    size: u32,
    license_url: String,
    media_route: String,
    license_route: String,
) -> Result<String, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        crate::cenc::open_licensed(source, size, &license_url, &media_route, &license_route)
            .map_err(|e| e.to_string())
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (source, size, license_url, media_route, license_route);
        Err("local CENC playback requires the native player".into())
    }
}

pub fn close_cenc_playback(url: String) {
    #[cfg(not(target_arch = "wasm32"))]
    crate::cenc::close(&url);
    #[cfg(target_arch = "wasm32")]
    let _ = url;
}

/// Prepare a range-backed session for an unencrypted, non-fragmented MP4.
pub fn open_progressive_playback(
    source: String,
    size: u32,
    proxy_route: String,
) -> Result<String, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        crate::cenc::open_progressive(source, size, &proxy_route).map_err(|e| e.to_string())
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (source, size, proxy_route);
        Err("loopback playback requires the native player".into())
    }
}

/// Fetch one bounded batch. The caller checks foreground playback between batches.
pub fn prefetch_playback_block(
    url: String,
    directory: String,
    percent: u32,
) -> Result<bool, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        crate::cenc::prefetch(&url, &directory, percent).map_err(|e| e.to_string())
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (url, directory, percent);
        Err("loopback playback requires the native player".into())
    }
}

/// End offsets covering the first 10, 20, 30, 40 and 50 percent of an MP4.
pub fn mp4_prefix_lengths(moov: Vec<u8>, size: u32) -> Result<Vec<u32>, String> {
    crate::mp4::prefix_lengths(&moov, size as usize)
        .map(|ends| ends.map(|end| end as u32).to_vec())
        .map_err(|e| e.to_string())
}
