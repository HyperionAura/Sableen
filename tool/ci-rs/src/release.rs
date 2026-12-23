use crate::{file_digest, metadata::valid_version};
use anyhow::{Context, Result, ensure};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    env, fs,
    path::Path,
    process::Command,
};

const PACKAGES: [&str; 5] = [
    "Sableen-android-universal.apk",
    "Sableen-macos-universal.zip",
    "Sableen-ubuntu24-amd64.deb",
    "Sableen-web.zip",
    "Sableen-windows-x64-setup.exe",
];
const CHECKSUMS: &str = "SHA256SUMS";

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

pub fn verify(incoming: &Path, output: &Path) -> Result<()> {
    require_names(incoming, PACKAGES.map(|name| format!("tested-{name}")))?;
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
    for name in PACKAGES {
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

fn pages(endpoint: &str) -> Result<Vec<Value>> {
    let pages: Vec<Vec<Value>> =
        serde_json::from_str(&gh(&["api", "--paginate", "--slurp", endpoint])?)?;
    Ok(pages.into_iter().flatten().collect())
}

pub fn publish() -> Result<()> {
    let repo = env::var("GITHUB_REPOSITORY")?;
    let sha = env::var("GITHUB_SHA")?;
    let version = env::var("APP_VERSION")?;
    ensure!(valid_version(&version), "Invalid app version");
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
    let existing = pages(&release_list)?
        .into_iter()
        .find(|r| r["tag_name"] == tag);
    if let Some(release) = &existing
        && release["draft"] == false
    {
        println!("{tag} is already published. Increment the app version for another release.");
        return Ok(());
    }
    check_main()?;

    let dist = Path::new("dist");
    let names = PACKAGES.into_iter().chain([CHECKSUMS]);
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

    let release = match existing {
        Some(release) => release,
        None => {
            let refs: Vec<Value> = serde_json::from_str(&gh(&[
                "api",
                &format!("{api}/git/matching-refs/tags/{tag}"),
            ])?)?;
            ensure!(
                !refs
                    .iter()
                    .any(|reference| reference["ref"] == format!("refs/tags/{tag}")),
                "Release tag already exists without a release"
            );
            let run_id = env::var("GITHUB_RUN_ID")?;
            let notes = format!(
                "由 [GitHub Actions](https://github.com/{repo}/actions/runs/{run_id}) 编译并测试。提交 `{sha}`。\n\nAndroid 使用通用 APK，Windows x64 使用安装程序，Ubuntu 24.04 x64 使用 DEB。macOS 使用已公证的通用应用 ZIP。Web ZIP 可自行部署。各附件的 SHA-256 见 `SHA256SUMS`。\n\n验证构建来源可运行 `gh attestation verify <file> --repo {repo}`。"
            );
            serde_json::from_str(&gh(&[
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
            ])?)?
        }
    };
    ensure!(
        release["draft"] == true
            && release["target_commitish"] == sha
            && release["author"]["login"] == "github-actions[bot]",
        "Release draft belongs to a different build"
    );
    let id = release["id"].as_u64().context("Missing draft ID")?;
    let endpoint = format!("{api}/releases/{id}");
    let assets = || -> Result<BTreeMap<String, String>> {
        let mut assets = BTreeMap::new();
        for asset in pages(&format!("{endpoint}/assets?per_page=100"))? {
            let name = asset["name"]
                .as_str()
                .context("Missing GitHub asset name")?;
            let digest = asset["digest"].as_str().unwrap_or_default();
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
            "make_latest=true",
            "--jq",
            ".html_url"
        ])?
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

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
        verify(&incoming, &verified)?;
        for name in PACKAGES {
            assert_eq!(fs::read_to_string(verified.join(name))?, name);
        }
        assert_eq!(
            fs::read_to_string(verified.join(CHECKSUMS))?
                .lines()
                .count(),
            PACKAGES.len()
        );
        let name = PACKAGES[0];
        let artifact = incoming.join(format!("tested-{name}"));
        fs::write(artifact.join(name), "tampered")?;
        let failed = folder.path().join("failed");
        assert!(
            verify(&incoming, &failed)
                .unwrap_err()
                .to_string()
                .contains("Checksum mismatch")
        );
        assert!(!failed.exists());
        fs::rename(artifact, folder.path().join("missing"))?;
        assert!(verify(&incoming, &failed).is_err());
        Ok(())
    }
}
