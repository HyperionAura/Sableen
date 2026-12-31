use crate::{
    document::{field, unsigned},
    file_digest,
    metadata::{checked_version, flutter_version},
};
use anyhow::{Context, Error, Result, ensure};
use nextjson::{NsonDeserialize, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs,
    path::Path,
    process::Command,
};

const MACOS: &str = "Sableen-macos-universal.zip";
const PACKAGES: [&str; 5] = [
    "Sableen-android-universal.apk",
    MACOS,
    "Sableen-ubuntu24-amd64.deb",
    "Sableen-web.zip",
    "Sableen-windows-x64-setup.exe",
];
const CHECKSUMS: &str = "SHA256SUMS";

pub fn include_macos() -> Result<bool> {
    match env::var("SABLEEN_RELEASE_MACOS") {
        Ok(value) => value
            .parse()
            .context("Expected SABLEEN_RELEASE_MACOS=true or false"),
        Err(env::VarError::NotPresent) => Ok(false),
        Err(error) => Err(error.into()),
    }
}

fn packages(macos: bool) -> impl Iterator<Item = &'static str> + Clone {
    PACKAGES
        .into_iter()
        .filter(move |&name| macos || name != MACOS)
}

fn require_names(folder: &Path, expected: impl IntoIterator<Item = String>) -> Result<()> {
    ensure!(
        fs::symlink_metadata(folder)?.is_dir(),
        "Invalid directory {}",
        folder.display()
    );
    let names: BTreeSet<_> = fs::read_dir(folder)?
        .map(|entry| {
            entry?
                .file_name()
                .into_string()
                .map_err(|_| std::io::Error::other("Non-UTF-8 artifact name"))
        })
        .collect::<std::io::Result<_>>()?;
    ensure!(
        names == expected.into_iter().collect(),
        "Unexpected artifact inventory in {}",
        folder.display()
    );
    Ok(())
}

pub fn verify(incoming: &Path, output: &Path, macos: bool) -> Result<()> {
    require_names(
        incoming,
        packages(macos).map(|name| format!("tested-{name}")),
    )?;
    ensure!(
        !output.try_exists()?,
        "Output directory already exists: {}",
        output.display()
    );
    let parent = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let staging = tempfile::tempdir_in(parent)?;
    let mut sums = String::new();
    for name in packages(macos) {
        let folder = incoming.join(format!("tested-{name}"));
        let check_name = format!("{name}.sha256");
        require_names(&folder, [name.into(), check_name.clone()])?;
        let package = folder.join(name);
        let check = folder.join(check_name);
        let metadata = fs::symlink_metadata(&package)?;
        let check_meta = fs::symlink_metadata(&check)?;
        ensure!(
            metadata.is_file() && (1..(2 << 30)).contains(&metadata.len()),
            "Invalid GitHub Release asset size or file: {name}"
        );
        ensure!(
            check_meta.is_file() && check_meta.len() <= 256,
            "Invalid checksum file for {name}"
        );
        let copy = staging.path().join(name);
        fs::copy(package, &copy)?;
        let hash = file_digest(&copy)?;
        let expected = format!("{hash}  {name}\n");
        let checksum = fs::read_to_string(check)?.replace("\r\n", "\n");
        ensure!(
            checksum == expected || checksum == format!("{hash} *{name}\n"),
            "Checksum mismatch for {name}"
        );
        sums.push_str(&expected);
    }
    fs::write(staging.path().join(CHECKSUMS), sums)?;
    fs::rename(staging.path(), output)?;
    Ok(())
}

