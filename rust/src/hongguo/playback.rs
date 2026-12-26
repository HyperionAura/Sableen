//! Parsing of the player-signed `multi_video_model` response.
//!
//! The service returns one model per representation. Only the fields needed to
//! hand a playable, decryptable stream to the local proxy are retained; key
//! material stays inside the Rust process.

use super::aes::cbc_decrypt;
use super::hash::sha512;
use crate::api::library::valid_address;
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use flate2::{Compression, GzBuilder};
use nextjson::Value;
use std::io::Write;
use zeroize::Zeroizing;

const MAX_RESPONSE: usize = 8 << 20;
pub(super) const MAX_MEDIA: u32 = 512 << 20;
const URL_CONSTANT: &str = concat!(
    "4dd4c2e6b83162090e52b3c7a6733ba41cb2462b829ab58a196b39db57177524",
    "f49baf7f08e8d68d26a72e37c1a95a2f1f05a51892aef2949732b62a38aadd58"
);

/// The 7.4.3.32 client sends one gzip-compressed V5 body that references the
/// requested episode through `mixed_video_id_map`. Sign and send these exact
/// bytes. `device_level` stays 1 so the service offers HEVC instead of ByteVC2.
pub fn model_request_body(episode_id: &str) -> Result<Vec<u8>, String> {
    if !(4..=30).contains(&episode_id.len())
        || !episode_id.bytes().all(|byte| byte.is_ascii_digit())
    {
        return Err("invalid Hongguo episode id".into());
    }
    let plaintext = format!(
        concat!(
            r#"{{"biz_param":{{"detail_page_version":0,"device_level":1,"#,
            r#""disable_digg_stat":false,"disable_video_relate_book":false,"#,
            r#""need_all_video_definition":true,"need_mp4_align":false,"#,
            r#""use_os_player":false,"use_server_dns":false,"video_platform":1024}},"#,
            r#""mixed_video_id_map":{{"1004":["{episode_id}"]}},"dr_scene":"player"}}"#
        ),
        episode_id = episode_id
    );
    let mut encoder = GzBuilder::new()
        .mtime(0)
        .operating_system(255)
        .write(Vec::new(), Compression::default());
    encoder
        .write_all(plaintext.as_bytes())
        .map_err(|_| "playback request compression failed")?;
    encoder
        .finish()
        .map_err(|_| "playback request compression failed".into())
}

#[derive(Clone)]
pub struct Stream {
    pub url: String,
    pub backup_url: Option<String>,
    pub size: u32,
    pub height: u32,
    pub width: u32,
    pub codec: String,
    pub hls: bool,
    pub encrypted: bool,
    /// Wrapped key material, zeroized when the model is dropped.
    pub key_material: Zeroizing<String>,
}

pub struct Playback {
    pub duration_ms: u32,
    pub streams: Vec<Stream>,
}

fn rejected(value: &Value) -> bool {
    let status = value
        .get("BaseResp")
        .and_then(|value| value.get("StatusCode"))
        .or_else(|| {
            value
                .get("BaseResp")
                .and_then(|value| value.get("status_code"))
        });
    matches!(status.and_then(number_value), Some(263175 | 263176))
}

fn number_value(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
}

