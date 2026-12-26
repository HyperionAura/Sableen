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

pub fn checked_version() -> Result<String> {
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

    let full = declared("pubspec.yaml", r"(?m)^version:[ \t]*([^\r\n]*)\r?$")?;
    let (version, components) = flutter_version(&full)?;
    let manifest = "ohos/AppScope/app.json5";
    let harmony = crate::assets::read_json(manifest)?;
    let code = components
        .into_iter()
        .fold(0u32, |code, component| code * 100 + u32::from(component));
    ensure!(
        harmony["app"]["versionName"] == version && harmony["app"]["versionCode"] == code,
        "{manifest} must declare versionName {version} and versionCode {code}"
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
                == Some(version),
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
    Ok(full)
}

pub fn version() -> Result<()> {
    output("version", &checked_version()?)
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

#[cfg(test)]
mod tests {
    use super::*;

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
