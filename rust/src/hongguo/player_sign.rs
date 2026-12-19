//! Playback-only player signing (`x-argus` and `x-ladon`) for `video_tab` GET.
//!
//! The request format follows hongguo-drama 10.0 as used by
//! hongguo-open-player PR #143. The fixed vector in the tests comes from the
//! same player-signature protocol and pins both generated headers byte for byte.

use super::aes::cbc_encrypt;
use super::hash::{md5, sm3};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use std::collections::VecDeque;

const LICENSE_ID: i64 = 1611921764;
const SIGN_KEY: &str = "fc78e0a9657a0c748ce51559903ccf03510e51d3cff232d71343e88a321c5304";
const AES_KEY: [u8; 16] = [
    0xd3, 0x1e, 0x37, 0x18, 0x28, 0x8a, 0x10, 0x27, 0xba, 0xab, 0x59, 0xf1, 0x46, 0xa0, 0x9a, 0x9c,
];
const AES_IV: [u8; 16] = [
    0xea, 0x18, 0x0a, 0x03, 0x36, 0xed, 0x35, 0x2f, 0xcd, 0x24, 0xe4, 0xd5, 0x00, 0x18, 0xae, 0x54,
];
const MAGIC: [u8; 8] = [0xf2, 0xf7, 0xfc, 0xff, 0xf2, 0xf7, 0xfc, 0xff];
const TAIL: [u8; 9] = [0xea, 0xfb, 0x2c, 0xfe, 0x85, 0x68, 0x51, 0x91, 0x54];
const SIMON_BITS: u64 = 0x3dc9_4c3a_046d_678b;

fn put_varint(mut value: u64, out: &mut Vec<u8>) {
    while value >= 128 {
        out.push((value as u8 & 127) | 128);
        value >>= 7;
    }
    out.push(value as u8);
}

fn put_varint_field(tag: u32, value: u32, out: &mut Vec<u8>) {
    put_varint(u64::from(tag) << 3, out);
    put_varint(u64::from(value), out);
}

fn put_bytes_field(tag: u32, value: &[u8], out: &mut Vec<u8>) {
    put_varint((u64::from(tag) << 3) | 2, out);
    put_varint(value.len() as u64, out);
    out.extend_from_slice(value);
}

fn put_utf8_field(tag: u32, value: &str, out: &mut Vec<u8>) {
    put_bytes_field(tag, value.as_bytes(), out);
}

