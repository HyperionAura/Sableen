//! Hongguo anonymous device protocol, playback resolution and Spade-A keys.
//!
//! The wire layout and the fixed test vectors follow the Apache-2.0
//! openhongguo project (github.com/beilunyang/openhongguo); this module is an
//! independent Rust implementation of the same public protocol observations.

mod aes;
pub(crate) mod api;
mod f13;
mod hash;
mod helios;
mod medusa;
mod playback;
mod profile;
mod proto;
pub(crate) mod search;
mod sign;
mod spade;
mod tt;

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD;
    use nextjson::Value;

    const HEADERS: &str = include_str!("../../tests/data/hongguo-headers-v5.tsv");
    const MEDUSA: &str = include_str!("../../tests/data/hongguo-medusa-v5.tsv");
    const F13: &str = include_str!("../../tests/data/hongguo-f13-v5.txt");

    #[test]
    fn helios_matches_sdk_vectors() {
        let mut checked = 0;
        for line in data_lines(HEADERS) {
            let cols: Vec<&str> = line.split('\t').collect();
            assert_eq!(cols.len(), 5, "malformed header vector");
            let ts: u32 = cols[2].parse().unwrap();
            let decoded = STANDARD.decode(cols[4]).unwrap();
            let random = u32::from_le_bytes(decoded[..4].try_into().unwrap());
            assert_eq!(helios::helios(ts, random), cols[4], "line {}", checked);
            checked += 1;
        }
        assert!(checked >= 8);
    }

    #[test]
    fn medusa_matches_sdk_vectors() {
        let mut checked = 0;
        for line in data_lines(MEDUSA) {
            let cols: Vec<&str> = line.split('\t').collect();
            assert_eq!(cols.len(), 7, "malformed medusa vector");
            let body = (cols[1] != "-").then(|| hex::decode(cols[1]).unwrap());
            let ts: u32 = cols[2].parse().unwrap();
            let device = cols[3];
            let env_json: Value = nextjson::from_str(cols[4]).unwrap();
            let int = |name: &str| env_json.get(name).and_then(Value::as_i64).unwrap();
            let text = |name: &str| {
                env_json
                    .get(name)
                    .and_then(Value::as_str)
                    .unwrap()
                    .to_owned()
            };
            let env = medusa::Env {
                pid: int("PID"),
                ppid: int("PPID"),
                launch_millis: int("LaunchMillis"),
                clock18: int("Clock18"),
                clock19: int("Clock19"),
                clock20: int("Clock20"),
                channel: text("Channel"),
                unh: int("UnH"),
                fkd: int("Fkd"),
                pd: int("Pd"),
                sts: int("Sts"),
                lp: text("Lp"),
                fl: text("Fl"),
                status: 377,
                device: None,
            };
            let random: Value = nextjson::from_str(cols[5]).unwrap();
            let random = medusa::Random {
                message: random.get("Message").and_then(Value::as_u64).unwrap() as u32,
                key: random.get("Key").and_then(Value::as_u64).unwrap() as u32,
                packed: random.get("Packed").and_then(Value::as_u64).unwrap() as u32,
            };
            let query = cols[0].split_once('?').unwrap().1;
            let input = medusa::Input::new(query, body.as_deref(), ts)
                .expect("vector selects a supported field-13 variant");
            assert_eq!(
                medusa::assemble(&input, device, &env, random),
                cols[6],
                "line {}",
                checked
            );
            checked += 1;
        }
        assert!(checked >= 8);
    }

    #[test]
    fn field13_matches_sdk_vectors() {
        let mut tails = 0;
        let mut heads = 0;
        for line in data_lines(F13) {
            let cols: Vec<&str> = line.split(':').collect();
            assert_eq!(cols.len(), 3, "malformed f13 vector");
            let input = hex::decode(cols[0]).unwrap();
            assert_eq!(input.len(), 52);
            let variant: u32 = cols[1].parse().unwrap();
            let expected = hex::decode(cols[2]).unwrap();
            assert_eq!(expected.len(), 20);
            let query: [u8; 32] = input[..32].try_into().unwrap();
            let body: [u8; 16] = input[32..48].try_into().unwrap();
            let ts = u32::from_le_bytes(input[48..].try_into().unwrap());
            let head: [u8; 16] = expected[..16].try_into().unwrap();
            assert_eq!(f13::tail(&head).as_slice(), &expected[16..], "line {tails}");
            tails += 1;
            let computed = match variant {
                5 => Some(f13::head_md5(&query, &body, ts)),
                12 => Some(f13::head_sha(&query, &body, ts)),
                _ => None,
            };
            if let Some(computed) = computed {
                assert_eq!(computed.as_slice(), &expected[..16], "line {tails}");
                heads += 1;
            }
        }
        assert!(tails >= 320);
        assert!(heads >= 60);
    }

    fn start_live(token: &str) -> String {
        let mut token = token.to_owned();
        for _ in 0..4 {
            let media = api::start(&token, "DIRECT").expect("CENC proxy");
            let Some(next) = media.retry_token else {
                return media.url;
            };
            token = next;
        }
        panic!("unexpected chain of media redirects");
    }

    #[test]
    #[ignore = "live Hongguo API; set SABLEEN_HONGGUO_LIVE_EPISODE"]
    fn live_anonymous_playback_decodes() {
        let id = std::env::var("SABLEEN_HONGGUO_LIVE_EPISODE")
            .expect("set SABLEEN_HONGGUO_LIVE_EPISODE to run the live test");
        let prepared = api::prepare("", &id, "DIRECT", 0).expect("anonymous playback");
        println!(
            "available={:?} selected={}",
            prepared.qualities, prepared.selected
        );
        assert!(prepared.stream_url.starts_with("https://"));
        assert!(prepared.size > 0);
        assert!(prepared.encrypted);
        println!(
            "episode={id} size={} duration={} encrypted={}",
            prepared.size, prepared.duration_ms, prepared.encrypted
        );
        let url = start_live(&prepared.token);
        let directory = tempfile::tempdir().unwrap();
        for percent in [30, 50] {
            let start = std::time::Instant::now();
            let mut steps = 1;
            while !crate::cenc::prefetch(&url, directory.path().to_str().unwrap(), percent).unwrap()
            {
                steps += 1;
            }
            println!(
                "prefix={percent}% steps={steps} elapsed={:?}",
                start.elapsed()
            );
        }
        let ffmpeg = std::env::var("SABLEEN_FFMPEG").unwrap_or_else(|_| "ffmpeg".into());
        let output = std::process::Command::new(ffmpeg)
            .args([
                "-nostdin",
                "-loglevel",
                "error",
                "-xerror",
                "-i",
                &url,
                "-map",
                "0:v:0",
                "-map",
                "0:a:0",
                "-t",
                "3",
                "-f",
                "null",
                "-",
            ])
            .output()
            .expect("run ffmpeg");
        crate::api::media::close_cenc_playback(url);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    #[ignore = "live Hongguo API; set SABLEEN_HONGGUO_LIVE_EPISODE"]
    fn live_anonymous_proxy_rewrites_the_container() {
        use courierust::courierust_http::method::Method;

        let id = std::env::var("SABLEEN_HONGGUO_LIVE_EPISODE")
            .expect("set SABLEEN_HONGGUO_LIVE_EPISODE to run the live test");
        let prepared = api::prepare("", &id, "DIRECT", 0).expect("anonymous playback");
        assert!(prepared.encrypted, "expected an encrypted episode");
        let url = start_live(&prepared.token);
        let client = courierust::courierust_client::Client::with_config(
            courierust::courierust_client::ClientConfig {
                max_body: prepared.size as usize + 1,
                ..Default::default()
            },
        );
        let response = client
            .request(&url, Method::GET)
            .send()
            .expect("proxy request");
        assert_eq!(response.status.as_u16(), 200);
        let media = response
            .body
            .collect_limited(prepared.size as usize)
            .expect("proxy body")
            .into_vec();
        crate::api::media::close_cenc_playback(url);
        assert_eq!(media.len(), prepared.size as usize);
        let mut top = Vec::new();
        let mut pos = 0;
        while pos + 8 <= media.len() {
            let size = u32::from_be_bytes(media[pos..pos + 4].try_into().unwrap()) as usize;
            let kind = &media[pos + 4..pos + 8];
            assert!(size >= 8 && pos + size <= media.len(), "invalid MP4 box");
            top.push((kind, pos, pos + size));
            pos += size;
        }
        assert_eq!(pos, media.len());
        assert!(top.iter().any(|(kind, ..)| *kind == b"mdat"));
        let (_, start, end) = top
            .iter()
            .find(|(kind, ..)| *kind == b"moov")
            .expect("moov");
        let moov = &media[*start..*end];
        for removed in [b"sinf".as_slice(), b"senc", b"saiz", b"saio", b"pssh"] {
            assert!(
                !moov.windows(removed.len()).any(|window| window == removed),
                "moov still contains {}",
                String::from_utf8_lossy(removed)
            );
        }
        assert!(
            moov.windows(4)
                .any(|window| window == b"avc1" || window == b"hvc1"),
            "moov has no original sample entry"
        );

        // The first sample of a video track starts with a length-prefixed NAL
        // unit. A wrong key leaves random bytes there, so a plausible length and
        // NAL header across every chunk table is strong evidence of decryption.
        let media_ranges: Vec<_> = top
            .iter()
            .filter(|(kind, ..)| *kind == b"mdat")
            .map(|(_, start, end)| *start..*end)
            .collect();
        let mut plausible = 0;
        for (at, _) in moov
            .windows(4)
            .enumerate()
            .filter(|(_, kind)| *kind == b"stco" || *kind == b"co64")
        {
            let header = at.saturating_sub(4);
            let Some(size) = moov
                .get(header..header + 4)
                .and_then(|bytes| bytes.try_into().ok())
                .map(u32::from_be_bytes)
            else {
                continue;
            };
            let body = at + 4;
            if size < 16 || body + 12 > moov.len() {
                continue;
            }
            let offset = if &moov[at..at + 4] == b"co64" {
                u64::from_be_bytes(moov[body + 8..body + 16].try_into().unwrap()) as usize
            } else {
                u32::from_be_bytes(moov[body + 8..body + 12].try_into().unwrap()) as usize
            };
            let Some(range) = media_ranges.iter().find(|range| range.contains(&offset)) else {
                continue;
            };
            let Some(prefix) = media.get(offset..offset + 5) else {
                continue;
            };
            let length = u32::from_be_bytes(prefix[..4].try_into().unwrap()) as usize;
            if length < 5 || offset + 4 + length > range.end {
                continue;
            }
            let header = prefix[4];
            let avc = header & 0x80 == 0 && matches!(header & 0x1f, 1 | 5 | 6 | 7 | 8 | 9);
            let hevc = header & 0x80 == 0 && (1..=40).contains(&((header >> 1) & 0x3f));
            plausible += usize::from(avc || hevc);
        }
        assert!(
            plausible > 0,
            "decrypted samples have no plausible NAL header"
        );
    }

    #[test]
    fn playback_model_selects_a_clearor_encrypted_mp4() {
        let model = r#"{
          "video_duration": 12.5,
          "video_list": [
            {"main_url":"https://cdn.example/low.mp4",
             "video_meta":{"vheight":360,"vwidth":640,"size":100,"codec_type":"bytevc1"}},
            {"main_url":"https://cdn.example/high.mp4",
             "video_meta":{"vheight":720,"vwidth":1280,"size":200,"codec_type":"bytevc1"},
             "encrypt_info":{"spade_a":"opaque","kid":"kid","encryption_method":"cenc-aes-ctr"}}
          ]
        }"#;
        let raw = format!(
            r#"{{"code":"0","data":{{"1004":{{"12345":{{"video_model":{}}}}}}}}}"#,
            nextjson::to_string(model).unwrap()
        );
        let parsed = playback::parse(raw.as_bytes(), "12345").unwrap();
        assert_eq!(parsed.duration_ms, 12500);
        let best = parsed.playable().remove(0);
        assert_eq!(best.url, "https://cdn.example/high.mp4");
        assert!(best.encrypted);
        assert_eq!(best.size, 200);
    }

    fn data_lines(text: &str) -> impl Iterator<Item = &str> {
        text.lines()
            .map(str::trim)
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
    }
}
