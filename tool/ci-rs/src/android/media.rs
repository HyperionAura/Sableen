use super::*;
use crate::{
    assets::{rows, text},
    document::{field, read, unsigned},
};
use image::{RgbImage, imageops};
use nextjson::{Value, formats::Json};
use rust_lib_sableen::api::theater::{fetch_publisher_playlist, fetch_publisher_segments};
use sha2::{Digest, Sha256};
use std::io::Write;

static CLOCK: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(\d+):(\d{2})\s*/\s*(\d+):(\d{2})").unwrap());
static CONNECTION: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?im)Active default network:\s*(none|null)\s*$").unwrap());

fn first_title(key: &str) -> Result<Value> {
    let catalog = read(format!("assets/catalogs/{key}.json"), Json)?;
    rows(field(&catalog, "dramas"))?
        .first()
        .cloned()
        .context("Empty Android catalog")
}

fn find_title(category: &str, title: &str) -> Result<Node> {
    tap(wait_for(|label| label == category, 60)?)?;
    wait_for_channel(category)?;
    // The published test title can occur below the live recommendations.
    // Scroll by overlapping pages, avoiding the floating navigation bar.
    let size = String::from_utf8(shell(&["wm", "size"])?)?;
    let (width, height) = size
        .split_whitespace()
        .last()
        .and_then(|size| size.split_once('x'))
        .context("Missing Android screen dimensions")?;
    let x = (width.parse::<u32>()? / 2).to_string();
    let height = height.parse::<u32>()?;
    let bottom = (height * 3 / 4).to_string();
    let top = (height / 4).to_string();
    let start = Instant::now();
    let mut previous = Vec::new();
    while start.elapsed() < Duration::from_secs(300) {
        let items = nodes()?;
        let mut page = Vec::new();
        for item in items {
            if card_category(&item) != Some(category) {
                continue;
            }
            let (_, y) = center(&item)?;
            if item.label.lines().nth(1) == Some(title) && y < height * 4 / 5 {
                return Ok(item);
            }
            page.push((item.label, y));
        }
        if page == previous {
            break;
        }
        previous = page;
        shell(&["input", "swipe", &x, &bottom, &x, &top, "650"])?;
    }
    bail!("Could not locate {title} in {category}")
}

fn publisher_episode(title: &Value) -> Result<(Value, Value)> {
    let edition_sources = read("assets/publishers/flickreels-sources.json", Json)?;
    let editions = read("assets/publishers/flickreels.json", Json)?;
    let title_id = field(title, "id");
    let source = rows(&edition_sources)?
        .iter()
        .find(|source| field(source, "catalogId") == title_id);
    let edition = source.and_then(|source| {
        rows(field(&editions, "dramas"))
            .ok()?
            .iter()
            .find(|edition| field(edition, "id") == field(source, "editionId"))
    });
    let full = rows(field(title, "episodes"))?
        .iter()
        .filter(|episode| {
            unsigned(field(episode, "durationMs"))
                .zip(unsigned(field(episode, "listedMs")))
                .is_some_and(|(actual, listed)| {
                    actual > 0 && listed > 0 && actual.abs_diff(listed) <= 1000
                })
                && unsigned(field(episode, "bytes")).is_some_and(|bytes| bytes > 0)
                && field(episode, "sha256")
                    .as_str()
                    .is_some_and(crate::assets::valid_hash)
        })
        .collect::<Vec<_>>();
    let separate = edition.filter(|edition| full.is_empty() && field(edition, "id") != title_id);
    for id in rows(field(separate.unwrap_or(title), "published_ids"))? {
        if let Some(episode) = full.iter().find(|episode| field(episode, "id") == id) {
            return Ok(((*episode).clone(), Value::Null));
        }
        if let Some(edition) =
            edition.filter(|edition| separate.is_some() || field(edition, "id") == title_id)
            && let Some(episode) = rows(field(edition, "episodes"))?
                .iter()
                .find(|episode| field(episode, "id") == id)
        {
            return Ok((
                episode.clone(),
                source
                    .cloned()
                    .context("Missing publisher edition source")?,
            ));
        }
    }
    bail!("No measured full episode for {}", text(title, "title")?);
}