pub fn parse(raw: &[u8], episode_id: &str) -> Result<Playback, String> {
    if raw.len() > MAX_RESPONSE {
        return Err("playback response is too large".into());
    }
    let envelope: Value = nextjson::nextdecode(raw).map_err(|_| "playback response is not JSON")?;
    if let Some(code) = envelope.get("code").or_else(|| envelope.get("Code")) {
        let code = match code {
            Value::String(text) => text.trim().to_owned(),
            value => value
                .as_i64()
                .map(|number| number.to_string())
                .or_else(|| value.as_u64().map(|number| number.to_string()))
                .unwrap_or_default(),
        };
        if !code.is_empty() && code != "0" {
            return Err(format!("playback service code {code}"));
        }
    }
    if rejected(&envelope) {
        return Err("the service rejected the anonymous device".into());
    }
    let data = envelope
        .get("data")
        .ok_or("playback response has no data")?;
    let entry = if let Some(rows) = data.get("video_model_data") {
        rows.get(episode_id)
            .ok_or("playback model is missing for the requested episode")?
    } else {
        let entry = data
            .get("1004")
            .filter(|group| group.as_object().is_some())
            .unwrap_or(data);
        if entry.get("video_model").is_some() {
            entry
        } else {
            entry
                .get(episode_id)
                .ok_or("playback model is missing for the requested episode")?
        }
    };
    let model = entry
        .get("video_model")
        .ok_or("playback model is missing")?;
    let decoded;
    let model = if let Some(text) = model.as_str() {
        decoded = nextjson::from_str::<Value>(text).map_err(|_| "playback model is not JSON")?;
        &decoded
    } else {
        model
    };
    let seed = model
        .get("key_seed")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let duration_ms = model
        .get("video_duration")
        .and_then(|value| {
            value
                .as_f64()
                .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
        })
        .filter(|value| value.is_finite() && *value > 0.0)
        .map(|seconds| (seconds * 1000.0).round() as u32)
        .unwrap_or(0);

    let items = representations(model)?;

    let mut streams = Vec::with_capacity(items.len());
    for item in items {
        let meta = item.get("video_meta").unwrap_or(item);
        let vtype = text_or(meta, item, "vtype");
        let mut stream = Stream {
            url: String::new(),
            backup_url: None,
            size: number_or(meta, item, "size"),
            height: dimension_or(meta, item, "vheight", "height"),
            width: dimension_or(meta, item, "vwidth", "width"),
            codec: text_or(meta, item, "codec_type"),
            hls: vtype.eq_ignore_ascii_case("dash")
                || vtype.eq_ignore_ascii_case("hls")
                || item.get("hls").is_some_and(truthy)
                || !text(item, "m3u8").is_empty(),
            encrypted: false,
            key_material: Zeroizing::new(String::new()),
        };
        let mut candidates = Vec::new();
        for field in ["main_url", "backup_url", "backup_url_1", "backup_url_2"] {
            let value = text(item, field);
            if !value.is_empty() && !candidates.contains(&value) {
                candidates.push(value);
            }
        }
        for value in item
            .get("backup_url_list")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            if !candidates.iter().any(|existing| existing == value) {
                candidates.push(value.to_owned());
            }
        }
        for candidate in candidates {
            let Ok(url) = playback_url(candidate, seed) else {
                continue;
            };
            if !valid_address(&url) || url == stream.url {
                continue;
            }
            if stream.url.is_empty() {
                stream.url = url;
            } else {
                stream.backup_url = Some(url);
                break;
            }
        }
        let info = item.get("encrypt_info");
        let info = info.filter(|value| value.as_object().is_some());
        let field = |name: &str| -> String {
            info.and_then(|value| value.get(name))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| text(item, name))
        };
        let spade = field("spade_a");
        let method = field("encryption_method");
        let kid = field("kid");
        stream.encrypted = !spade.is_empty()
            || !method.is_empty()
            || !kid.is_empty()
            || !text(item, "gear_des_key").is_empty()
            || item.get("check_info").is_some_and(nonempty_json)
            || item.get("encrypt").is_some_and(truthy)
            || item
                .get("encrypt_info")
                .is_some_and(|value| value.as_object().is_none() && !value.is_null())
            || info
                .and_then(|value| value.get("encrypt"))
                .is_some_and(truthy);
        stream.key_material = Zeroizing::new(spade);
        if !stream.url.is_empty() {
            streams.push(stream);
        }
    }
    if streams.is_empty() {
        return Err("playback model has no usable URL".into());
    }
    Ok(Playback {
        duration_ms,
        streams,
    })
}

fn representations(model: &Value) -> Result<Vec<&Value>, String> {
    let items = match model.get("video_list") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(list)) => list.iter().collect(),
        Some(value) => {
            let Some(map) = value.as_object() else {
                return Err("playback video_list is not an array or object".into());
            };
            map.iter().map(|(_, value)| value).collect()
        }
    };
    if !items.is_empty() {
        return Ok(items);
    }
    if model.get("dynamic_video").is_some() {
        return Err(
            "playback model uses DASH with a separate audio track; a single MP4 is required".into(),
        );
    }
    Err("playback model contains no representations".into())
}

impl Stream {
    pub fn short_edge(&self) -> u32 {
        self.width.min(self.height)
    }
}

impl Playback {
    /// One muxed MP4 per short edge, in descending order. Unknown dimensions
    /// remain playable only as a last resort and never create a menu entry.
    pub fn playable(mut self) -> Vec<Stream> {
        self.streams.retain(|stream| {
            let codec = stream.codec.to_ascii_lowercase();
            !stream.hls
                && stream.size <= MAX_MEDIA
                && !codec.contains("bytevc2")
                && !codec.contains("bvc2")
                && (!stream.encrypted || !stream.key_material.is_empty())
        });
        self.streams.sort_by(|left, right| {
            right
                .short_edge()
                .cmp(&left.short_edge())
                .then_with(|| codec_rank(&left.codec).cmp(&codec_rank(&right.codec)))
                .then_with(|| right.size.cmp(&left.size))
        });
        self.streams.dedup_by_key(|s| s.short_edge());
        self.streams
    }
}

