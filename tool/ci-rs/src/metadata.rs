use anyhow::{Context, Result, ensure};
use regex_lite::Regex;
use serde_json::Value;
use std::{
    env,
    fs::{self, OpenOptions},
    io::{self, Write},
    path::Path,
};

pub fn output(key: &str, value: &str) -> Result<()> {
    ensure!(
        !value.contains(['\r', '\n']),
        "Invalid workflow output {key}"
    );
    match env::var_os("GITHUB_OUTPUT") {
        Some(path) => writeln!(OpenOptions::new().append(true).open(path)?, "{key}={value}")?,
        None => println!("{key}={value}"),
    }
    Ok(())
}

pub fn valid_version(version: &str) -> bool {
    Regex::new(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
        .unwrap()
        .is_match(version)
}

pub fn version() -> Result<()> {
    fn declared(path: &str, pattern: &str) -> Result<String> {
        let text = fs::read_to_string(path)?;
        let regex = Regex::new(pattern)?;
        let mut matches = regex.captures_iter(&text);
        let declaration = matches
            .next()
            .with_context(|| format!("Missing version in {path}"))?;
        ensure!(matches.next().is_none(), "Duplicate versions in {path}");
        Ok(declaration[1].to_owned())
    }

    let version = declared("pubspec.yaml", r"(?m)^version: ([0-9.]+)\+[1-9][0-9]*\r?$")?;
    ensure!(
        valid_version(&version),
        "Expected an app version with three numeric components"
    );
    for path in [
        "rust/Cargo.toml",
        "rust/media-core/Cargo.toml",
        "tool/ci-rs/Cargo.toml",
    ] {
        let cargo: toml::Table = fs::read_to_string(path)?.parse()?;
        ensure!(
            cargo
                .get("package")
                .and_then(|p| p.get("version"))
                .and_then(toml::Value::as_str)
                == Some(&version),
            "{path} must declare {version}"
        );
    }
    for (path, pattern) in [
        ("rust_builder/pubspec.yaml", r"(?m)^version: ([0-9.]+)\r?$"),
        (
            "rust_builder/ios/rust_lib_sableen.podspec",
            r"(?m)^[ \t]*s\.version[ \t]*=[ \t]*'([0-9.]+)'\r?$",
        ),
        (
            "rust_builder/macos/rust_lib_sableen.podspec",
            r"(?m)^[ \t]*s\.version[ \t]*=[ \t]*'([0-9.]+)'\r?$",
        ),
    ] {
        ensure!(
            declared(path, pattern)? == version,
            "{path} must declare {version}"
        );
    }
    output("version", &version)
}

pub fn flutter_revision(expected: &str) -> Result<()> {
    let version: Value = serde_json::from_reader(io::stdin().lock())?;
    ensure!(
        version["frameworkRevision"].as_str() == Some(expected),
        "Wrong Flutter revision: expected {expected}, found {}",
        version["frameworkRevision"]
    );
    Ok(())
}

pub fn source_outputs(path: &Path) -> Result<()> {
    let plan: Value = serde_json::from_reader(fs::File::open(path)?)?;
    let shard = Regex::new(r"^(hongguo|comic)-[0-9]+$")?;
    let shards = plan["shards"].as_array().context("Missing source shards")?;
    ensure!(
        (1..=256).contains(&shards.len())
            && shards
                .iter()
                .all(|s| s.as_str().is_some_and(|s| shard.is_match(s))),
        "Invalid source shards"
    );
    let hash = plan["feed_sha256"]
        .as_str()
        .filter(|hash| crate::assets::valid_hash(hash))
        .context("Invalid feed checksum")?;
    output("shards", &serde_json::to_string(shards)?)?;
    output("feed_sha256", hash)
}
