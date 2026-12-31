use crate::document::{field, read, unsigned};
use anyhow::{Context, Error, Result, ensure};
use nextjson::{
    Value,
    formats::{self, Json, Json5, Toml, Yaml},
};
use regex_lite::Regex;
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

/// Keep the build number in the release identity. The bounds match Android's
/// base-100 versionCode scheme, including the upper bound on the major version.
pub fn flutter_version(value: &str) -> Result<(&str, [u8; 4])> {
    let (base, build) = value
        .split_once('+')
        .context("Expected major.minor.patch+build")?;
    let mut fields = base.split('.');
    let mut number = |limit| -> Result<u8> {
        let field = fields.next().context("Missing Flutter version component")?;
        let n: u8 = field.parse().context("Invalid Flutter version component")?;
        ensure!(
            n <= limit && n.to_string() == field,
            "Invalid version component {field}"
        );
        Ok(n)
    };
    let major = number(20)?;
    let minor = number(99)?;
    let patch = number(99)?;
    ensure!(fields.next().is_none(), "Expected three version components");
    let revision: u8 = build.parse().context("Invalid Flutter build number")?;
    ensure!(
        (1..=99).contains(&revision) && revision.to_string() == build,
        "Expected a build number from 1 to 99"
    );
    Ok((base, [major, minor, patch, revision]))
}

fn pubspec_version(text: &str) -> Result<String> {
    let document = formats::to_value(text.as_bytes(), Yaml).map_err(Error::msg)?;
    // NextJSON 0.1.6 keeps the last value of repeated YAML keys.
    let version_keys = text.lines().filter(|line| {
        line.split_once(':').is_some_and(|(key, _)| {
            matches!(key.trim_end(), "version" | "'version'" | "\"version\"")
        })
    });
    ensure!(version_keys.take(2).count() < 2, "Duplicate versions");
    field(&document, "version")
        .as_str()
        .map(str::to_owned)
        .context("Expected a version string")
}

fn read_pubspec_version(path: &str) -> Result<String> {
    let text = fs::read_to_string(path).with_context(|| format!("read {path}"))?;
    pubspec_version(&text).with_context(|| format!("parse {path}"))
}

pub fn checked_version() -> Result<String> {
    fn podspec_version(path: &str) -> Result<String> {
        let text = fs::read_to_string(path).with_context(|| format!("read {path}"))?;
        let regex = Regex::new(r"(?m)^[ \t]*s\.version[ \t]*=[ \t]*'([0-9.]+)'\r?$")?;
        let mut matches = regex.captures_iter(&text);
        let declaration = matches
            .next()
            .with_context(|| format!("Missing version in {path}"))?;
        ensure!(matches.next().is_none(), "Duplicate versions in {path}");
        Ok(declaration[1].to_owned())
    }

    let full = read_pubspec_version("pubspec.yaml")?;
    let (version, components) = flutter_version(&full)?;
    let manifest = "ohos/AppScope/app.json5";
    let harmony = read(manifest, Json5)?;
    let app = field(&harmony, "app");
    let code = components
        .into_iter()
        .fold(0u64, |code, component| code * 100 + u64::from(component));
    ensure!(
        field(app, "versionName").as_str() == Some(version)
            && unsigned(field(app, "versionCode")) == Some(code),
        "{manifest} must declare versionName {version} and versionCode {code}"
    );
    for path in [
        "rust/Cargo.toml",
        "rust/media-core/Cargo.toml",
        "tool/ci-rs/Cargo.toml",
    ] {
        let cargo: Value = read(path, Toml)?;
        ensure!(
            cargo.pointer("/package/version").and_then(Value::as_str) == Some(version),
            "{path} must declare {version}"
        );
    }
    let builder = "rust_builder/pubspec.yaml";
    ensure!(
        read_pubspec_version(builder)? == version,
        "{builder} must declare {version}"
    );
    for path in [
        "rust_builder/ios/rust_lib_sableen.podspec",
        "rust_builder/macos/rust_lib_sableen.podspec",
    ] {
        ensure!(
            podspec_version(path)? == version,
            "{path} must declare {version}"
        );
    }
    Ok(full)
}

pub fn version() -> Result<()> {
    output("version", &checked_version()?)
}

pub fn flutter_revision(expected: &str) -> Result<()> {
    let input = io::read_to_string(io::stdin().lock())?;
    let version = nextjson::from_str(&input)
        .map_err(Error::msg)
        .context("Parse Flutter version JSON")?;
    let revision = field(&version, "frameworkRevision");
    ensure!(
        revision.as_str() == Some(expected),
        "Wrong Flutter revision: expected {expected}, found {revision}"
    );
    Ok(())
}

pub fn source_outputs(path: &Path) -> Result<()> {
    let plan = read(path, Json)?;
    let shard = Regex::new(r"^(hongguo|comic)-[0-9]+$")?;
    let shards = field(&plan, "shards")
        .as_array()
        .context("Missing source shards")?;
    ensure!(
        (1..=256).contains(&shards.len())
            && shards
                .iter()
                .all(|s| s.as_str().is_some_and(|s| shard.is_match(s))),
        "Invalid source shards"
    );
    let hash = field(&plan, "feed_sha256")
        .as_str()
        .filter(|hash| crate::assets::valid_hash(hash))
        .context("Invalid feed checksum")?;
    output("shards", &nextjson::to_string(shards).map_err(Error::msg)?)?;
    output("feed_sha256", hash)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pubspec_version_uses_the_top_level_yaml_string() -> Result<()> {
        let yaml = "---\r\nname: sableen\r\n'version': '1.0.8+3' # release\r\nmetadata:\r\n  version: ignored\r\n";
        assert_eq!(pubspec_version(yaml)?, "1.0.8+3");
        assert!(pubspec_version("metadata:\n  version: 1.0.8\n").is_err());
        assert!(pubspec_version("version: 100\n").is_err());
        assert!(pubspec_version("version: 1.0.8\nbroken: [\n").is_err());
        assert_eq!(
            pubspec_version("version: 1.0.7\n\"version\": 1.0.8\n")
                .unwrap_err()
                .to_string(),
            "Duplicate versions"
        );
        Ok(())
    }

    #[test]
    fn flutter_build_numbers_are_part_of_release_order() -> Result<()> {
        let (base, first) = flutter_version("1.0.7+1")?;
        assert_eq!(base, "1.0.7");
        assert_eq!(first, [1, 0, 7, 1]);
        assert!(first < flutter_version("1.0.7+2")?.1);
        assert!(flutter_version("1.0.7+9")?.1 < flutter_version("1.0.7+10")?.1);
        assert!(flutter_version("1.0.7+99")?.1 < flutter_version("1.0.8+1")?.1);
        assert!(flutter_version("20.99.99+99").is_ok());
        Ok(())
    }

    #[test]
    fn reject_ambiguous_tags_and_invalid_android_codes() {
        for bad in [
            "1.0.7",
            "1.0+1",
            "1.0.7.0+1",
            "01.0.7+1",
            "1.0.7+02",
            "1.0.7+0",
            "1.0.7+100",
            "21.0.0+1",
            "1.100.0+1",
            "1.0.100+1",
            "1.0.7++1",
            "1.0.7+1\nref=main",
            "1.0.7-beta+1",
        ] {
            assert!(flutter_version(bad).is_err(), "{bad:?}");
        }
    }
}