/// For a missing preference, use the next lower quality or the smallest
/// known size. Zero requests the highest available quality.
pub fn select(streams: &[Stream], preferred: u32) -> Option<usize> {
    let known = streams.iter().take_while(|s| s.short_edge() > 0).count();
    if preferred == 0 || known == 0 {
        return (!streams.is_empty()).then_some(0);
    }
    Some(
        streams[..known]
            .iter()
            .position(|s| s.short_edge() <= preferred)
            .unwrap_or(known - 1),
    )
}

fn number(value: &Value, name: &str) -> Option<u32> {
    let value = value.get(name)?;
    value
        .as_u64()
        .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
        .and_then(|value| u32::try_from(value).ok())
}

fn number_or(primary: &Value, fallback: &Value, name: &str) -> u32 {
    number(primary, name)
        .or_else(|| number(fallback, name))
        .unwrap_or(0)
}

fn dimension_or(primary: &Value, fallback: &Value, first: &str, second: &str) -> u32 {
    number(primary, first)
        .or_else(|| number(primary, second))
        .or_else(|| number(fallback, first))
        .or_else(|| number(fallback, second))
        .unwrap_or(0)
}

fn text(value: &Value, name: &str) -> String {
    value
        .get(name)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_owned()
}

fn text_or(primary: &Value, fallback: &Value, name: &str) -> String {
    let value = text(primary, name);
    if value.is_empty() {
        text(fallback, name)
    } else {
        value
    }
}

fn truthy(value: &Value) -> bool {
    match value {
        Value::Bool(value) => *value,
        Value::Number(value) => value.as_f64() != 0.0,
        Value::String(value) => matches!(value.trim(), "1" | "true"),
        Value::Array(value) => !value.is_empty(),
        Value::Object(_) => true,
        Value::Null => false,
    }
}

fn nonempty_json(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::String(value) => !value.trim().is_empty(),
        Value::Array(value) => !value.is_empty(),
        Value::Object(value) => !value.is_empty(),
        _ => true,
    }
}

fn codec_rank(codec: &str) -> u8 {
    let codec = codec.to_ascii_lowercase();
    if matches!(codec.as_str(), "h264" | "avc" | "avc1") {
        0
    } else if matches!(
        codec.as_str(),
        "hevc" | "h265" | "hvc1" | "hev1" | "bytevc1"
    ) {
        1
    } else {
        2
    }
}

fn playback_url(value: String, seed: &str) -> Result<String, String> {
    let cleaned = value
        .trim()
        .replace("\\/", "/")
        .replace("\\u0026", "&")
        .replace("&amp;", "&");
    let value = cleaned.trim();
    if value.starts_with("https://") || value.starts_with("http://") {
        return Ok(value.to_owned());
    }
    let mut raw = decode_base64(value)?;
    if raw.is_empty() {
        return Err("empty playback URL".into());
    }
    if raw[0] == 0xa8 {
        if raw.len() < 5 || raw[2] != 1 || raw[3] != 0 {
            return Err("invalid playback URL envelope".into());
        }
        let cipher_len = (raw.len() - 4) / 16 * 16;
        if cipher_len == 0 {
            return Err("playback URL ciphertext is truncated".into());
        }
        let seed = decode_base64(seed)?;
        if seed.is_empty() {
            return Err("playback URL seed is missing".into());
        }
        let first = sha512(&seed);
        let mut material = Vec::with_capacity(128);
        material.extend_from_slice(&first);
        material.extend_from_slice(&hex::decode(URL_CONSTANT).expect("URL constant"));
        let key = sha512(&material);
        let mut plain = cbc_decrypt(&key[..16], &key[16..32], &raw[4..4 + cipher_len]);
        let padding = plain.last().copied().unwrap_or(0) as usize;
        if (1..=16).contains(&padding) && padding <= plain.len() {
            plain.truncate(plain.len() - padding);
        }
        raw = plain;
    }
    let decoded = String::from_utf8_lossy(&raw);
    let decoded = decoded.trim_matches('\0').trim();
    if !decoded.starts_with("https://") && !decoded.starts_with("http://") {
        return Err("playback URL is not HTTP(S)".into());
    }
    Ok(decoded.to_owned())
}