fn reference_input(episode: &Value, source: &Value, scratch: &Path) -> Result<String> {
    let renditions: Value = read("assets/renditions/index.json", Json)?;
    if let Some(converted) = renditions.get(text(episode, "sha256")?) {
        return Ok(format!(
            "assets/renditions/{}.mp4",
            text(converted, "sha256")?
        ));
    }
    let url = text(episode, "url")?;
    if source.is_null() {
        return Ok(url.to_owned());
    }
    let number: u32 = url
        .rsplit_once("/episode-")
        .context("Invalid publisher episode URL")?
        .1
        .parse()?;
    let name = text(source, "episodeName")?.replace("{n}", &number.to_string());
    let duration =
        u32::try_from(unsigned(field(episode, "listedMs")).context("Missing listed duration")?)?;
    let playlist = fetch_publisher_playlist(url.into(), name, duration, "DIRECT".into())
        .map_err(anyhow::Error::msg)?;
    let segments = fetch_publisher_segments(playlist, duration, "DIRECT".into())
        .map_err(anyhow::Error::msg)?;
    let mut remaining =
        unsigned(field(episode, "bytes")).context("Missing publisher byte count")?;
    let mut digest = Sha256::new();
    let path = scratch.join("publisher.ts");
    let mut file = fs::File::create(&path)?;
    for segment in segments {
        let bytes = capture(
            "curl",
            &[
                "-fsS",
                "--proto",
                "=https",
                "--max-time",
                "20",
                "--retry",
                "2",
                "--retry-max-time",
                "32",
                "--max-filesize",
                "33554431",
                "--",
                &segment.url,
            ],
            36,
        )?;
        ensure!(
            bytes.first() == Some(&0x47) && bytes.len().is_multiple_of(188),
            "Invalid publisher MPEG-TS segment"
        );
        remaining = remaining
            .checked_sub(bytes.len() as u64)
            .context("Publisher stream exceeds the catalog size")?;
        digest.update(&bytes);
        file.write_all(&bytes)?;
    }
    ensure!(
        remaining == 0 && hex::encode(digest.finalize()) == text(episode, "sha256")?,
        "Publisher reference does not match the catalog size and SHA-256"
    );
    path.into_os_string()
        .into_string()
        .map_err(|_| anyhow::anyhow!("Non-UTF-8 temporary path"))
}

const REFERENCE_FPS: usize = 24;
const MIN_FRAME_GAP: usize = REFERENCE_FPS * 3 / 4; // 750 ms
const MIN_END_FRAME: usize = REFERENCE_FPS * 9 / 4; // 2.25 s

struct Reference {
    aspect: f64,
    frames: Vec<Vec<u8>>,
    minimum: Duration,
}

impl Reference {
    fn closest(&self, actual: &[u8], elapsed: Duration) -> Result<(usize, f64)> {
        // Checks start at the beginning at 1x. A repeated scene later in the
        // episode cannot be the current frame. Allow for ADB and clock skew.
        let latest = (elapsed.as_secs_f64() * REFERENCE_FPS as f64) as usize + REFERENCE_FPS;
        self.frames
            .iter()
            .take(latest + 1)
            .enumerate()
            .map(|(i, expected)| (i, difference(actual, expected)))
            .min_by(|a, b| a.1.total_cmp(&b.1))
            .context("No reference frame")
    }
}

fn signature(frame: &RgbImage) -> Vec<u8> {
    imageops::crop_imm(frame, 4, 8, 24, 16)
        .to_image()
        .into_raw()
}

