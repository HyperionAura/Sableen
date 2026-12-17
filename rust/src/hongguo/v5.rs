//! Current V5 playback signing used by the `video_tab` GET endpoint.
//!
//! Query values and medusa layout follow the 7.3.9.32 playback client. The
//! older `medusa` module remains for the search and detail APIs.

use super::aes::encrypt_playback_v5;
use super::f13;
use super::hash::{le32, md5, sm3};
use super::medusa::{Random, key_hash, xmxor};
use super::proto;
use super::tt;
use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use std::sync::OnceLock;

const MAGIC: &str = "2d4b4fca49750d433fb5ae2c226dcc56";
const LICENSE: &str = "646637794";
const SIGN_KEY: &str = "b23c2a470a20d105dc3f8c4438f8272ed46d6c89ffdcdedd5108698d26e9489d";
const DEVICE_BRAND: &str = "HONOR";

pub(super) struct Input {
    query_sm3: [u8; 32],
    digest: [u8; 20],
    ts: u32,
}

struct Process {
    nonce: String,
    started: i64,
}

fn process() -> Result<&'static Process, String> {
    static PROCESS: OnceLock<Process> = OnceLock::new();
    if let Some(process) = PROCESS.get() {
        return Ok(process);
    }
    let mut bytes = [0u8; 18];
    getrandom::fill(&mut bytes).map_err(|_| "secure random unavailable")?;
    let _ = PROCESS.set(Process {
        nonce: URL_SAFE_NO_PAD.encode(bytes),
        started: tt::now_millis(),
    });
    PROCESS
        .get()
        .ok_or_else(|| "process state unavailable".into())
}

impl Input {
    /// Builds field 13 for a branch-0 GET request. Returns `None` when the
    /// query requires another branch.
    pub(super) fn new(query: &str, ts: u32) -> Option<Self> {
        let query_sm3 = sm3(query.as_bytes());
        let body_md5 = [0u8; 16];
        if f13::variant(&query_sm3, &body_md5, ts) != 12 {
            return None;
        }
        let folded = f13::head_sha(&query_sm3, &body_md5, ts);
        let mut digest = [0u8; 20];
        digest[..16].copy_from_slice(&folded);
        digest[16..].copy_from_slice(&le32(sum_md5(&folded) | 0x20));
        Some(Self {
            query_sm3,
            digest,
            ts,
        })
    }
}

fn sum_md5(data: &[u8; 16]) -> u32 {
    let mut check = 0x2022_0420u32;
    for (i, byte) in data.iter().take(12).enumerate() {
        let temp = if i & 1 == 0 {
            (check >> 3) ^ check
        } else {
            (check >> 5) ^ check
        };
        check = if i & 1 == 0 {
            u32::from(*byte) ^ check.wrapping_shl(7)
        } else {
            u32::from(*byte) | check.wrapping_shl(11)
        };
        if i & 1 != 0 {
            check = !check;
        }
        check ^= temp;
    }
    (check | 4) ^ 0x0100_0000
}

pub(super) fn medusa(
    input: &Input,
    device_id: &str,
    version_name: &str,
    os_version: &str,
    device_type: &str,
    channel: &str,
    random: Random,
) -> Result<String, String> {
    let process = process()?;
    let mut device_info = Vec::new();
    proto::sint(1, 1, &mut device_info);
    proto::sint(2, 2, &mut device_info);
    proto::string(3, "8662", &mut device_info);
    proto::string(4, device_id, &mut device_info);
    proto::string(5, &process.nonce, &mut device_info);
    proto::string(6, "!noperm!", &mut device_info);
    proto::string(12, "Asia/Shanghai,8", &mut device_info);
    proto::string(13, "zh_CN", &mut device_info);
    proto::string(22, os_version, &mut device_info);
    proto::sint(25, process.started, &mut device_info);
    proto::string(30, device_type, &mut device_info);
    proto::string(31, DEVICE_BRAND, &mut device_info);
    proto::string(32, device_type, &mut device_info);
    proto::string(34, DEVICE_BRAND, &mut device_info);

    let mut env = Vec::new();
    proto::string(6, "v04.10.03.04-bugfix", &mut env);
    proto::string(8, channel, &mut env);
    proto::bytes(12, &device_info, &mut env);
    proto::string(14, version_name, &mut env);

    let mut counters = Vec::new();
    for tag in [1, 2, 3, 5] {
        proto::sint(tag, 1, &mut counters);
    }

    let magic = hex::decode(MAGIC).map_err(|_| "playback magic unavailable")?;
    let mut message = Vec::new();
    proto::bytes(1, &magic, &mut message);
    proto::sint(2, 5, &mut message);
    proto::sint(3, i64::from(random.message), &mut message);
    proto::string(4, "8662", &mut message);
    proto::string(5, device_id, &mut message);
    proto::string(6, LICENSE, &mut message);
    proto::string(7, version_name, &mut message);
    proto::string(8, "v04.10.03-ml-android", &mut message);
    proto::sint(9, 0x040a_0300, &mut message);
    proto::bytes(10, &[0u8; 8], &mut message);
    proto::sint(12, i64::from(input.ts), &mut message);
    proto::bytes(13, &input.digest, &mut message);
    proto::bytes(14, &input.query_sm3[..6], &mut message);
    proto::bytes(15, &counters, &mut message);
    proto::sint(17, i64::from(input.ts), &mut message);
    proto::string(20, "none", &mut message);
    proto::sint(21, 377, &mut message);
    proto::bytes(23, &env, &mut message);
    proto::string(
        24,
        r#"{"cmr":16777216,"cmr2":16777216,"un_h":11,"vpn":0,"kd":0,"dyn":"","do":1,"tk":true}"#,
        &mut message,
    );

    seal(&message, input, random)
}

