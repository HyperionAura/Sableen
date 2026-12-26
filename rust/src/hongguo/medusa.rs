//! x-medusa for the playback request (SDK v04.10.03).

use super::aes::encrypt_playback_v5;
use super::hash::{le32, md5, sm3};
use super::proto;
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use sha2::{Digest as _, Sha256};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicI64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

const SIGN_KEY: &str = "b23c2a470a20d105dc3f8c4438f8272ed46d6c89ffdcdedd5108698d26e9489d";
const MAGIC: &str = "2d4b4fca49750d433fb5ae2c226dcc56";
const LICENSE: &str = "646637794";
const APP_ID: &str = "8662";
const SDK_VERSION: &str = "v04.10.03-ml-android";
const SDK_CODE: i64 = 0x040a_0300;
const ENV_VERSION: &str = "v04.10.03.04-bugfix";
const PACKED_HEAD: u8 = 0xca;
const NOT_SET: &str = "!notset!";
const UNSET_INT: i64 = -999_999;
const DEVICE_STATUS: i64 = 369;
const INSTALL_ANCHOR: i64 = 1_795_440_816_000;

struct Process {
    pid: i64,
    ppid: i64,
    launch_millis: i64,
}

static PROCESS: OnceLock<Process> = OnceLock::new();
static COUNTER: AtomicI64 = AtomicI64::new(0);

pub struct Env {
    pub pid: i64,
    pub ppid: i64,
    pub launch_millis: i64,
    pub clock18: i64,
    pub clock19: i64,
    pub clock20: i64,
    pub channel: String,
    pub unh: i64,
    pub fkd: i64,
    pub pd: i64,
    pub sts: i64,
    pub lp: String,
    pub fl: String,
    pub status: i64,
    pub device: Option<MedusaDevice>,
}

pub(crate) struct MedusaDevice {
    pub app_version: String,
    pub model: String,
    pub brand: String,
    pub os_version: String,
    pub install_millis: i64,
    pub storage_gb: f32,
    pub storage_free_gb: f32,
    pub memory_gb: f32,
    pub memory_free_gb: f32,
}

#[derive(Clone, Copy, Default)]
pub struct Random {
    pub message: u32,
    pub key: u32,
    pub packed: u32,
}

impl Env {
    pub fn for_request(query: &str, device_id: &str, now_millis: i64) -> Self {
        let process = PROCESS.get_or_init(|| {
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos() as i64)
                .unwrap_or(0);
            Process {
                pid: 3000 + nanos % 25_000,
                ppid: 500 + (nanos / 25_000) % 700,
                launch_millis: now_millis,
            }
        });
        let mut env = Self {
            pid: process.pid,
            ppid: process.ppid,
            launch_millis: process.launch_millis,
            clock18: 766_353_820,
            clock19: 16,
            clock20: -1_072_050_540,
            channel: "xiaomi_8662_64".into(),
            unh: 2_398_682_137,
            fkd: 1_963_693_275,
            pd: 1_442_983_616,
            sts: 27,
            lp: "2|520830913092|521433182354|2078052786776|1081701896".into(),
            fl: "0|0|2523408538|2586339478|997724116|0|0|0|0|606600138".into(),
            status: DEVICE_STATUS,
            device: None,
        };
        env.device = MedusaDevice::from_query(query, device_id);
        env
    }

    fn flags(&self) -> &'static [u8] {
        if self.device.is_some() {
            // Instrumented devices (0x04 0x05) now receive empty 200 responses
            // from detail and playback endpoints. A clean phone reports zero.
            &[0, 0, 0, 0, 0, 0, 0, 0]
        } else {
            &[0x08, 0, 0, 0, 0, 0, 0, 0]
        }
    }
}