fn reference_frames(episode: &Value, source: &Value) -> Result<Reference> {
    let scratch = tempfile::tempdir()?;
    let input = reference_input(episode, source, scratch.path())?;
    let probe = capture(
        "ffprobe",
        &[
            "-v",
            "error",
            "-rw_timeout",
            "15000000",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height",
            "-of",
            "json",
            &input,
        ],
        30,
    )?;
    let info: Value = nextjson::from_slice(&probe)
        .map_err(anyhow::Error::msg)
        .context("Parse ffprobe JSON")?;
    let stream = field(&info, "streams")
        .as_array()
        .and_then(|streams| streams.first())
        .context("Missing video stream")?;
    let width = field(stream, "width")
        .as_f64()
        .context("Missing video width")?;
    let height = field(stream, "height")
        .as_f64()
        .context("Missing video height")?;
    ensure!(width > 0.0 && height > 0.0, "Invalid reference dimensions");
    let frames = capture(
        "ffmpeg",
        &[
            "-nostdin",
            "-v",
            "error",
            "-rw_timeout",
            "15000000",
            "-i",
            &input,
            "-t",
            "24",
            "-an",
            "-vf",
            // Match the RGB screenshot's triangle filter. Scaling subsampled
            // YUV first shifts saturated edges and makes distinct frames alias.
            &format!("fps={REFERENCE_FPS},format=rgb24,scale=32:32:flags=bilinear"),
            "-pix_fmt",
            "rgb24",
            "-f",
            "rawvideo",
            "-",
        ],
        80,
    )?;
    let stride = 32 * 32 * 3;
    ensure!(
        frames.len().is_multiple_of(stride) && frames.len() >= 3 * REFERENCE_FPS * stride,
        "Not enough reference frames"
    );
    let frames = frames
        .chunks_exact(stride)
        .map(|frame| signature(&RgbImage::from_raw(32, 32, frame.to_vec()).unwrap()))
        .collect();
    let minimum = if unsigned(field(episode, "durationMs")).unwrap_or(0) > 15_000 {
        Duration::from_secs(10)
    } else {
        Duration::ZERO
    };
    Ok(Reference {
        aspect: width / height,
        frames,
        minimum,
    })
}

fn difference(left: &[u8], right: &[u8]) -> f64 {
    let sum: u32 = left
        .iter()
        .zip(right)
        .map(|(&a, &b)| u32::from(a.abs_diff(b)))
        .sum();
    f64::from(sum) / left.len() as f64
}

fn observe(reference: &Reference) -> Result<(u32, u32)> {
    let density = String::from_utf8(shell(&["wm", "density"])?)?;
    let dpi = density
        .split_whitespace()
        .last()
        .context("Missing Android display density")?
        .parse::<f64>()?;
    ensure!(dpi > 0.0, "Invalid Android display density");
    let start = Instant::now();
    let mut first: Option<(usize, Vec<u8>)> = None;
    let mut best = (f64::INFINITY, Vec::new());
    thread::sleep(reference.minimum);
    let minimum_frame = reference.minimum.as_secs() as usize * REFERENCE_FPS;
    while start.elapsed() < Duration::from_secs(65) {
        let png = adb(&["exec-out", "screencap", "-p"], 12)?;
        let image = image::load_from_memory_with_format(&png, image::ImageFormat::Png)?.into_rgb8();
        let (w, h) = image.dimensions();
        let (width, height) = (f64::from(w), f64::from(h));
        let video_width = width.min(height * reference.aspect);
        let video_height = height.min(width / reference.aspect);
        // Match BoxFit.contain and portraitWideVideoAlignment in the theater.
        // Compact portrait screens reserve more room below landscape video.
        let y = if height >= width && width * 160.0 / dpi < 600.0 && reference.aspect > 1.0 {
            0.43
        } else {
            0.5
        };
        let left = ((width - video_width) / 2.0).round() as u32;
        let top = ((height - video_height) * y).round() as u32;
        let size = (video_width.round() as u32, video_height.round() as u32);
        ensure!(
            size.0 > 0 && size.1 > 0 && left + size.0 <= w && top + size.1 <= h,
            "Invalid screenshot crop"
        );
        let region = imageops::crop_imm(&image, left, top, size.0, size.1);
        let actual = signature(&imageops::resize(
            &*region,
            32,
            32,
            imageops::FilterType::Triangle,
        ));
        let (frame, error) = reference.closest(&actual, start.elapsed())?;
        if error < best.0 {
            best = (error, png);
        }
        if error < 20.0 && frame > minimum_frame {
            if let Some((origin, initial)) = &first
                && frame >= MIN_END_FRAME.max(origin + MIN_FRAME_GAP)
                && difference(initial, &actual) > 6.0
                && difference(&reference.frames[*origin], &reference.frames[frame]) > 6.0
            {
                println!(
                    "Decoded publisher frames at {:.2}s and {:.2}s",
                    *origin as f64 / REFERENCE_FPS as f64,
                    frame as f64 / REFERENCE_FPS as f64
                );
                return Ok((w, h));
            }
            if first.as_ref().is_none_or(|(origin, _)| frame < *origin) {
                first = Some((frame, actual));
            }
        }
        thread::sleep(Duration::from_millis(200));
    }
    if let Some(directory) = env::var_os("RUNNER_TEMP")
        && !best.1.is_empty()
    {
        fs::write(Path::new(&directory).join("android-playback.png"), &best.1)?;
    }
    bail!(
        "No advancing publisher frames. Minimum RGB difference {:.1}, first match (seconds) {:?}",
        best.0,
        first.map(|(frame, _)| frame as f64 / REFERENCE_FPS as f64)
    );
}