fn seal(message: &[u8], input: &Input, random: Random) -> Result<String, String> {
    let flags = [0u8; 8];
    let (hash, seed) = key_hash(random.key);
    let mut transformed = flags.to_vec();
    transformed.extend_from_slice(&xmxor(message, &hash));
    transformed.reverse();
    for (i, byte) in transformed.iter_mut().enumerate() {
        *byte ^= seed[(!i) & 3];
    }
    let check = 0x1800_0001u32
        | (u32::from(input.query_sm3[0] & 63) << 14)
        | (u32::from(input.digest[0] & 63) << 8);
    let mut packed = Vec::with_capacity(transformed.len() + 15);
    packed.push(0xca);
    packed.extend_from_slice(&le32(random.packed));
    packed.extend_from_slice(&le32(check));
    packed.extend_from_slice(&transformed);
    packed.push((random.key >> 16) as u8);
    packed.push((random.key >> 24) as u8);
    if packed.len() < 248 {
        return Err("playback signing payload is too short".into());
    }
    let sign_key = hex::decode(SIGN_KEY).map_err(|_| "playback key unavailable")?;
    if sign_key.len() != 32 {
        return Err("playback key length invalid".into());
    }
    let key = md5(&sign_key[..16]);
    let iv = md5(&sign_key[16..]);
    let encrypted = encrypt_playback_v5(&packed, &key, &iv, input.ts);

    let magic = hex::decode(MAGIC).map_err(|_| "playback magic unavailable")?;
    let mut prefix = le32(5).to_vec();
    prefix.extend_from_slice(&magic);
    let ts_bytes = le32(input.ts);
    for (i, byte) in prefix.iter_mut().enumerate() {
        *byte ^= ts_bytes[i & 3];
    }
    let mut out = prefix;
    out.push(random.key as u8);
    out.push((random.key >> 8) as u8);
    out.push(0);
    out.push(1);
    out.extend_from_slice(&encrypted);
    Ok(STANDARD.encode(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn field13_matches_reference_v5_vector() {
        let ts = 1_763_460_004;
        let query = sm3(b"video_tab_test_query");
        let at = 1_763_460_000u32;
        let mut found = None;
        for offset in 0..1000u32 {
            let candidate = at + offset;
            if f13::variant(&query, &[0u8; 16], candidate) == 12 {
                found = Some(candidate);
                break;
            }
        }
        assert_eq!(found, Some(ts));
        let folded = f13::head_sha(&query, &[0u8; 16], ts);
        assert_eq!(hex::encode(folded), "921bbf2548f6cf2b38da0745d14381d6");
        let digest = sum_md5(&folded) | 0x20;
        assert_eq!(hex::encode(le32(digest)), "a4ddcab7");
    }

    #[test]
    fn input_rejects_other_branches() {
        let mut accepted = 0;
        let mut skipped = 0;
        for ts in 1_763_460_000..1_763_460_064 {
            if Input::new("branch coverage query", ts).is_some() {
                accepted += 1;
            } else {
                skipped += 1;
            }
        }
        assert!(accepted > 0 && skipped > 0);
    }
}
