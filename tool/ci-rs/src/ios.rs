use crate::document::field;
use anyhow::{Context, Error, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use nextjson::Value;
use std::{
    env, fs, io,
    process::Command,
    thread,
    time::{Duration, Instant},
};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(90);

fn device(devices: &Value) -> Result<&str> {
    let prefix = "com.apple.CoreSimulator.SimRuntime.iOS-";
    let mut runtimes = field(devices, "devices")
        .as_object()
        .context("Missing simulator runtimes")?
        .iter()
        .filter_map(|(name, entries)| {
            Some((
                name.strip_prefix(prefix)?
                    .split('-')
                    .map(str::parse::<u32>)
                    .collect::<Result<Vec<_>, _>>()
                    .ok()?,
                entries,
            ))
        })
        .collect::<Vec<_>>();
    runtimes.sort_unstable_by(|a, b| b.0.cmp(&a.0));
    for (_, entries) in runtimes {
        let entries = entries
            .as_array()
            .context("Invalid simulator device list")?;
        if let Some(phone) = entries
            .iter()
            .filter(|device| {
                field(device, "isAvailable").as_bool() == Some(true)
                    && field(device, "name")
                        .as_str()
                        .is_some_and(|name| name.starts_with("iPhone"))
            })
            .min_by_key(|device| field(device, "state").as_str() != Some("Booted"))
        {
            return field(phone, "udid")
                .as_str()
                .context("Missing simulator UDID");
        }
    }
    bail!("No available iPhone simulator")
}

pub fn select_device() -> Result<()> {
    let input = io::read_to_string(io::stdin().lock())?;
    let list = nextjson::from_str(&input)
        .map_err(Error::msg)
        .context("Parse simulator JSON")?;
    println!("{}", device(&list)?);
    Ok(())
}

fn service_url(log: &str) -> Option<url::Url> {
    log.lines().rev().find_map(|line| {
        let (_, value) = line.split_once("The Dart VM service is listening on ")?;
        let uri = url::Url::parse(value.trim()).ok()?;
        (uri.scheme() == "http" && uri.host_str() == Some("127.0.0.1") && uri.port().is_some())
            .then_some(uri)
    })
}

pub fn run() -> Result<()> {
    let simulator = env::var("SIMULATOR_UDID")?;
    let verify = env::var("SABLEEN_VERIFY_PLAYBACK")?;
    let target = "integration_test/playback_test.dart";
    let sample = STANDARD.encode(fs::read("rust/tests/data/cenc-av.mp4")?);
    let status = Command::new("flutter")
        .args([
            "build",
            "ios",
            "--simulator",
            "--debug",
            "-t",
            target,
            &format!("--dart-define=SABLEEN_VERIFY_PLAYBACK={verify}"),
            &format!("--dart-define=SABLEEN_CENC_TEST_FILE=base64:{sample}"),
        ])
        .status()?;
    ensure!(status.success(), "Simulator build failed: {status}");
    let status = Command::new("xcrun")
        .args([
            "simctl",
            "install",
            &simulator,
            "build/ios/iphonesimulator/Runner.app",
        ])
        .status()?;
    ensure!(status.success(), "Simulator install failed: {status}");
    let launch = Command::new("xcrun")
        .args([
            "simctl",
            "launch",
            &simulator,
            "com.blue.sableen",
            "--disable-vm-service-publication",
        ])
        .output()?;
    ensure!(
        launch.status.success(),
        "Simulator launch failed: {}",
        String::from_utf8_lossy(&launch.stderr)
    );
    let pid: u32 = std::str::from_utf8(&launch.stdout)?
        .trim()
        .strip_prefix("com.blue.sableen: ")
        .context("Missing Runner PID")?
        .parse()?;
    // The simulator may emit its only VM service announcement before the live
    // Flutter log reader attaches. Query the stored log of this exact process.
    let deadline = Instant::now() + STARTUP_TIMEOUT;
    let predicate = format!(
        "processIdentifier == {pid} AND eventMessage CONTAINS 'The Dart VM service is listening on '"
    );
    let uri = loop {
        let output = Command::new("xcrun")
            .args([
                "simctl",
                "spawn",
                &simulator,
                "log",
                "show",
                "--last",
                "2m",
                "--style",
                "compact",
                "--predicate",
                &predicate,
            ])
            .output()?;
        ensure!(
            output.status.success(),
            "Reading simulator log failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        if let Some(uri) = service_url(std::str::from_utf8(&output.stdout)?) {
            break uri;
        }
        ensure!(
            Instant::now() < deadline,
            "No VM service announcement for simulator process {pid}"
        );
        thread::sleep(Duration::from_secs(1));
    };
    let status = Command::new("flutter")
        .args([
            "drive",
            "--no-pub",
            "-d",
            &simulator,
            "-t",
            target,
            "--driver=test_driver/integration_test.dart",
            &format!("--use-existing-app={uri}"),
        ])
        .status()?;
    ensure!(status.success(), "iOS integration tests failed: {status}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn simulator_service_discovery_keeps_the_auth_path() {
        let prefix = "Runner[34:ab] (Flutter) flutter: The Dart VM service is listening on ";
        assert_eq!(
            service_url(&format!("{prefix}http://127.0.0.1:53067/abc=/\n"))
                .unwrap()
                .path(),
            "/abc=/"
        );
        assert!(service_url(&format!("{prefix}https://example.org:1234")).is_none());
    }

    #[test]
    fn newest_ios_runtime_wins_and_booted_iphone_is_preferred() {
        let device_list = nextjson::json!({"devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-9": [{"udid":"old","isAvailable":true,"name":"iPhone","state":"Booted"}],
            "com.apple.CoreSimulator.SimRuntime.iOS-18-10": [
                {"udid":"off","isAvailable":true,"name":"iPhone","state":"Shutdown"},
                {"udid":"tablet","isAvailable":true,"name":"iPad","state":"Booted"},
                {"udid":"chosen","isAvailable":true,"name":"iPhone","state":"Booted"}
            ]
        }});
        assert_eq!(device(&device_list).unwrap(), "chosen");
    }
}