impl MedusaDevice {
    fn from_query(query: &str, device_id: &str) -> Option<Self> {
        let model = query_value(query, "device_type");
        if model.is_empty() {
            return None;
        }
        let mut hasher = Sha256::new();
        hasher.update(b"medusa-device\0");
        hasher.update(device_id.as_bytes());
        let hash = hasher.finalize();
        let pick = |i: usize, n: u32| -> u32 {
            u32::from_le_bytes(hash[i * 4..i * 4 + 4].try_into().expect("sha256 word")) % n
        };
        let storage = [106.83f32, 108.57, 229.36, 233.91, 487.62][pick(0, 5) as usize]
            + pick(1, 400) as f32 / 1000.0;
        let memory =
            [5.37f32, 7.42, 11.18, 15.07][pick(2, 4) as usize] + pick(3, 90) as f32 / 1000.0;
        const DAY: i64 = 24 * 60 * 60 * 1000;
        Some(Self {
            app_version: query_value(query, "version_name"),
            model,
            brand: query_value(query, "device_brand"),
            os_version: query_value(query, "os_version"),
            install_millis: INSTALL_ANCHOR - DAY - i64::from(pick(4, (20 * DAY) as u32)),
            storage_gb: storage,
            storage_free_gb: storage * (0.25 + pick(5, 500) as f32 / 1000.0),
            memory_gb: memory,
            memory_free_gb: 0.35 + pick(6, 900) as f32 / 1000.0,
        })
    }
}

pub struct Input {
    query_sm3: [u8; 32],
    digest: [u8; 20],
    ts: u32,
    variant: u32,
}

impl Input {
    pub fn new(query: &str, body: Option<&[u8]>, ts: u32) -> Option<Self> {
        let query_sm3 = sm3(query.as_bytes());
        let body_md5 = body.map(md5).unwrap_or_default();
        let digest = super::f13::digest(&query_sm3, &body_md5, ts)?;
        Some(Self {
            query_sm3,
            digest,
            ts,
            variant: super::f13::variant(&query_sm3, &body_md5, ts),
        })
    }

    pub fn variant(&self) -> u32 {
        self.variant
    }
}

fn next_count() -> i64 {
    let value = COUNTER.load(Ordering::Relaxed);
    if value == 0 {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos() as i64)
            .unwrap_or(0);
        let seed = 20 + nanos % 100;
        let _ = COUNTER.compare_exchange(0, seed, Ordering::Relaxed, Ordering::Relaxed);
    }
    // fetch_add keeps counters unique when one client signs concurrently.
    COUNTER.fetch_add(1, Ordering::Relaxed) + 1
}

pub fn assemble(input: &Input, device_id: &str, env: &Env, random: Random) -> String {
    let message = message(input, device_id, env, random);
    seal(&message, input, random, env.flags())
}

fn message(input: &Input, device_id: &str, env: &Env, random: Random) -> Vec<u8> {
    const UNSET: i64 = 694_367;
    let mut out = Vec::new();
    proto::bytes(1, &hex::decode(MAGIC).expect("magic"), &mut out);
    proto::sint(2, 5, &mut out);
    proto::sint(3, i64::from(random.message), &mut out);
    proto::string(4, APP_ID, &mut out);
    proto::string(5, device_id, &mut out);
    proto::string(6, LICENSE, &mut out);
    if let Some(device) = &env.device {
        proto::string(7, &device.app_version, &mut out);
    }
    proto::string(8, SDK_VERSION, &mut out);
    proto::sint(9, SDK_CODE, &mut out);
    proto::bytes(10, env.flags(), &mut out);
    proto::sint(12, i64::from(input.ts), &mut out);
    proto::bytes(13, &input.digest, &mut out);
    proto::bytes(14, &input.query_sm3[..6], &mut out);

    let mut counters = Vec::new();
    if env.device.is_some() {
        proto::sint(1, next_count(), &mut counters);
        proto::sint(2, 5, &mut counters);
        proto::sint(3, UNSET, &mut counters);
        proto::sint(5, UNSET, &mut counters);
    } else {
        for tag in [1, 2, 3, 5] {
            proto::sint(tag, UNSET, &mut counters);
        }
    }
    proto::bytes(15, &counters, &mut out);
    proto::sint(17, i64::from(input.ts), &mut out);
    proto::string(20, "none", &mut out);
    proto::sint(21, env.status, &mut out);
    proto::bytes(23, &env_block(input.ts, device_id, env, random), &mut out);
    proto::string(24, &json(env), &mut out);
    out
}

