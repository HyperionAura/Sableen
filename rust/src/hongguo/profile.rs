//! Locally stored installation identifiers and guest cookies.

use nextjson::Value;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_PROFILE: usize = 16 * 1024;

#[derive(Clone, Debug)]
pub struct Device {
    pub brand: String,
    pub model: String,
    pub os_version: String,
    pub os_api: u32,
    pub build: String,
    pub resolution: String,
    pub dpi: u32,
    pub channel: String,
}

impl Default for Device {
    fn default() -> Self {
        Self {
            brand: "Xiaomi".into(),
            model: "23127PN0CC".into(),
            os_version: "14".into(),
            os_api: 34,
            build: "UKQ1.230804.001".into(),
            resolution: "1200*2670".into(),
            dpi: 460,
            channel: "xiaomi_8662_64".into(),
        }
    }
}

impl Device {
    fn valid(&self) -> bool {
        let text = |value: &str| {
            !value.is_empty()
                && value.len() <= 64
                && !value
                    .chars()
                    .any(|c| c.is_control() || matches!(c, ';' | '(' | ')' | '"' | '\\'))
        };
        text(&self.brand)
            && text(&self.model)
            && text(&self.os_version)
            && text(&self.build)
            && text(&self.channel)
            && (1..=256).contains(&self.os_api)
            && (1..=2048).contains(&self.dpi)
            && self.resolution.split_once('*').is_some_and(|(h, w)| {
                h.parse::<u32>().is_ok_and(|v| v > 0) && w.parse::<u32>().is_ok_and(|v| v > 0)
            })
    }
}

#[derive(Clone, Debug)]
pub struct Profile {
    pub cdid: String,
    pub openudid: String,
    pub clientudid: String,
    pub oaid: String,
    pub req_id: String,
    pub device_id: String,
    pub install_id: String,
    pub ttreq: String,
    pub store_region: String,
    pub store_region_src: String,
    pub created_at: u64,
    pub device: Device,
}

impl Profile {
    pub fn new() -> Result<Self, String> {
        let mut raw = [0u8; 72];
        getrandom::fill(&mut raw).map_err(|_| "secure random unavailable")?;
        Ok(Self {
            cdid: uuid(&raw[..16]),
            openudid: hex::encode(&raw[16..24]),
            clientudid: uuid(&raw[24..40]),
            oaid: uuid(&raw[40..56]),
            req_id: uuid(&raw[56..72]),
            device_id: String::new(),
            install_id: String::new(),
            ttreq: String::new(),
            store_region: String::new(),
            store_region_src: String::new(),
            created_at: now_secs(),
            device: Device::default(),
        })
    }

    pub fn from_json(json: &str) -> Result<Self, String> {
        if json.len() > MAX_PROFILE {
            return Err("Hongguo profile is too large".into());
        }
        let doc: Value = nextjson::from_str(json).map_err(|_| "Hongguo profile is not JSON")?;
        if doc.get("version").and_then(Value::as_u64) != Some(1) {
            return Err("Unsupported Hongguo profile version".into());
        }
        let text = |name: &str| {
            doc.get(name)
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned()
        };
        let device = doc.get("device").ok_or("Hongguo profile has no device")?;
        let device = Device {
            brand: field(device, "brand")?,
            model: field(device, "model")?,
            os_version: field(device, "os_version")?,
            os_api: device
                .get("os_api")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .ok_or("Invalid device os_api")?,
            build: field(device, "build")?,
            resolution: field(device, "resolution")?,
            dpi: device
                .get("dpi")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .ok_or("Invalid device dpi")?,
            channel: field(device, "channel")?,
        };
        if !device.valid() {
            return Err("Invalid Hongguo device profile".into());
        }
        let profile = Self {
            cdid: text("cdid"),
            openudid: text("openudid"),
            clientudid: text("clientudid"),
            oaid: text("oaid"),
            req_id: text("req_id"),
            device_id: text("device_id"),
            install_id: text("install_id"),
            ttreq: text("ttreq"),
            store_region: text("store_region"),
            store_region_src: text("store_region_src"),
            created_at: doc.get("created_at").and_then(Value::as_u64).unwrap_or(0),
            device,
        };
        profile.validate()?;
        Ok(profile)
    }

    pub(super) fn registered_from_json(json: &str) -> Result<Self, String> {
        let profile = Self::from_json(json)?;
        if profile.registered() {
            return Ok(profile);
        }
        Err("Hongguo guest registration is incomplete".into())
    }