fn shell(args: &[&str]) -> Result<Vec<u8>> {
    adb(&[&["shell"], args].concat(), 20)
}

fn cold_start() -> Result<()> {
    let status = shell(&[
        "am",
        "start",
        "-S",
        "-W",
        "-n",
        "com.blue.sableen/.MainActivity",
    ])?;
    ensure!(
        String::from_utf8_lossy(&status).contains("Status: ok"),
        "Android cold start failed"
    );
    Ok(())
}

fn disconnected() -> Result<bool> {
    let status = shell(&["dumpsys", "connectivity"])?;
    Ok(CONNECTION.is_match(&String::from_utf8_lossy(&status)))
}

fn playhead(label: &str) -> Option<u64> {
    let clock = CLOCK.captures(label)?;
    let seconds = |minute: usize, second: usize| {
        clock[minute]
            .parse::<u64>()
            .unwrap_or(0)
            .saturating_mul(60)
            .saturating_add(clock[second].parse::<u64>().unwrap_or(0))
    };
    (seconds(3, 4) > 2).then(|| seconds(1, 2))
}

fn prepare_replay() -> Result<()> {
    // On restart playback resumes from the last saved position. Drag the
    // slider thumb to the start so both runs cover the same reference frames.
    let thumb = wait_for_screen(
        |items| {
            let clock = items
                .iter()
                .find(|node| playhead(&node.label).is_some_and(|s| s >= 2))?;
            let (elapsed, _) = clock.label.split_once('/')?;
            items.iter().find(|node| node.label == elapsed.trim())
        },
        30,
    )?;
    let (x, y) = center(&thumb)?;
    let y = y.to_string();
    shell(&["input", "swipe", &x.to_string(), &y, "1", &y, "450"])?;
    wait_for(|name| playhead(name) == Some(0), 15)?;
    Ok(())
}

fn saved_download(title: &str) -> Result<Node> {
    let row = wait_for(
        |label| {
            let Some((name, status)) = label.split_once('\n') else {
                return false;
            };
            // A multi-rendition download also shows its dimensions.
            (name == title
                || name
                    .strip_prefix(title)
                    .is_some_and(|s| s.starts_with(" · ")))
                && (status == "已保存" || status.starts_with("下载失败"))
        },
        60,
    )?;
    ensure!(
        row.label.ends_with("\n已保存"),
        "Android download failed for {title}"
    );
    Ok(row)
}

