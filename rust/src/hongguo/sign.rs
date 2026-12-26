//! App request signing. Playback prefers the V5 POST layout with `x-medusa`
//! and keeps the player-only Argus/Ladon `video_tab` GET as a fallback. Guest
//! registration, details and search keep their captured layouts.

use super::hash;
use super::helios;
use super::medusa;
use super::player_sign;
use super::tt;
use crate::hongguo::profile::Profile;

/// Ordered query for the non-playback player APIs, matching the reference
/// client. `ts` and `_rticket` are appended by `sign_standard`.
pub fn device_pairs(profile: &Profile) -> Vec<(String, String)> {
    let device = &profile.device;
    let (kind, pad) = ("phone", "0");
    vec![
        ("iid".into(), profile.install_id.clone()),
        ("device_id".into(), profile.device_id.clone()),
        ("ac".into(), "wifi".into()),
        ("channel".into(), device.channel.clone()),
        ("aid".into(), "8662".into()),
        ("app_name".into(), "novelread".into()),
        ("cdid".into(), profile.cdid.clone()),
        ("version_code".into(), tt::VERSION_CODE.into()),
        ("version_name".into(), tt::VERSION_NAME.into()),
        ("device_platform".into(), "android".into()),
        ("os".into(), "android".into()),
        ("ssmix".into(), "a".into()),
        ("device_type".into(), device.model.clone()),
        ("device_brand".into(), device.brand.clone()),
        ("language".into(), "zh".into()),
        ("os_api".into(), device.os_api.to_string()),
        ("os_version".into(), device.os_version.clone()),
        ("manifest_version_code".into(), tt::VERSION_CODE.into()),
        ("resolution".into(), device.resolution.clone()),
        ("dpi".into(), device.dpi.to_string()),
        ("update_version_code".into(), tt::VERSION_CODE.into()),
        ("host_abi".into(), "arm64-v8a".into()),
        ("dragon_device_type".into(), kind.into()),
        ("pv_player".into(), tt::VERSION_CODE.into()),
        ("compliance_status".into(), "0".into()),
        ("need_personal_recommend".into(), "1".into()),
        ("player_so_load".into(), "1".into()),
        ("is_android_pad_screen".into(), pad.into()),
        ("openudid".into(), profile.openudid.clone()),
    ]
}

pub struct Signed {
    pub query: String,
    pub headers: Vec<(String, String)>,
    pub ticket: String,
}

/// Signs a non-playback request with the standard player query layout.
/// `ts` and `_rticket` are appended in the reference client's order.
pub fn sign_standard(
    profile: &Profile,
    mut values: Vec<(String, String)>,
    body: &[u8],
    now_millis: i64,
) -> Result<Signed, String> {
    let ts_slot = values.len();
    values.push(("ts".into(), String::new()));
    let ticket_slot = values.len();
    values.push(("_rticket".into(), String::new()));
    for offset in 0..1024i64 {
        let ticket = now_millis + offset;
        let ts = u32::try_from(ticket / 1000).map_err(|_| "system clock is out of range")?;
        values[ts_slot].1 = ts.to_string();
        values[ticket_slot].1 = ticket.to_string();
        let query = encode_query(&values);
        let Some(input) = medusa::Input::new(&query, Some(body), ts) else {
            continue;
        };
        let random = entropy()?;
        let env = medusa::Env::for_request(&query, &profile.device_id, ticket);
        let headers = vec![
            ("x-khronos".into(), ts.to_string()),
            ("x-helios".into(), helios::helios(ts, random.helios)),
            (
                "x-medusa".into(),
                medusa::assemble(&input, &profile.device_id, &env, random.medusa),
            ),
            (
                "Content-Type".into(),
                "application/json; charset=UTF-8".into(),
            ),
            ("x-ss-stub".into(), hex::encode_upper(hash::md5(body))),
        ];
        return Ok(Signed {
            query,
            headers,
            ticket: ticket.to_string(),
        });
    }
    Err("standard request signing branch unavailable".into())
}

const TAB_VERSION_CODE: &str = "74332";
const TAB_VERSION_NAME: &str = "7.4.3.32";
const TAB_CHANNEL: &str = "vivo_8662_64";
const TAB_DEVICE_TYPE: &str = "PGT-AN10";
const TAB_OS_VERSION: &str = "12";

