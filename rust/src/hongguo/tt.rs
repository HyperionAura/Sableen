//! The anonymous registration envelope (`tt-data`) and its gzip payload.

use super::aes::cbc_encrypt;
use super::hash::{md5, sha512};
use super::profile::{Profile, valid_guest_id};
use flate2::{Compression, GzBuilder};
use nextjson::Value;
use std::io::Write;
use std::time::{SystemTime, UNIX_EPOCH};

pub const VERSION_CODE: &str = "73932";
pub const VERSION_NAME: &str = "7.3.9.32";

const PREFIX: &str = "3176c9b6d71579d7e82179c9e7cbde787b54d541bad3b15f2e8fed92293fa25a";
const CONSTANT: &str = concat!(
    "4dd4c2e6b83162090e52b3c7a6733ba41cb2462b829ab58a196b39db57177524",
    "f49baf7f08e8d68d26a72e37c1a95a2f1f05a51892aef2949732b62a38aadd58"
);

pub fn encrypt(input: &[u8]) -> Result<Vec<u8>, String> {
    let prefix = hex::decode(PREFIX).map_err(|_| "tt-data prefix")?;
    let constant = hex::decode(CONSTANT).map_err(|_| "tt-data constant")?;
    let prefix_hash = sha512(&prefix);
    let mut key_material = Vec::with_capacity(64 + 64);
    key_material.extend_from_slice(&prefix_hash);
    key_material.extend_from_slice(&constant);
    let key_iv = sha512(&key_material);

    let digest = sha512(input);
    let mut plain = Vec::with_capacity(digest.len() + input.len() + 16);
    plain.extend_from_slice(&digest);
    plain.extend_from_slice(input);
    let padding = 16 - plain.len() % 16;
    plain.resize(plain.len() + padding, padding as u8);
    let encrypted = cbc_encrypt(&key_iv[..16], &key_iv[16..32], &plain);

    let mut out = Vec::with_capacity(6 + prefix.len() + encrypted.len());
    out.extend_from_slice(&[0x74, 0x63, 0x05, 0x10, 0x00, 0x00]);
    out.extend_from_slice(&prefix);
    out.extend_from_slice(&encrypted);
    Ok(out)
}

pub fn body(profile: &Profile, now_millis: i64) -> Result<Vec<u8>, String> {
    let plain = plaintext(profile, now_millis)?;
    let mut encoder = GzBuilder::new()
        .mtime((now_millis / 1000) as u32)
        .operating_system(255)
        .write(Vec::new(), Compression::default());
    encoder
        .write_all(&plain)
        .map_err(|_| "registration compression failed")?;
    let compressed = encoder
        .finish()
        .map_err(|_| "registration compression failed")?;
    encrypt(&compressed)
}

fn plaintext(profile: &Profile, now_millis: i64) -> Result<Vec<u8>, String> {
    let oaid_id = &profile.oaid;
    let oaid = format!(
        r#"{{"req_id":{},"hw_id_version_code":"0","take_ms":"6","is_track_limited":"false","query_times":"1","id":{},"time":"{}"}}"#,
        json_string(oaid_id)?,
        json_string(oaid_id)?,
        now_millis - 200
    );
    let fields = [
        ("display_name", json_string("红果免费短剧")?),
        ("update_version_code", VERSION_CODE.into()),
        ("manifest_version_code", VERSION_CODE.into()),
        ("app_version_minor", json_string(VERSION_NAME)?),
        ("aid", "8662".into()),
        ("channel", json_string(&profile.device.channel)?),
        ("package", json_string("com.phoenix.read")?),
        ("app_version", json_string(VERSION_NAME)?),
        ("version_code", VERSION_CODE.into()),
        ("os", json_string("Android")?),
        ("os_version", json_string(&profile.device.os_version)?),
        ("os_api", profile.device.os_api.to_string()),
        ("device_model", json_string(&profile.device.model)?),
        ("device_brand", json_string(&profile.device.brand)?),
        ("device_manufacturer", json_string(&profile.device.brand)?),
        ("cpu_abi", json_string("arm64-v8a")?),
        ("language", json_string("zh")?),
        ("timezone", "8".into()),
        ("access", json_string("wifi")?),
        ("region", json_string("CN")?),
        ("tz_name", json_string("Asia/Shanghai")?),
        ("tz_offset", "28800".into()),
        ("cdid", json_string(&profile.cdid)?),
        ("openudid", json_string(&profile.openudid)?),
        ("clientudid", json_string(&profile.clientudid)?),
        ("ipv6_list", "[]".into()),
        ("sim_serial_number", "[]".into()),
        ("oaid", oaid),
        ("oaid_may_support", "true".into()),
        ("req_id", json_string(&profile.req_id)?),
        ("device_platform", json_string("android")?),
        ("guest_mode", "0".into()),
        ("is_system_app", "0".into()),
        ("sdk_flavor", json_string("china")?),
        ("device_id", json_string("0")?),
        ("install_id", json_string("0")?),
    ];
    let mut header = String::from("{");
    for (i, (name, value)) in fields.iter().enumerate() {
        if i > 0 {
            header.push(',');
        }
        header.push_str(&json_string(name)?);
        header.push(':');
        header.push_str(value);
    }
    header.push('}');
    Ok(
        format!(r#"{{"magic_tag":"ss_app_log","header":{header},"_gen_time":{now_millis}}}"#)
            .into_bytes(),
    )
}

fn json_string(value: &str) -> Result<String, String> {
    nextjson::to_string(&value).map_err(|_| "registration JSON encoding failed".into())
}

pub fn content_md5(body: &[u8]) -> String {
    hex::encode_upper(md5(body))
}

pub fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as i64)
        .unwrap_or(0)
}