fn verify_offline(channels: &[(&str, &str)]) -> Result<()> {
    ensure!(
        String::from_utf8(shell(&["getprop", "ro.kernel.qemu"])?)?.trim() == "1",
        "The offline playback check requires an Android emulator"
    );
    let mut verified = Vec::new();
    for &(label, key) in channels {
        let title = first_title(key)?;
        let title_name = text(&title, "title")?;
        let (episode, source) = publisher_episode(&title)?;
        let reference = reference_frames(&episode, &source)?;
        if !verified.is_empty() {
            // Start at the channel selector regardless of the last scroll offset.
            cold_start()?;
        }
        enter_catalog()?;
        tap(find_title(label, title_name)?)?;
        let (width, height) = observe(&reference)?;
        tap_at(width / 2, height / 2)?;
        prepare_replay()?;
        tap(wait_for(|name| name.contains("离线下载"), 15)?)?;
        let episode_title = text(&episode, "title")?;
        let action = format!("下载 {episode_title}");
        tap(wait_for(|name| name == action, 15)?)?;
        let saved_title = format!("{title_name} · {episode_title}");
        saved_download(&saved_title)?;
        shell(&["input", "keyevent", "4"])?;
        wait_for(|name| name.contains("离线下载"), 15)?;
        shell(&["input", "keyevent", "4"])?;
        println!("Installed APK played and saved the {key} episode");
        verified.push((saved_title, reference, !source.is_null()));
    }
    let replay = (|| {
        shell(&["svc", "wifi", "disable"])?;
        shell(&["svc", "data", "disable"])?;
        let start = Instant::now();
        while !disconnected()? {
            ensure!(
                start.elapsed() < Duration::from_secs(15),
                "Emulator still has a default network"
            );
            thread::sleep(Duration::from_millis(500));
        }
        for (title, frames, transport_stream) in &verified {
            cold_start()?;
            enter_catalog()?;
            // Watched titles can leave the feed. Downloads opens the saved file.
            tap(wait_for(|name| name.lines().next() == Some("下载"), 60)?)?;
            let saved = saved_download(title)?;
            ensure!(disconnected()?, "Emulator reconnected before playback");
            tap(saved)?;
            let (width, height) = observe(frames)?;
            if *transport_stream {
                // A decoder flush at the start of a saved MPEG-TS file can
                // stall the emulator even when the original HLS stream plays.
                tap_at(width / 2, height / 2)?;
                prepare_replay()?;
                tap_at(width / 2, height / 2)?;
                observe(frames)?;
            }
            ensure!(disconnected()?, "Emulator reconnected during playback");
            println!("Verified cold-start offline playback: {title}");
        }
        Ok(())
    })();
    let wifi = shell(&["svc", "wifi", "enable"]);
    let data = shell(&["svc", "data", "enable"]);
    replay.and(wifi.map(|_| ())).and(data.map(|_| ()))
}

pub fn offline(channel: Option<&str>) -> Result<()> {
    let channels = match channel {
        None => CATEGORIES.as_slice(),
        Some(key) => std::slice::from_ref(
            CATEGORIES
                .iter()
                .find(|(_, name)| *name == key)
                .context("Expected Android channel hongguo or comic")?,
        ),
    };
    let result = verify_offline(channels);
    if result.is_err()
        && let Some(directory) = env::var_os("RUNNER_TEMP")
        && !Path::new(&directory).join("android-playback.png").exists()
    {
        let _ = diagnostic();
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recurring_scene_cannot_jump_past_elapsed_playback() {
        let mut frames = vec![vec![0, 0, 0]; 24 * REFERENCE_FPS];
        let current = 11 * REFERENCE_FPS + 17;
        let repeated = 23 * REFERENCE_FPS + 6;
        frames[current] = vec![200, 131, 30];
        frames[repeated] = vec![200, 130, 30];
        let reference = Reference {
            aspect: 9.0 / 16.0,
            frames,
            minimum: Duration::from_secs(10),
        };
        let image = [200, 130, 30];
        let closest = |s| reference.closest(&image, Duration::from_secs(s)).unwrap().0;
        assert_eq!(closest(12), current);
        assert_eq!(closest(23), repeated);
    }
}