fn env_block(ts: u32, device_id: &str, env: &Env, random: Random) -> Vec<u8> {
    let mut out = Vec::new();
    if let Some(device) = &env.device {
        let uptime = (i64::from(ts) - env.launch_millis / 1000).max(1);
        let version = if device.app_version.is_empty() {
            NOT_SET
        } else {
            &device.app_version
        };
        proto::sint(1, uptime, &mut out);
        proto::string(6, ENV_VERSION, &mut out);
        proto::sint(7, env.pid, &mut out);
        proto::string(8, &env.channel, &mut out);
        proto::bytes(
            12,
            &device_block(
                device_id,
                env,
                i64::from(ts) * 1000 + i64::from(random.message % 1000),
            ),
            &mut out,
        );
        proto::empty(13, &mut out);
        proto::string(14, version, &mut out);
        proto::sint(15, env.ppid, &mut out);
    } else {
        proto::string(6, ENV_VERSION, &mut out);
        proto::sint(7, env.pid, &mut out);
        proto::string(8, &env.channel, &mut out);
        proto::bytes(12, &emulator_device(device_id, env), &mut out);
        proto::empty(13, &mut out);
        proto::string(14, NOT_SET, &mut out);
        proto::sint(15, env.ppid, &mut out);
    }
    for (tag, clock) in [(18, env.clock18), (19, env.clock19), (20, env.clock20)] {
        proto::sint(tag, i64::from(ts).wrapping_add(clock), &mut out);
    }
    out
}

fn emulator_device(device_id: &str, env: &Env) -> Vec<u8> {
    let mut out = Vec::new();
    proto::sint(1, 1, &mut out);
    proto::string(3, APP_ID, &mut out);
    proto::string(4, device_id, &mut out);
    for tag in 5..=40u32 {
        match tag {
            5 | 6 | 11..=13 | 15 | 22 | 30..=37 => proto::string(tag, NOT_SET, &mut out),
            7..=10 | 14 | 23..=25 | 27 | 29 | 38 => proto::sint(tag, UNSET_INT, &mut out),
            16..=21 => proto::float(tag, UNSET_INT as f32, &mut out),
            26 | 28 | 40 => proto::sint(tag, env.launch_millis, &mut out),
            _ => {}
        }
    }
    out
}

fn device_block(device_id: &str, env: &Env, now_millis: i64) -> Vec<u8> {
    let device = env.device.as_ref().expect("device layout");
    let string = |tag: u32, value: &str, out: &mut Vec<u8>| {
        proto::string(tag, if value.is_empty() { NOT_SET } else { value }, out);
    };
    let mut out = Vec::new();
    proto::sint(1, 1, &mut out);
    proto::string(3, APP_ID, &mut out);
    proto::string(4, device_id, &mut out);
    proto::string(5, NOT_SET, &mut out);
    proto::string(6, "!noperm!", &mut out);
    proto::sint(7, -888_888, &mut out);
    proto::sint(8, -888_888, &mut out);
    proto::sint(9, 2, &mut out);
    proto::sint(10, -888_888, &mut out);
    proto::string(11, NOT_SET, &mut out);
    proto::string(12, "Asia/Shanghai,8", &mut out);
    proto::string(13, "zh_CN", &mut out);
    proto::sint(14, 8, &mut out);
    proto::float(16, device.storage_gb, &mut out);
    proto::float(17, device.storage_free_gb, &mut out);
    proto::float(18, device.memory_gb, &mut out);
    proto::float(19, device.memory_free_gb, &mut out);
    proto::float(20, device.storage_gb * 2.0, &mut out);
    proto::float(21, device.storage_free_gb * 2.0, &mut out);
    string(22, &device.os_version, &mut out);
    proto::sint(23, 60, &mut out);
    proto::sint(24, 10, &mut out);
    proto::sint(25, device.install_millis, &mut out);
    proto::sint(26, env.launch_millis + 540, &mut out);
    proto::sint(27, device.install_millis, &mut out);
    proto::sint(28, now_millis, &mut out);
    proto::sint(29, 1, &mut out);
    string(30, &device.model, &mut out);
    string(31, &device.brand, &mut out);
    proto::string(32, NOT_SET, &mut out);
    proto::string(33, NOT_SET, &mut out);
    proto::string(34, NOT_SET, &mut out);
    string(35, &device.brand, &mut out);
    proto::string(36, NOT_SET, &mut out);
    proto::sint(38, 3, &mut out);
    proto::sint(40, env.launch_millis, &mut out);
    out
}

fn json(env: &Env) -> String {
    format!(
        r#"{{"cmr":16777216,"cmr2":16777216,"un_h":{},"vpn":0,"sts":{},"kd":0,"fkd":{},"pd":{},"lp":"{}","fl":"{}","dyn":"","do":0,"tk":true}}"#,
        env.unh, env.sts, env.fkd, env.pd, env.lp, env.fl
    )
}