    pub(crate) fn validate(&self) -> Result<(), String> {
        if !uuid_like(&self.cdid)
            || !hex_like(&self.openudid, 16)
            || !uuid_like(&self.clientudid)
            || !uuid_like(&self.oaid)
            || !uuid_like(&self.req_id)
        {
            return Err("Invalid Hongguo installation identifiers".into());
        }
        if !self.device_id.is_empty() && !valid_guest_id(&self.device_id) {
            return Err("Invalid Hongguo device id".into());
        }
        if !self.install_id.is_empty() && !valid_guest_id(&self.install_id) {
            return Err("Invalid Hongguo install id".into());
        }
        for cookie in [&self.ttreq, &self.store_region, &self.store_region_src] {
            if cookie.len() > 4096 || cookie.chars().any(|c| c.is_control() || c == ';') {
                return Err("Invalid Hongguo guest cookie".into());
            }
        }
        Ok(())
    }

    pub fn registered(&self) -> bool {
        valid_guest_id(&self.device_id) && valid_guest_id(&self.install_id)
    }

    pub fn cookie_header(&self) -> String {
        format!(
            "passport_csrf_token=; passport_csrf_token_default=; store-region={}; store-region-src={}; install_id={}; ttreq={}",
            self.store_region, self.store_region_src, self.install_id, self.ttreq
        )
    }

    pub fn to_json(&self) -> Result<String, String> {
        let string = |value: &str| {
            nextjson::to_string(&value.to_owned())
                .map_err(|_| "Hongguo profile encoding failed".to_owned())
        };
        Ok(format!(
            concat!(
                r#"{{"version":1,"cdid":{},"openudid":{},"clientudid":{},"oaid":{},"req_id":{},"#,
                r#""device_id":{},"install_id":{},"ttreq":{},"store_region":{},"store_region_src":{},"#,
                r#""created_at":{},"device":{{"brand":{},"model":{},"os_version":{},"os_api":{},"build":{},"resolution":{},"dpi":{},"channel":{}}}}}"#
            ),
            string(&self.cdid)?,
            string(&self.openudid)?,
            string(&self.clientudid)?,
            string(&self.oaid)?,
            string(&self.req_id)?,
            string(&self.device_id)?,
            string(&self.install_id)?,
            string(&self.ttreq)?,
            string(&self.store_region)?,
            string(&self.store_region_src)?,
            self.created_at,
            string(&self.device.brand)?,
            string(&self.device.model)?,
            string(&self.device.os_version)?,
            self.device.os_api,
            string(&self.device.build)?,
            string(&self.device.resolution)?,
            self.device.dpi,
            string(&self.device.channel)?,
        ))
    }
}

fn field(value: &Value, name: &str) -> Result<String, String> {
    value
        .get(name)
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| format!("Missing device {name}"))
}

fn uuid_like(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}

fn hex_like(value: &str, len: usize) -> bool {
    value.len() == len && value.bytes().all(|b| b.is_ascii_hexdigit())
}

pub(super) fn valid_guest_id(value: &str) -> bool {
    (1..=25).contains(&value.len())
        && value.bytes().all(|b| b.is_ascii_digit())
        && value.bytes().any(|b| b != b'0')
}

fn uuid(bytes: &[u8]) -> String {
    let mut id = [0u8; 16];
    id.copy_from_slice(&bytes[..16]);
    id[6] = (id[6] & 0x0f) | 0x40;
    id[8] = (id[8] & 0x3f) | 0x80;
    let value = hex::encode(id);
    format!(
        "{}-{}-{}-{}-{}",
        &value[..8],
        &value[8..12],
        &value[12..16],
        &value[16..20],
        &value[20..]
    )
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profile_roundtrip_and_validation() {
        let profile = Profile::new().unwrap();
        assert!(!profile.registered());
        let json = profile.to_json().unwrap();
        let restored = Profile::from_json(&json).unwrap();
        assert_eq!(restored.cdid, profile.cdid);
        assert_eq!(restored.device.model, "23127PN0CC");
        assert!(Profile::from_json(r#"{"version":1}"#).is_err());
        assert!(Profile::from_json(r#"{"version":1,"cdid":"x"}"#).is_err());
    }

    #[test]
    fn cookie_header_is_stable() {
        let mut profile = Profile::new().unwrap();
        profile.install_id = "123".into();
        profile.ttreq = "ticket".into();
        assert_eq!(
            profile.cookie_header(),
            "passport_csrf_token=; passport_csrf_token_default=; store-region=; store-region-src=; install_id=123; ttreq=ticket"
        );
    }
}