fn decode_base64(value: &str) -> Result<Vec<u8>, String> {
    // The service emits both standard (+/) and URL-safe (-_) alphabets. The
    // reference decoder normalizes before using the unpadded URL alphabet.
    let value = value.trim().trim_end_matches('=');
    let normalized = value.replace('+', "-").replace('/', "_");
    URL_SAFE_NO_PAD
        .decode(normalized)
        .map_err(|_| "invalid playback base64".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read as _;

    #[test]
    fn v5_body_is_gzip_and_identifies_only_the_requested_episode() {
        let body = model_request_body("7704592626271390745").unwrap();
        let mut plain = String::new();
        flate2::read::GzDecoder::new(body.as_slice())
            .read_to_string(&mut plain)
            .unwrap();
        assert!(plain.contains(r#""mixed_video_id_map":{"1004":["7704592626271390745"]}"#));
        assert!(plain.contains(r#""device_level":1"#));
        assert!(plain.contains(r#""need_all_video_definition":true"#));
        assert!(plain.contains(r#""dr_scene":"player""#));
        assert!(model_request_body("123").is_err());
        assert!(model_request_body("1234x").is_err());
    }

    fn model(video_list: &str) -> Vec<u8> {
        format!(
            r#"{{"code":"0","data":{{"1004":{{"12345":{{"video_model":{{"video_duration":12,"video_list":{video_list}}}}}}}}}}}"#
        )
        .into_bytes()
    }

    #[test]
    fn accepts_standard_base64_in_playback_urls() {
        assert_eq!(decode_base64("a/j/").unwrap(), [0x6b, 0xf8, 0xff]);
        assert_eq!(decode_base64("a_j_").unwrap(), [0x6b, 0xf8, 0xff]);
    }

    #[test]
    fn prefers_h264_at_the_same_quality_and_cleans_json_escaped_urls() {
        let raw = model(
            r#"[
              {"main_url":"https:\\/\\/cdn.example\\/hevc.mp4?\\u0026a=1&amp;b=2","vwidth":1280,"vheight":720,"size":900,"codec_type":"bytevc1"},
              {"main_url":"https://cdn.example/h264.mp4","vwidth":1280,"vheight":720,"size":500,"codec_type":"h264"},
              {"main_url":"https://cdn.example/bytevc2.mp4","vwidth":1280,"vheight":720,"size":2000,"codec_type":"bytevc2"}
            ]"#,
        );
        let streams = parse(&raw, "12345").unwrap().playable();
        assert_eq!(streams.len(), 1);
        assert_eq!(streams[0].url, "https://cdn.example/h264.mp4");
        assert_eq!(streams[0].codec, "h264");
        assert_eq!(
            playback_url(
                r"https:\/\/cdn.example\/v.mp4?a=1\u0026b=2&amp;c=3".into(),
                ""
            )
            .unwrap(),
            "https://cdn.example/v.mp4?a=1&b=2&c=3"
        );
    }

    #[test]
    fn accepts_video_list_objects_and_direct_metadata() {
        let raw = model(
            r#"{"720p":{"main_url":"https://cdn.example/high.mp4","vheight":720,"vwidth":1280,"size":4096,"codec_type":"h264"}}"#,
        );
        let parsed = parse(&raw, "12345").unwrap();
        let stream = parsed.playable().remove(0);
        assert_eq!(stream.url, "https://cdn.example/high.mp4");
        assert_eq!(
            (stream.width, stream.height, stream.size),
            (1280, 720, 4096)
        );
        assert_eq!(stream.codec, "h264");
    }

    #[test]
    fn keeps_one_distinct_public_mirror_of_the_selected_rendition() {
        let raw = model(
            r#"[
              {"main_url":"https://cdn.example/high","backup_url":"https://cdn.example/high","backup_url_1":"https://127.0.0.1/local","backup_url_2":"https://mirror.example/high","vwidth":1280,"vheight":720},
              {"main_url":"https://cdn.example/low","backup_url":"http://mirror.example/low","vwidth":854,"vheight":480}
            ]"#,
        );
        let streams = parse(&raw, "12345").unwrap().playable();
        assert_eq!(streams[0].url, "https://cdn.example/high");
        assert_eq!(
            streams[0].backup_url.as_deref(),
            Some("https://mirror.example/high")
        );
        assert!(streams[1].backup_url.is_none());
    }

    #[test]
    fn quality_is_selected_by_short_edge_from_safe_muxed_streams() {
        let raw = model(
            r#"[
          {"main_url":"https://cdn.example/portrait","vwidth":720,"vheight":1280,"size":200},
          {"main_url":"https://cdn.example/smaller","vwidth":720,"vheight":1280,"size":100},
          {"main_url":"https://cdn.example/high","vwidth":1922,"vheight":1080},
          {"main_url":"https://127.0.0.1/private","vwidth":2560,"vheight":1440},
          {"main_url":"http://cdn.example/unsafe","backup_url":"https://cdn.example/low","vwidth":480,"vheight":854},
          {"main_url":"https://cdn.example/oversize","vwidth":3840,"vheight":2160,"size":536870913},
          {"main_url":"https://cdn.example/hls","vtype":"hls","vwidth":960,"vheight":540},
          {"main_url":"https://cdn.example/bvc2","codec_type":"ByteVC2","vwidth":640,"vheight":360},
          {"main_url":"https://cdn.example/unknown"}
        ]"#,
        );
        let streams = parse(&raw, "12345").unwrap().playable();
        assert_eq!(
            streams.iter().map(Stream::short_edge).collect::<Vec<_>>(),
            [1080, 720, 480, 0]
        );
        assert_eq!(streams[1].url, "https://cdn.example/portrait");
        assert_eq!(streams[2].url, "https://cdn.example/low");
        assert_eq!(select(&streams, 0), Some(0));
        assert_eq!(select(&streams, 720), Some(1));
        assert_eq!(select(&streams, 600), Some(2));
        assert_eq!(select(&streams, 540), Some(2));
        assert_eq!(select(&streams[..2], 540), Some(1));
        assert_eq!(select(&streams, 360), Some(2));
        assert_eq!(select(&streams[3..], 720), Some(0));
        assert_eq!(select(&[], 720), None);
    }

    #[test]
    fn long_episode_uses_compatible_media_above_the_transcoder_cap() {
        let raw = br#"{"data":{"video_model":{"video_duration":190.5,"video_list":[
          {"main_url":"https://cdn.example/bytevc2","codec_type":"ByteVC2","vwidth":1920,"vheight":1080},
          {"main_url":"https://cdn.example/avc","codec_type":"h264","vwidth":1280,"vheight":720,"size":157286400}
        ]}}}"#;
        let playback = parse(raw, "12345").unwrap();
        assert_eq!(playback.duration_ms, 190_500);
        let streams = playback.playable();
        assert_eq!(streams.len(), 1);
        assert_eq!(streams[0].url, "https://cdn.example/avc");
        assert_eq!(streams[0].size, 150 << 20);
    }

    #[test]
    fn a_dynamic_audio_model_is_rejected_instead_of_playing_silent_video() {
        let raw = br#"{"code":"0","data":{"1004":{"12345":{"video_model":{"video_duration":12,"dynamic_video":{"dynamic_video_list":[{"main_url":"https://cdn.example/v.mp4"}],"dynamic_audio_list":[{"main_url":"https://cdn.example/a.m4a"}]}}}}}}}"#;
        assert!(parse(raw, "12345").is_err());
    }

    #[test]
    fn a_representation_without_recoverable_key_material_is_not_selected() {
        let raw = model(
            r#"[{"main_url":"https://cdn.example/v.mp4","video_meta":{"vheight":1080,"size":9000,"codec_type":"h264"},"encrypt_info":{"kid":"kid"}}]"#,
        );
        let parsed = parse(&raw, "12345").unwrap();
        assert!(parsed.playable().is_empty());
    }

    #[test]
    fn video_tab_response_selects_the_requested_video_model() {
        let raw = br#"{"code":0,"data":{"video_model_data":{
          "12345":{"video_model":"{\"video_duration\":21,\"video_list\":[{\"main_url\":\"https://cdn.example/tab.mp4\",\"vwidth\":720,\"vheight\":1280,\"size\":4096,\"codec_type\":\"h264\",\"backup_url_list\":[\"https://mirror.example/tab.mp4\"]}]}"},
          "99999":{"video_model":{"video_duration":9,"video_list":[]}}
        }}}"#;
        let parsed = parse(raw, "12345").unwrap();
        assert_eq!(parsed.duration_ms, 21000);
        let stream = parsed.playable().remove(0);
        assert_eq!(stream.url, "https://cdn.example/tab.mp4");
        assert_eq!(
            stream.backup_url.as_deref(),
            Some("https://mirror.example/tab.mp4")
        );
        assert_eq!((stream.width, stream.height), (720, 1280));
        assert!(parse(raw, "54321").is_err());
    }

    #[test]
    fn rejected_device_status_is_classified() {
        let raw = br#"{"BaseResp":{"StatusCode":263175},"code":0}"#;
        let envelope = nextjson::nextdecode::<Value>(raw).unwrap();
        assert!(rejected(&envelope));
        let raw = br#"{"BaseResp":{"StatusCode":0},"code":0}"#;
        let envelope = nextjson::nextdecode::<Value>(raw).unwrap();
        assert!(!rejected(&envelope));
    }
}