fn pad16(mut data: Vec<u8>) -> Vec<u8> {
    let padding = 16 - data.len() % 16;
    data.resize(data.len() + padding, padding as u8);
    data
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while at < bytes.len() {
        match bytes[at] {
            b'+' => {
                out.push(b' ');
                at += 1;
            }
            b'%' if at + 2 < bytes.len() => {
                let Some(high) = (bytes[at + 1] as char).to_digit(16) else {
                    return value.to_owned();
                };
                let Some(low) = (bytes[at + 2] as char).to_digit(16) else {
                    return value.to_owned();
                };
                out.push((high * 16 + low) as u8);
                at += 3;
            }
            b'%' => return value.to_owned(),
            byte => {
                out.push(byte);
                at += 1;
            }
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| value.to_owned())
}

fn query_param(query: &str, name: &str) -> Option<String> {
    for part in query.split('&') {
        let (key, value) = part.split_once('=').unwrap_or((part, ""));
        if percent_decode(key) == name {
            return Some(percent_decode(value));
        }
    }
    None
}

fn signed_decimal(value: &str) -> Option<i64> {
    let digits = value.strip_prefix(['+', '-']).unwrap_or(value);
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    value.parse().ok()
}

fn rol64(value: u64, bits: u32) -> u64 {
    value.rotate_left(bits)
}

fn ror64(value: u64, bits: u32) -> u64 {
    value.rotate_right(bits)
}

fn le64(data: &[u8]) -> u64 {
    u64::from_le_bytes(data[..8].try_into().expect("eight-byte word"))
}

fn simon_encrypt(left: u64, right: u64, key: [u64; 4]) -> (u64, u64) {
    let mut expanded = [0u64; 72];
    expanded[..4].copy_from_slice(&key);
    for i in 4..72 {
        let mut tmp = ror64(expanded[i - 1], 3) ^ expanded[i - 3];
        tmp ^= ror64(tmp, 1);
        let bit = (SIMON_BITS >> ((i - 4) % 62)) & 1;
        expanded[i] = !expanded[i - 4] ^ tmp ^ bit ^ 3;
    }
    let mut x = left;
    let mut y = right;
    for round_key in expanded {
        let previous = y;
        y = x ^ (rol64(y, 1) & rol64(y, 8)) ^ rol64(y, 2) ^ round_key;
        x = previous;
    }
    (x, y)
}

fn argus_body_hash(stub_hex: &str) -> [u8; 6] {
    let body = if stub_hex.is_empty() {
        vec![0u8; 16]
    } else if stub_hex.len().is_multiple_of(2)
        && stub_hex.bytes().all(|byte| byte.is_ascii_hexdigit())
    {
        hex::decode(stub_hex).unwrap_or_default()
    } else {
        Vec::new()
    };
    let hash = sm3(&body);
    hash[..6].try_into().expect("six-byte hash prefix")
}

#[allow(clippy::too_many_arguments)]
fn argus_sign(
    query: &str,
    stub_hex: &str,
    timestamp: u64,
    aid: i64,
    license_id: i64,
    device_id: &str,
    install_id: &str,
    rand_field: u32,
) -> Result<String, String> {
    let aid_text = if aid == 0 { 1967 } else { aid }.to_string();
    let license_text = if license_id == 0 {
        LICENSE_ID
    } else {
        license_id
    }
    .to_string();
    let mut nested_counters = Vec::new();
    for tag in 1..=3 {
        put_varint_field(tag, 1, &mut nested_counters);
    }
    put_varint_field(7, 0xc792_eccc, &mut nested_counters);
    let mut nested_device = Vec::new();
    put_utf8_field(1, "NX551J", &mut nested_device);
    put_varint_field(2, 8196, &mut nested_device);
    put_varint_field(4, 0x80e0_d800, &mut nested_device);
    let query_hash = sm3(query.as_bytes());
    let mut bean = Vec::new();
    put_varint_field(1, 1_077_940_818, &mut bean);
    put_varint_field(2, 2, &mut bean);
    put_varint_field(3, rand_field, &mut bean);
    put_utf8_field(4, &aid_text, &mut bean);
    put_utf8_field(5, device_id, &mut bean);
    put_utf8_field(6, &license_text, &mut bean);
    put_utf8_field(
        7,
        &query_param(query, "version_name").unwrap_or_default(),
        &mut bean,
    );
    put_utf8_field(8, "v04.04.05-ov-android", &mut bean);
    put_varint_field(9, 134_744_640, &mut bean);
    put_bytes_field(10, &[0u8; 8], &mut bean);
    put_varint_field(11, 0, &mut bean);
    put_varint_field(12, (timestamp as u32).wrapping_mul(2), &mut bean);
    put_bytes_field(13, &argus_body_hash(stub_hex), &mut bean);
    put_bytes_field(14, &query_hash[..6], &mut bean);
    put_bytes_field(15, &nested_counters, &mut bean);
    put_utf8_field(16, install_id, &mut bean);
    put_utf8_field(20, "none", &mut bean);
    put_varint_field(21, 738, &mut bean);
    put_bytes_field(23, &nested_device, &mut bean);
    put_varint_field(25, 2, &mut bean);

    let protobuf = pad16(bean);
    let sign_key = hex::decode(SIGN_KEY).map_err(|_| "player signing key unavailable")?;
    if sign_key.len() != 32 {
        return Err("player signing key length invalid".into());
    }
    let mut key = [0u64; 4];
    for (index, word) in key.iter_mut().enumerate() {
        *word = le64(&sign_key[index * 8..]);
    }
    let mut framed = MAGIC.to_vec();
    for block in protobuf.as_chunks::<16>().0 {
        let (left, right) = simon_encrypt(le64(&block[..8]), le64(&block[8..]), key);
        framed.extend_from_slice(&left.to_le_bytes());
        framed.extend_from_slice(&right.to_le_bytes());
    }
    framed.extend_from_slice(&TAIL);
    for index in 8..framed.len() {
        framed[index] ^= MAGIC[index % 8];
    }
    framed.reverse();
    framed.extend_from_slice(b"ao");
    let padded = pad16(framed);
    let ciphertext = cbc_encrypt(&AES_KEY, &AES_IV, &padded);
    let mut out = Vec::with_capacity(2 + ciphertext.len());
    out.extend_from_slice(&[0xf2, 0x81]);
    out.extend_from_slice(&ciphertext);
    Ok(STANDARD.encode(out))
}

fn ladon_encrypt(timestamp: u64, license_id: i64, aid: i64, random: [u8; 4]) -> String {
    let aid_text = aid.to_string();
    let mut material = Vec::with_capacity(4 + aid_text.len());
    material.extend_from_slice(&random);
    material.extend_from_slice(aid_text.as_bytes());
    let digest = hex::encode(md5(&material));
    let words = [
        le64(&digest.as_bytes()[0..8]),
        le64(&digest.as_bytes()[8..16]),
        le64(&digest.as_bytes()[16..24]),
        le64(&digest.as_bytes()[24..32]),
    ];
    let mut table = Vec::with_capacity(35);
    table.push(words[0]);
    let mut queue = VecDeque::from([words[2], words[3]]);
    let mut b0 = words[0];
    let mut b8 = words[1];
    for index in 0..34u64 {
        let mut next = ror64(b8, 8).wrapping_add(b0) ^ index;
        queue.push_back(next);
        next ^= rol64(b0, 3);
        table.push(next);
        b0 = next;
        b8 = queue.pop_front().expect("Ladon queue");
    }
    let input_text = format!("{timestamp}-{license_id}-{aid_text}");
    let input = pad16(input_text.into_bytes());
    let mut out = Vec::with_capacity(4 + input.len());
    out.extend_from_slice(&random);
    for block in input.as_chunks::<16>().0 {
        let mut a = le64(&block[..8]);
        let mut b = le64(&block[8..]);
        for word in table.iter().take(34) {
            let next_b = word ^ a.wrapping_add(ror64(b, 8));
            let next_a = next_b ^ rol64(a, 3);
            a = next_a;
            b = next_b;
        }
        out.extend_from_slice(&a.to_le_bytes());
        out.extend_from_slice(&b.to_le_bytes());
    }
    STANDARD.encode(out)
}

fn sign_with(
    query: &str,
    timestamp: u64,
    rand_field: u32,
    ladon_random: [u8; 4],
) -> Result<Vec<(String, String)>, String> {
    let aid = query_param(query, "aid")
        .as_deref()
        .and_then(signed_decimal)
        .unwrap_or(1967);
    let device_id = query_param(query, "device_id").unwrap_or_default();
    let argus = argus_sign(
        query, "", timestamp, aid, LICENSE_ID, &device_id, "", rand_field,
    )?;
    let ticket = timestamp
        .checked_mul(1000)
        .ok_or("player signing timestamp is out of range")?;
    Ok(vec![
        ("x-ss-req-ticket".into(), ticket.to_string()),
        ("x-khronos".into(), timestamp.to_string()),
        (
            "x-ladon".into(),
            ladon_encrypt(timestamp, LICENSE_ID, aid, ladon_random),
        ),
        ("x-argus".into(), argus),
    ])
}

/// Generates the player-only signing headers for an already encoded GET query.
pub fn sign_player(query: &str, timestamp: u64) -> Result<Vec<(String, String)>, String> {
    let mut bytes = [0u8; 8];
    getrandom::fill(&mut bytes).map_err(|_| "secure random unavailable")?;
    let rand_field = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    sign_with(
        query,
        timestamp,
        rand_field,
        [bytes[4], bytes[5], bytes[6], bytes[7]],
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const VECTOR_QUERY: &str = "aid=1967&device_id=test_device_id&iid=456&version_name=6.5.1.32";

    #[test]
    fn fixed_get_signature_vector_matches_the_reference_player() {
        let headers = sign_with(VECTOR_QUERY, 1_700_000_000, 420_072_733, [1, 2, 3, 4]).unwrap();
        let value = |name: &str| {
            headers
                .iter()
                .find_map(|(key, value)| (key == name).then_some(value.as_str()))
                .unwrap_or_default()
        };
        assert_eq!(
            value("x-ladon"),
            "AQIDBKM7Y7bWnOIUXmTybD6/MpGbuge4sBwUJsyHVivhtMsH"
        );
        assert_eq!(
            value("x-argus"),
            "8oHu8LnZm0OtJJIaSr1427D+yeH70h5aZTVjoSW7MfFi/hk1LhjTqsEEWYpwcHfK4/2SXuJxTtopRcPeHzVpeFpUD4B4yxEG7REejpCZ1OqeAaLsw/lMebwUjUHrUjnAZCKq0QyimnwdiTiYIsH3GfiK/xlPcFcARqwX7RkI1qnnWUgiJVDEacSm8yhBat6MvDVOa7+U2MgcLu7Q26pFzX8VX5F+ryP76ETs1nRGLmlhHkwyiKb6CETstvGQnJgocgZBNNvlHD2/P+4LWjFMvhNK"
        );
        assert_eq!(value("x-khronos"), "1700000000");
        assert_eq!(value("x-ss-req-ticket"), "1700000000000");
        assert!(headers.iter().all(|(name, _)| name != "x-ss-stub"));
        assert!(headers.iter().all(|(name, _)| name != "x-medusa"));
    }

    #[test]
    fn query_values_are_decoded_before_signing() {
        assert_eq!(
            query_param(
                "from_video_id=&device_id=a%2Bb&version_name=7.4.3.32",
                "device_id"
            ),
            Some("a+b".into())
        );
        assert_eq!(signed_decimal("+1967"), Some(1967));
        assert_eq!(signed_decimal("12x"), None);
        assert_eq!(signed_decimal(""), None);
        let headers = sign_with(
            "aid=8662&device_id=123&iid=456&version_name=7.4.3.32",
            1_763_460_000,
            7,
            [0; 4],
        )
        .unwrap();
        assert_eq!(headers.len(), 4);
        assert!(headers.iter().all(|(_, value)| !value.is_empty()));
    }

    #[test]
    fn padding_always_adds_a_block_when_aligned() {
        assert_eq!(pad16(vec![0; 16]).len(), 32);
        assert_eq!(pad16(vec![0; 15]).len(), 16);
        assert_eq!(pad16(vec![0; 15])[15], 1);
    }
}