/// The player request identifies as the 7.1.3.32 playback client, matching
/// hongguo-open-player PR #143 while the query carries the 7.4.3.32 layout.
pub const VIDEO_TAB_USER_AGENT: &str = "com.phoenix.read/71332 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)";

fn video_tab_query(
    profile: &Profile,
    episode_id: &str,
    timestamp: u64,
    ticket: i64,
) -> Vec<(String, String)> {
    vec![
        ("aid".into(), "8662".into()),
        ("app_name".into(), "novelread".into()),
        ("version_code".into(), TAB_VERSION_CODE.into()),
        ("version_name".into(), TAB_VERSION_NAME.into()),
        ("channel".into(), TAB_CHANNEL.into()),
        ("device_platform".into(), "android".into()),
        ("device_type".into(), TAB_DEVICE_TYPE.into()),
        ("os_version".into(), TAB_OS_VERSION.into()),
        ("update_version_code".into(), TAB_VERSION_CODE.into()),
        ("iid".into(), profile.install_id.clone()),
        ("cdid".into(), profile.cdid.clone()),
        ("device_id".into(), profile.device_id.clone()),
        ("video_id".into(), episode_id.to_owned()),
        ("video_id_type".into(), "0".into()),
        ("device_level".into(), "1".into()),
        ("need_all_video_definition".into(), "1".into()),
        ("need_mp4_align".into(), "0".into()),
        ("use_os_player".into(), "0".into()),
        ("video_platform".into(), "1024".into()),
        ("source".into(), "0".into()),
        ("from_video_id".into(), String::new()),
        ("ts".into(), timestamp.to_string()),
        ("_rticket".into(), ticket.to_string()),
    ]
}

const PLAYBACK_VERSION_CODE: &str = "74332";
const PLAYBACK_VERSION_NAME: &str = "7.4.3.32";

fn playback_v5_query(profile: &Profile) -> Vec<(String, String)> {
    let device = &profile.device;
    vec![
        ("device_platform".into(), "android".into()),
        ("os".into(), "android".into()),
        ("ssmix".into(), "a".into()),
        ("_rticket".into(), String::new()),
        ("cdid".into(), profile.cdid.clone()),
        ("channel".into(), device.channel.clone()),
        ("aid".into(), "8662".into()),
        ("app_name".into(), "novelread".into()),
        ("version_code".into(), PLAYBACK_VERSION_CODE.into()),
        ("version_name".into(), PLAYBACK_VERSION_NAME.into()),
        ("manifest_version_code".into(), PLAYBACK_VERSION_CODE.into()),
        ("update_version_code".into(), PLAYBACK_VERSION_CODE.into()),
        ("resolution".into(), device.resolution.clone()),
        ("dpi".into(), device.dpi.to_string()),
        ("device_type".into(), device.model.clone()),
        ("device_brand".into(), device.brand.clone()),
        ("language".into(), "zh".into()),
        ("os_api".into(), device.os_api.to_string()),
        ("os_version".into(), device.os_version.clone()),
        ("ac".into(), "wifi".into()),
        ("host_abi".into(), "arm64-v8a".into()),
        ("dragon_device_type".into(), "phone".into()),
        ("pv_player".into(), PLAYBACK_VERSION_CODE.into()),
        ("compliance_status".into(), "0".into()),
        ("need_personal_recommend".into(), "1".into()),
        ("player_so_load".into(), "1".into()),
        ("is_android_pad_screen".into(), "0".into()),
        ("iid".into(), profile.install_id.clone()),
        ("device_id".into(), profile.device_id.clone()),
    ]
}