pub struct Registered {
    pub device_id: String,
    pub install_id: String,
}

pub(super) const MAX_REGISTRATION_BODY: usize = 64 << 10;

pub fn parse_registration(raw: &[u8]) -> Result<Registered, String> {
    if raw.len() > MAX_REGISTRATION_BODY {
        return Err("registration response is too large".into());
    }
    let doc: Value = nextjson::nextdecode(raw).map_err(|_| "registration response is not JSON")?;
    let id = |string_field, number_field| {
        let value = doc
            .get(string_field)
            .filter(|value| !value.is_null())
            .or_else(|| doc.get(number_field));
        let text = match value {
            Some(Value::String(text)) => Some(text.trim().to_owned()),
            Some(Value::Number(number)) if !number.is_f64() => {
                number.as_u128().map(|id| id.to_string())
            }
            _ => None,
        };
        text.filter(|text| valid_guest_id(text))
            .ok_or("anonymous registration returned no guest identity")
    };
    Ok(Registered {
        device_id: id("device_id_str", "device_id")?,
        install_id: id("install_id_str", "install_id")?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registration_preserves_integer_ids_and_rejects_placeholders() {
        let result = parse_registration(
            br#"{"device_id":900719925474099312345,"install_id_str":"9007199254740995","install_id":0}"#,
        )
        .unwrap();
        assert_eq!(result.device_id, "900719925474099312345");
        assert_eq!(result.install_id, "9007199254740995");
        for raw in [
            r#"{"device_id_str":"000","install_id_str":"123"}"#,
            r#"{"device_id_str":"123","install_id":123.5}"#,
            r#"{"device_id":123}"#,
        ] {
            assert!(parse_registration(raw.as_bytes()).is_err());
        }
    }

    #[test]
    fn registration_envelope_is_decryptable() {
        let profile = Profile::new().unwrap();
        let body = body(&profile, 1_763_460_000_000).unwrap();
        assert_eq!(&body[..6], &[0x74, 0x63, 0x05, 0x10, 0x00, 0x00]);
        let prefix = hex::decode(PREFIX).unwrap();
        assert_eq!(&body[6..6 + prefix.len()], prefix);
        let prefix_hash = sha512(&prefix);
        let constant = hex::decode(CONSTANT).unwrap();
        let mut key_material = prefix_hash.to_vec();
        key_material.extend_from_slice(&constant);
        let key_iv = sha512(&key_material);
        let encrypted = &body[6 + prefix.len()..];
        let plain = super::super::aes::cbc_decrypt(&key_iv[..16], &key_iv[16..32], encrypted);
        let padding = *plain.last().unwrap() as usize;
        let plain = &plain[..plain.len() - padding];
        assert_eq!(&plain[..64], &sha512(&plain[64..]));
        assert!(plain[64..].starts_with(b"\x1f\x8b"));
    }
}