fn gh(arguments: &[&str]) -> Result<String> {
    let output = Command::new("gh")
        .args(arguments)
        .output()
        .context("Run GitHub CLI")?;
    ensure!(
        output.status.success(),
        "gh {} failed: {}",
        arguments[0],
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(String::from_utf8(output.stdout)?.trim().to_owned())
}

fn gh_json<T: for<'de> NsonDeserialize<'de>>(arguments: &[&str]) -> Result<T> {
    nextjson::from_str(&gh(arguments)?)
        .map_err(Error::msg)
        .context("Parse GitHub CLI JSON response")
}

fn pages(endpoint: &str) -> Result<Vec<Value>> {
    let pages: Vec<Vec<Value>> = gh_json(&["api", "--paginate", "--slurp", endpoint])?;
    Ok(pages.into_iter().flatten().collect())
}

fn verify_tag(api: &str, tag: &str, sha: &str) -> Result<()> {
    // matching-refs also returns +10 when looking up +1. Only the exact ref
    // can conflict. Resolve annotated tags to the commit they point to.
    let reference = format!("refs/tags/{tag}");
    let refs: Vec<Value> = gh_json(&["api", &format!("{api}/git/matching-refs/tags/{tag}")])?;
    if let Some(found) = refs
        .iter()
        .find(|r| field(r, "ref").as_str() == Some(reference.as_str()))
    {
        let object = field(found, "object");
        let commit = if field(object, "type").as_str() == Some("commit") {
            field(object, "sha")
                .as_str()
                .context("Missing tag commit")?
                .to_owned()
        } else {
            gh(&["api", &format!("{api}/commits/{reference}"), "--jq", ".sha"])?
        };
        ensure!(
            commit == sha,
            "{tag} points to another commit. Increment the Flutter build number in pubspec.yaml."
        );
    }
    Ok(())
}

fn validate_draft(release: &Value, tag: &str, sha: &str) -> Result<u64> {
    ensure!(
        field(release, "tag_name").as_str() == Some(tag)
            && field(release, "draft").as_bool() == Some(true)
            && field(release, "target_commitish").as_str() == Some(sha)
            && release.pointer("/author/login").and_then(Value::as_str)
                == Some("github-actions[bot]"),
        "Release draft for {tag} belongs to a different build or author"
    );
    unsigned(field(release, "id")).context("Missing draft ID")
}

fn release_plan<'a>(releases: &'a [Value], tag: &str) -> Result<(Option<&'a Value>, bool)> {
    let current = flutter_version(tag.strip_prefix('v').context("Invalid release tag")?)?.1;
    let mut matching = releases
        .iter()
        .filter(|r| field(r, "tag_name").as_str() == Some(tag));
    let existing = matching.next();
    ensure!(
        matching.next().is_none(),
        "Multiple releases or drafts for {tag}"
    );
    let latest = !releases.iter().any(|r| {
        field(r, "draft").as_bool() == Some(false)
            && field(r, "prerelease").as_bool() == Some(false)
            && field(r, "tag_name")
                .as_str()
                .and_then(|s| s.strip_prefix('v'))
                .and_then(|s| flutter_version(s).ok())
                .is_some_and(|(_, version)| version > current)
    });
    Ok((existing, latest))
}