/// Signs the V5 POST playback request. The gzip body is signed byte-for-byte,
/// and `_rticket` advances only until the V5 digest selects a supported branch.
pub fn sign_playback_v5(profile: &Profile, body: &[u8], now_millis: i64) -> Result<Signed, String> {
    let base = u64::try_from(now_millis).map_err(|_| "system clock is out of range")?;
    let timestamp = u32::try_from(base / 1000).map_err(|_| "system clock is out of range")?;
    let mut values = playback_v5_query(profile);
    let ticket_slot = values
        .iter()
        .position(|(name, _)| name == "_rticket")
        .ok_or("playback ticket slot missing")?;
    for offset in 0..1024u64 {
        let ticket = base
            .checked_add(offset)
            .ok_or("system clock is out of range")?;
        values[ticket_slot].1 = ticket.to_string();
        let query = encode_query(&values);
        let Some(input) = medusa::Input::new(&query, Some(body), timestamp) else {
            continue;
        };
        let random = entropy()?;
        let env = medusa::Env::for_request(&query, &profile.device_id, now_millis + offset as i64);
        let headers = vec![
            ("x-khronos".into(), timestamp.to_string()),
            ("x-helios".into(), helios::helios(timestamp, random.helios)),
            (
                "x-medusa".into(),
                medusa::assemble(&input, &profile.device_id, &env, random.medusa),
            ),
            (
                "Content-Type".into(),
                "application/json; charset=utf-8".into(),
            ),
            ("x-ss-stub".into(), hex::encode_upper(hash::md5(body))),
        ];
        return Ok(Signed {
            query,
            headers,
            ticket: ticket.to_string(),
        });
    }
    Err("playback V5 signing branch unavailable".into())
}

/// User-Agent of the 7.4.3.32 client that sends the V5 playback request.
pub fn playback_user_agent(profile: &Profile) -> String {
    format!(
        "com.phoenix.read/{} (Linux; U; Android {}; zh_CN; {}; Build/{}; Cronet/TTNetVersion:8d40f833 2026-03-03 QuicVersion:21ac1950 2025-11-18)",
        PLAYBACK_VERSION_CODE,
        profile.device.os_version,
        profile.device.model,
        profile.device.build
    )
}

/// Signs a GET `video_tab` playback request with the player's Argus/Ladon
/// headers. The query order and percent-encoding are part of the signature.
pub fn sign_video_tab(
    profile: &Profile,
    episode_id: &str,
    now_millis: i64,
) -> Result<Signed, String> {
    let ticket = u64::try_from(now_millis).map_err(|_| "system clock is out of range")?;
    let timestamp = ticket / 1000;
    let values = video_tab_query(profile, episode_id, timestamp, now_millis);
    let query = encode_player_query(&values);
    let headers = player_sign::sign_player(&query, timestamp)?;
    Ok(Signed {
        query,
        headers,
        ticket: timestamp
            .checked_mul(1000)
            .ok_or("system clock is out of range")?
            .to_string(),
    })
}

fn encode_player_query(values: &[(String, String)]) -> String {
    let mut out = String::new();
    for (i, (key, value)) in values.iter().enumerate() {
        if i > 0 {
            out.push('&');
        }
        encode_player_component(key, &mut out);
        out.push('=');
        encode_player_component(value, &mut out);
    }
    out
}

