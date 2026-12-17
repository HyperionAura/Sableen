use anyhow::{Context, Result, bail, ensure};
use regex_lite::Regex;
use std::{
    env, fs,
    io::Read,
    path::Path,
    process::{Command, Stdio},
    sync::LazyLock,
    thread,
    time::{Duration, Instant},
};
use wait_timeout::ChildExt;

const CATEGORIES: [(&str, &str); 2] = [("红果短剧", "hongguo"), ("红果漫剧", "comic")];
const RECOMMENDED: &str = "猜你喜欢";
const WINDOW: &str = "/data/local/tmp/sableen-window.xml";

fn capture(program: &str, args: &[&str], seconds: u64) -> Result<Vec<u8>> {
    let mut stdout = tempfile::tempfile()?;
    let mut stderr = tempfile::tempfile()?;
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(stdout.try_clone()?)
        .stderr(stderr.try_clone()?)
        .spawn()?;
    let Some(status) = child.wait_timeout(Duration::from_secs(seconds))? else {
        let _ = child.kill();
        child.wait()?;
        bail!("{program} timed out after {seconds}s");
    };
    use std::io::Seek;
    if !status.success() {
        stderr.rewind()?;
        let mut detail = Vec::new();
        stderr.take(4096).read_to_end(&mut detail)?;
        bail!(
            "{program} failed ({status}): {}",
            String::from_utf8_lossy(&detail).trim()
        );
    }
    stdout.rewind()?;
    let mut result = Vec::new();
    stdout.take(32 << 20).read_to_end(&mut result)?;
    ensure!(
        result.len() < 32 << 20,
        "Unexpectedly large output from {program}"
    );
    Ok(result)
}

fn adb(args: &[&str], seconds: u64) -> Result<Vec<u8>> {
    capture("adb", args, seconds)
}

#[derive(Clone)]
struct Node {
    label: String,
    bounds: String,
    selected: bool,
}

fn nodes() -> Result<Vec<Node>> {
    adb(&["shell", "rm", "-f", WINDOW], 10)?;
    adb(&["shell", "uiautomator", "dump", WINDOW], 20)?;
    // During rapid progress updates UI Automator can exit without a dump.
    // Use the shell exit status so a missing file is never parsed as XML.
    let xml = String::from_utf8(adb(&["shell", "cat", WINDOW], 10)?)?;
    Ok(roxmltree::Document::parse(&xml)?
        .descendants()
        .filter(|node| {
            node.has_tag_name("node") && node.attribute("package") == Some("com.blue.sableen")
        })
        .map(|node| Node {
            label: format!(
                "{} {}",
                node.attribute("text").unwrap_or_default(),
                node.attribute("content-desc").unwrap_or_default()
            )
            .trim()
            .to_owned(),
            bounds: node.attribute("bounds").unwrap_or_default().to_owned(),
            selected: node.attribute("selected") == Some("true"),
        })
        .collect())
}

fn wait_for(test: impl Fn(&str) -> bool, seconds: u64) -> Result<Node> {
    wait_for_screen(|items| items.iter().find(|node| test(&node.label)), seconds)
}

fn wait_for_screen(find: impl Fn(&[Node]) -> Option<&Node>, seconds: u64) -> Result<Node> {
    let start = Instant::now();
    let mut last = Vec::new();
    while start.elapsed() < Duration::from_secs(seconds) {
        if let Ok(current) = nodes() {
            if let Some(node) = find(&current) {
                return Ok(node.clone());
            }
            last = current;
        }
        thread::sleep(Duration::from_secs(1));
    }
    let labels = last
        .iter()
        .map(|node| node.label.as_str())
        .filter(|label| !label.is_empty())
        .take(24)
        .collect::<Vec<_>>();
    bail!("Expected Android screen did not appear. Visible labels: {labels:?}");
}

fn tap_at(x: u32, y: u32) -> Result<()> {
    adb(
        &["shell", "input", "tap", &x.to_string(), &y.to_string()],
        10,
    )?;
    Ok(())
}

fn center(node: &Node) -> Result<(u32, u32)> {
    static BOUNDS: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^\[(\d+),(\d+)\]\[(\d+),(\d+)\]$").unwrap());
    let bounds = BOUNDS
        .captures(&node.bounds)
        .context("Missing Android tap bounds")?;
    let x1: u32 = bounds[1].parse()?;
    let y1: u32 = bounds[2].parse()?;
    let x2: u32 = bounds[3].parse()?;
    let y2: u32 = bounds[4].parse()?;
    ensure!(x1 < x2 && y1 < y2, "Invalid Android tap bounds");
    Ok((x1.midpoint(x2), y1.midpoint(y2)))
}

fn tap(node: Node) -> Result<()> {
    let (x, y) = center(&node)?;
    tap_at(x, y)
}

fn card_category(node: &Node) -> Option<&str> {
    let (badge, details) = node.label.split_once('\n')?;
    let category = badge.split(" · ").next()?;
    (!details.trim().is_empty() && CATEGORIES.iter().any(|(name, _)| *name == category))
        .then_some(category)
}

// The first visible row varies with the chart, local history and refresh seed.
// Check the selected chip and the resulting cards in the same UI snapshot.
fn wait_for_channel(label: &str) -> Result<()> {
    wait_for_screen(
        |items| {
            let chip = items
                .iter()
                .find(|node| node.selected && node.label == label)?;
            let mut categories = items.iter().filter_map(card_category).peekable();
            categories.peek()?;
            (label == RECOMMENDED || categories.all(|category| category == label)).then_some(chip)
        },
        60,
    )?;
    Ok(())
}

fn enter_catalog() -> Result<()> {
    let screen = wait_for_screen(
        |items| {
            items
                .iter()
                .find(|node| node.selected && node.label == RECOMMENDED)
                .or_else(|| {
                    // The center playback action stays in the accessibility
                    // tree even after the startup player's header hides.
                    items
                        .iter()
                        .find(|node| matches!(node.label.as_str(), "播放" | "暂停"))
                })
        },
        60,
    )?;
    if screen.label != RECOMMENDED {
        adb(&["shell", "input", "keyevent", "KEYCODE_BACK"], 10)?;
    }
    wait_for_channel(RECOMMENDED)
}

fn diagnostic() -> Result<()> {
    if let Some(directory) = env::var_os("RUNNER_TEMP") {
        fs::write(
            Path::new(&directory).join("android-playback.png"),
            adb(&["exec-out", "screencap", "-p"], 12)?,
        )?;
    }
    Ok(())
}

pub fn catalog() -> Result<()> {
    let result = (|| {
        enter_catalog()?;
        for (label, key) in CATEGORIES {
            tap(wait_for(|name| name == label, 60)?)?;
            wait_for_channel(label)?;
            println!("Installed APK displays the {key} catalog");
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = diagnostic();
    }
    result
}

#[cfg(feature = "android-offline")]
pub use media::offline;

#[cfg(feature = "android-offline")]
mod media;