pub fn publish() -> Result<()> {
    let repo = env::var("GITHUB_REPOSITORY")?;
    let sha = env::var("GITHUB_SHA")?;
    let version = env::var("APP_VERSION")?;
    ensure!(
        version == checked_version()?,
        "APP_VERSION differs from pubspec.yaml"
    );
    ensure!(
        env::var("GITHUB_REF")? == "refs/heads/main",
        "Only main can publish"
    );
    let macos = include_macos()?;
    ensure!(
        sha.len() == 40 && sha.bytes().all(|b| b.is_ascii_hexdigit()),
        "Invalid release commit"
    );
    let tag = format!("v{version}");
    let api = format!("repos/{repo}");
    let release_list = format!("{api}/releases?per_page=100");
    let check_main = || -> Result<()> {
        ensure!(
            gh(&[
                "api",
                &format!("{api}/git/ref/heads/main"),
                "--jq",
                ".object.sha"
            ])? == sha,
            "main advanced during this build"
        );
        Ok(())
    };
    let releases = pages(&release_list)?;
    let (existing, latest) = release_plan(&releases, &tag)?;
    if let Some(release) = existing
        && field(release, "draft").as_bool() == Some(false)
    {
        println!(
            "::notice::{tag} is already published and will stay unchanged. Increment the Flutter build number in pubspec.yaml for another release."
        );
        return Ok(());
    }
    check_main()?;
    verify_tag(&api, &tag, &sha)?;

    let dist = Path::new("dist");
    let names = packages(macos).chain([CHECKSUMS]);
    require_names(dist, names.clone().map(str::to_owned))?;
    let mut local = BTreeMap::new();
    let mut sums = String::new();
    for name in names {
        let path = dist.join(name);
        ensure!(
            fs::symlink_metadata(&path)?.is_file(),
            "Invalid distribution asset {name}"
        );
        let hash = file_digest(&path)?;
        if name != CHECKSUMS {
            sums.push_str(&format!("{hash}  {name}\n"));
        }
        local.insert(name.to_owned(), format!("sha256:{hash}"));
    }
    ensure!(
        fs::read(dist.join(CHECKSUMS))? == sums.as_bytes(),
        "Distribution has changed since verification"
    );

    let run_id = env::var("GITHUB_RUN_ID")?;
    let apple = if macos {
        "macOS 使用已公证的通用应用 ZIP。"
    } else {
        ""
    };
    let notes = format!(
        "由 [GitHub Actions](https://github.com/{repo}/actions/runs/{run_id}) 编译并测试。提交 `{sha}`。\n\nAndroid 使用通用 APK，Windows x64 使用安装程序，Ubuntu 24.04 x64 使用 DEB。{apple}Web ZIP 可自行部署。各附件的 SHA-256 见 `SHA256SUMS`。\n\n验证构建来源可运行 `gh attestation verify <file> --repo {repo}`。"
    );
    let id = match existing {
        Some(release) => validate_draft(release, &tag, &sha)?,
        None => {
            let draft = gh_json(&[
                "api",
                "--method",
                "POST",
                &format!("{api}/releases"),
                "-f",
                &format!("tag_name={tag}"),
                "-f",
                &format!("target_commitish={sha}"),
                "-f",
                &format!("name=Sableen {tag}"),
                "-f",
                &format!("body={notes}"),
                "-F",
                "draft=true",
            ])?;
            validate_draft(&draft, &tag, &sha)?
        }
    };
    let endpoint = format!("{api}/releases/{id}");
    let assets = || -> Result<BTreeMap<String, String>> {
        let mut assets = BTreeMap::new();
        for asset in pages(&format!("{endpoint}/assets?per_page=100"))? {
            let name = field(&asset, "name")
                .as_str()
                .context("Missing GitHub asset name")?;
            let digest = field(&asset, "digest").as_str().unwrap_or_default();
            ensure!(
                assets.insert(name.to_owned(), digest.to_owned()).is_none(),
                "Duplicate uploaded asset {name}"
            );
        }
        Ok(assets)
    };
    let previous = assets()?;
    ensure!(
        previous.keys().all(|name| local.contains_key(name)),
        "Draft contains unexpected assets"
    );
    for (name, digest) in &local {
        if previous.get(name) != Some(digest) {
            gh(&[
                "release",
                "upload",
                &tag,
                &format!("dist/{name}"),
                "--repo",
                &repo,
                "--clobber",
            ])?;
        }
    }
    ensure!(
        assets()? == local,
        "GitHub draft asset hashes differ from the verified packages"
    );
    let draft = gh_json(&["api", &endpoint])?;
    ensure!(
        validate_draft(&draft, &tag, &sha)? == id,
        "Draft changed during upload"
    );
    verify_tag(&api, &tag, &sha)?;
    check_main()?;
    println!(
        "{}",
        gh(&[
            "api",
            "--method",
            "PATCH",
            &endpoint,
            "-F",
            "draft=false",
            "-f",
            &format!("make_latest={latest}"),
            "-f",
            &format!("body={notes}"),
            "--jq",
            ".html_url"
        ])?
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use nextjson::json;

    #[test]
    fn exact_packages_and_builder_digests_are_required() -> Result<()> {
        let folder = tempfile::tempdir()?;
        let incoming = folder.path().join("incoming");
        for name in PACKAGES {
            let artifact = incoming.join(format!("tested-{name}"));
            fs::create_dir_all(&artifact)?;
            fs::write(artifact.join(name), name)?;
            let hash = file_digest(&artifact.join(name))?;
            fs::write(
                artifact.join(format!("{name}.sha256")),
                format!("{hash} *{name}\r\n"),
            )?;
        }
        let verified = folder.path().join("verified");
        assert!(verify(&incoming, &verified, false).is_err());
        verify(&incoming, &verified, true)?;
        for name in PACKAGES {
            assert_eq!(fs::read_to_string(verified.join(name))?, name);
        }
        assert_eq!(
            fs::read_to_string(verified.join(CHECKSUMS))?
                .lines()
                .count(),
            PACKAGES.len()
        );
        fs::remove_dir_all(incoming.join(format!("tested-{MACOS}")))?;
        let standard = folder.path().join("standard");
        assert!(verify(&incoming, &standard, true).is_err());
        verify(&incoming, &standard, false)?;
        assert_eq!(
            fs::read_to_string(standard.join(CHECKSUMS))?
                .lines()
                .count(),
            4
        );
        assert!(!standard.join(MACOS).exists());
        let name = PACKAGES[0];
        let artifact = incoming.join(format!("tested-{name}"));
        fs::write(artifact.join(name), "tampered")?;
        let failed = folder.path().join("failed");
        assert!(
            verify(&incoming, &failed, false)
                .unwrap_err()
                .to_string()
                .contains("Checksum mismatch")
        );
        assert!(!failed.exists());
        fs::rename(artifact, folder.path().join("missing"))?;
        assert!(verify(&incoming, &failed, false).is_err());
        Ok(())
    }

    #[test]
    fn incremental_builds_are_distinct_and_replays_keep_their_release() -> Result<()> {
        let releases = ["v1.0.7", "v1.0.7+1"].map(|tag| {
            json!({
                "tag_name": tag, "draft": false, "prerelease": false
            })
        });
        assert_eq!(release_plan(&releases, "v1.0.7+2")?, (None, true));
        assert_eq!(release_plan(&releases, "v1.0.7+1")?.0, Some(&releases[1]));
        let newer = [json!({"tag_name":"v1.0.7+10", "draft":false, "prerelease":false})];
        assert_eq!(release_plan(&newer, "v1.0.7+1")?, (None, false));
        Ok(())
    }

    #[test]
    fn only_resume_an_unambiguous_actions_draft_for_this_build() -> Result<()> {
        let tag = "v1.0.7+2";
        let draft = json!({"tag_name": tag, "draft": true, "target_commitish":"abc",
            "author":{"login":"github-actions[bot]"}, "id": 42});
        assert_eq!(validate_draft(&draft, tag, "abc")?, 42);
        assert!(validate_draft(&draft, tag, "def").is_err());
        assert!(validate_draft(&draft, "v1.0.7+1", "abc").is_err());
        assert!(release_plan(&[draft.clone(), draft.clone()], tag).is_err());
        for (key, value) in [
            ("author", json!({"login": "maintainer"})),
            ("author", Value::Null),
            ("draft", false.into()),
            ("id", 42.5.into()),
        ] {
            let mut other = draft.clone();
            *other.get_mut(key).unwrap() = value;
            assert!(validate_draft(&other, tag, "abc").is_err(), "{other}");
        }
        Ok(())
    }
}