fn encode_player_component(value: &str, out: &mut String) {
    const UNRESERVED: &[u8] = b"-_.~*";
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || UNRESERVED.contains(&byte) {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
}

/// Signed App keyword search. The search API uses the 7.2.2.32 request layout,
/// keeps `ts` fixed while the ticket advances and requires the branch-0 digest.
/// The query order is part of the signature.
pub fn sign_search(
    profile: &Profile,
    keyword: &str,
    offset: u64,
    search_id: &str,
    passback: &str,
    now_millis: i64,
) -> Result<Signed, String> {
    use base64::Engine as _;
    let ts = u32::try_from(now_millis / 1000).map_err(|_| "system clock is out of range")?;
    let mut values = vec![
        ("ac".into(), "wifi".into()),
        ("channel".into(), "update_64".into()),
        ("aid".into(), "8662".into()),
        ("app_name".into(), "novelread".into()),
        ("version_code".into(), "72232".into()),
        ("version_name".into(), "7.2.2.32".into()),
        ("device_platform".into(), "android".into()),
        ("os".into(), "android".into()),
        ("ssmix".into(), "a".into()),
        ("device_type".into(), "25053RT47C".into()),
        ("device_brand".into(), "Redmi".into()),
        ("language".into(), "zh".into()),
        ("os_api".into(), "36".into()),
        ("os_version".into(), "16".into()),
        ("manifest_version_code".into(), "72232".into()),
        ("resolution".into(), "1280*2772".into()),
        ("dpi".into(), "520".into()),
        ("update_version_code".into(), "72232".into()),
        ("host_abi".into(), "arm64-v8a".into()),
        ("dragon_device_type".into(), "phone".into()),
        ("pv_player".into(), "72232".into()),
        ("compliance_status".into(), "0".into()),
        ("need_personal_recommend".into(), "1".into()),
        ("player_so_load".into(), "1".into()),
        ("is_android_pad_screen".into(), "0".into()),
        ("iid".into(), profile.install_id.clone()),
        ("device_id".into(), profile.device_id.clone()),
        ("cdid".into(), profile.cdid.clone()),
        ("query".into(), keyword.chars().take(80).collect()),
        ("count".into(), "20".into()),
        ("tab_type".into(), "11".into()),
        ("bookshelf_search_plan".into(), "4".into()),
        ("use_correct".into(), "true".into()),
        ("user_is_login".into(), "0".into()),
    ];
    if !search_id.is_empty() {
        values.push(("search_id".into(), search_id.to_owned()));
    }
    if !passback.is_empty() {
        values.push(("passback".into(), passback.to_owned()));
    }
    values.push(("offset".into(), offset.to_string()));
    values.push(("ts".into(), ts.to_string()));
    values.push(("_rticket".into(), String::new()));
    let ticket_slot = values.len() - 1;
    for ticket_offset in 0..4096i64 {
        let ticket = now_millis + ticket_offset;
        values[ticket_slot].1 = ticket.to_string();
        let query = encode_query(&values);
        let Some(input) = medusa::Input::new(&query, None, ts) else {
            continue;
        };
        if input.variant() != 12 {
            continue;
        }
        let random = entropy()?;
        let env = medusa::Env::for_request(&query, &profile.device_id, ticket);
        let headers = vec![
            ("x-khronos".into(), ts.to_string()),
            ("x-helios".into(), helios::helios(ts, random.helios)),
            (
                "x-medusa".into(),
                medusa::assemble(&input, &profile.device_id, &env, random.medusa),
            ),
            (
                "x-argus".into(),
                base64::engine::general_purpose::STANDARD.encode(ts.to_le_bytes()),
            ),
            (
                "x-ladon".into(),
                base64::engine::general_purpose::STANDARD.encode(ts.to_be_bytes()),
            ),
        ];
        return Ok(Signed {
            query,
            headers,
            ticket: ticket.to_string(),
        });
    }
    Err("App search signing branch unavailable".into())
}

struct Entropy {
    medusa: medusa::Random,
    helios: u32,
}

fn entropy() -> Result<Entropy, String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|_| "secure random unavailable")?;
    let word = |at: usize| u32::from_le_bytes(bytes[at..at + 4].try_into().expect("random word"));
    Ok(Entropy {
        medusa: medusa::Random {
            message: word(0) & 0x7fff_ffff,
            key: word(4) & 0x7fff_ffff,
            packed: word(8) & 0x7fff_ffff,
        },
        helios: word(12),
    })
}

fn encode_query(values: &[(String, String)]) -> String {
    let mut out = String::new();
    for (i, (key, value)) in values.iter().enumerate() {
        if i > 0 {
            out.push('&');
        }
        encode_component(key, &mut out);
        out.push('=');
        encode_component(value, &mut out);
    }
    out
}