fn seal(message: &[u8], input: &Input, random: Random, flags: &[u8]) -> String {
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
    packed.push(PACKED_HEAD);
    packed.extend_from_slice(&le32(random.packed));
    packed.extend_from_slice(&le32(check));
    packed.extend_from_slice(&transformed);
    packed.push((random.key >> 16) as u8);
    packed.push((random.key >> 24) as u8);

    let sign_key = hex::decode(SIGN_KEY).expect("sign key");
    let key = md5(&sign_key[..16]);
    let iv = md5(&sign_key[16..]);
    let encrypted = encrypt_playback_v5(&packed, &key, &iv, input.ts);

    let magic = hex::decode(MAGIC).expect("magic");
    let mut prefix = le32(5).to_vec();
    prefix.extend_from_slice(&magic);
    for (i, byte) in prefix.iter_mut().enumerate() {
        *byte ^= (input.ts >> ((i & 3) * 8)) as u8;
    }
    let mut out = prefix;
    out.extend_from_slice(&[random.key as u8, (random.key >> 8) as u8, 0, 1]);
    out.extend_from_slice(&encrypted);
    STANDARD.encode(out)
}

pub(super) fn key_hash(random: u32) -> ([u8; 32], [u8; 4]) {
    let sign_key = hex::decode(SIGN_KEY).expect("sign key");
    let mut input = Vec::with_capacity(sign_key.len() * 2 + 4);
    input.extend_from_slice(&sign_key);
    input.extend_from_slice(&le32(random));
    input.extend_from_slice(&sign_key);
    let hash = sm3(&input);
    let d1 = (random >> 16) & 255;
    let d2 = (((d1 << 11) | (random >> 24)) ^ (d1 >> 5) ^ d1) ^ 0xffff_ffff;
    (hash, le32(d2))
}

pub(super) fn xmxor(data: &[u8], key: &[u8; 32]) -> Vec<u8> {
    let n = data.len();
    let mut encoded = vec![0u8; n];
    for i in 0..n {
        let at = (i * 4) & 28;
        let d0 = key[at];
        let d1 = key[at + 1];
        let mut d2 = data[i].rotate_right(4).wrapping_add(d0);
        d2 = !d2 ^ d1;
        d2 = d2.rotate_left(3);
        d2 = d2.wrapping_add(d1);
        d2 ^= d0;
        encoded[n - i - 1] = !d2;
    }
    let last = encoded[n - 1] ^ encoded[n - 2];
    let first = encoded[0];
    encoded[0] = (!last).wrapping_add(first);
    encoded[1] = (encoded[0] ^ encoded[n - 1] ^ 254).wrapping_add(encoded[1]);
    let shifted = encoded[1].rotate_left(3);
    let fix2 = (last.wrapping_sub(first)) ^ (shifted ^ 2);
    encoded[2] = encoded[2].wrapping_add(fix2);
    for i in 0..n.saturating_sub(4) {
        let shifted = encoded[i + 2].rotate_left(3);
        let temp = shifted ^ encoded[i + 1] ^ (i + 3) as u8;
        encoded[i + 3] = (!temp).wrapping_add(encoded[i + 3]);
    }
    encoded[n - 1] ^= encoded[n - 2];
    let sum = encoded[1..]
        .iter()
        .fold(0u32, |sum, &byte| sum.wrapping_add(u32::from(byte))) as u8;
    encoded[0] = (encoded[0] ^ encoded[1]).wrapping_add(sum);
    encoded
}

fn query_value(query: &str, name: &str) -> String {
    query
        .split('&')
        .filter_map(|pair| pair.split_once('='))
        .find(|(key, _)| *key == name)
        .map(|(_, value)| percent_decode(value))
        .unwrap_or_default()
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let high = (bytes[i + 1] as char).to_digit(16);
            let low = (bytes[i + 2] as char).to_digit(16);
            if let (Some(high), Some(low)) = (high, low) {
                out.push((high * 16 + low) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn real_device_layout_uses_clean_risk_flags() {
        let env = Env::for_request(
            "device_type=23127PN0CC&device_brand=Xiaomi&os_version=14&version_name=7.4.3.32",
            "1234567890123456",
            1_763_460_000_000,
        );
        assert_eq!(env.device.as_ref().unwrap().model, "23127PN0CC");
        assert_eq!(env.flags(), &[0; 8]);
        let emulator = Env {
            device: None,
            ..env
        };
        assert_eq!(emulator.flags(), &[0x08, 0, 0, 0, 0, 0, 0, 0]);
    }
}