fn encode_component(value: &str, out: &mut String) {
    const UNRESERVED: &[u8] = b"-_.!~*'()";
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || UNRESERVED.contains(&byte) {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
}

/// The standard player APIs identify as the captured 7.3.9.32 install.
pub fn standard_user_agent(profile: &Profile) -> String {
    format!(
        "com.phoenix.read/{} (Linux; U; Android {}; zh_CN; {}; Build/{}; Cronet/TTNetVersion:8d40f833 2026-03-03 QuicVersion:21ac1950 2025-11-18)",
        tt::VERSION_CODE,
        profile.device.os_version,
        profile.device.model,
        profile.device.build
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn video_tab_query_matches_the_player_request_order() {
        let profile = Profile::new().unwrap();
        let signed = sign_video_tab(&profile, "7706112726304558105", 1_763_460_000_123).unwrap();
        let keys = signed
            .query
            .split('&')
            .filter_map(|pair| pair.split_once('=').map(|(key, _)| key))
            .collect::<Vec<_>>();
        assert_eq!(
            keys,
            [
                "aid",
                "app_name",
                "version_code",
                "version_name",
                "channel",
                "device_platform",
                "device_type",
                "os_version",
                "update_version_code",
                "iid",
                "cdid",
                "device_id",
                "video_id",
                "video_id_type",
                "device_level",
                "need_all_video_definition",
                "need_mp4_align",
                "use_os_player",
                "video_platform",
                "source",
                "from_video_id",
                "ts",
                "_rticket",
            ]
        );
        assert!(signed.query.contains("version_name=7.4.3.32"));
        assert!(signed.query.contains("version_code=74332"));
        assert!(signed.query.contains("ts=1763460000"));
        assert!(signed.query.contains("_rticket=1763460000123"));
        assert!(signed.query.contains("video_id=7706112726304558105"));
        assert!(signed.headers.iter().any(|(name, _)| name == "x-argus"));
        assert!(signed.headers.iter().any(|(name, _)| name == "x-ladon"));
        assert!(signed.headers.iter().any(|(name, _)| name == "x-khronos"));
        assert!(
            signed
                .headers
                .iter()
                .any(|(name, _)| name == "x-ss-req-ticket")
        );
        assert!(!signed.headers.iter().any(|(name, _)| name == "x-medusa"));
        assert!(!signed.headers.iter().any(|(name, _)| name == "x-helios"));
        assert!(!signed.headers.iter().any(|(name, _)| name == "x-ss-stub"));
        assert_eq!(signed.ticket, "1763460000000");
    }

    #[test]
    fn v5_playback_uses_medusa_without_legacy_headers() {
        let mut profile = Profile::new().unwrap();
        profile.device_id = "9007199254740993".into();
        profile.install_id = "9007199254740995".into();
        let signed = sign_playback_v5(&profile, b"gzip-body", 1_763_460_000_123).unwrap();
        let keys = signed
            .query
            .split('&')
            .filter_map(|pair| pair.split_once('=').map(|(key, _)| key))
            .collect::<Vec<_>>();
        assert_eq!(
            keys,
            [
                "device_platform",
                "os",
                "ssmix",
                "_rticket",
                "cdid",
                "channel",
                "aid",
                "app_name",
                "version_code",
                "version_name",
                "manifest_version_code",
                "update_version_code",
                "resolution",
                "dpi",
                "device_type",
                "device_brand",
                "language",
                "os_api",
                "os_version",
                "ac",
                "host_abi",
                "dragon_device_type",
                "pv_player",
                "compliance_status",
                "need_personal_recommend",
                "player_so_load",
                "is_android_pad_screen",
                "iid",
                "device_id",
            ]
        );
        assert!(signed.query.contains("version_name=7.4.3.32"));
        assert!(signed.query.contains("version_code=74332"));
        assert!(signed.query.contains("iid=9007199254740995"));
        assert!(signed.query.contains("device_id=9007199254740993"));
        assert!(signed.query.contains("resolution=1200*2670"));
        assert!(!signed.query.contains("&ts="));
        let ticket = signed.query.split("&_rticket=").nth(1).unwrap();
        let ticket = ticket.split('&').next().unwrap();
        assert!(ticket.parse::<i64>().unwrap() >= 1_763_460_000_123);
        let header = |name: &str| {
            signed
                .headers
                .iter()
                .find_map(|(key, value)| (key == name).then_some(value.as_str()))
        };
        assert_eq!(header("x-khronos"), Some("1763460000"));
        assert_eq!(
            header("Content-Type"),
            Some("application/json; charset=utf-8")
        );
        assert_eq!(
            header("x-ss-stub"),
            Some(
                hash::md5(b"gzip-body")
                    .iter()
                    .map(|b| format!("{b:02X}"))
                    .collect::<String>()
                    .as_str()
            )
        );
        assert!(!header("x-medusa").unwrap_or_default().is_empty());
        assert!(!header("x-helios").unwrap_or_default().is_empty());
        for legacy in ["x-argus", "x-ladon", "x-gorgon", "x-ss-req-ticket"] {
            assert_eq!(header(legacy), None, "{legacy}");
        }
        assert!(playback_user_agent(&profile).starts_with("com.phoenix.read/74332 "));
    }

    #[test]
    fn query_keeps_the_ticket_slot_and_escapes_like_the_sdk() {
        let values = vec![
            ("a".to_string(), "1".to_string()),
            ("_rticket".to_string(), "123".to_string()),
            ("q".to_string(), "a b&c".to_string()),
        ];
        assert_eq!(encode_query(&values), "a=1&_rticket=123&q=a%20b%26c");
    }
}
