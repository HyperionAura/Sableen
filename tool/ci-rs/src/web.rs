use crate::{
    assets::{files, relative_name},
    digest,
};
use anyhow::{Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use std::{
    fs::{self, File},
    io::Write,
    path::Path,
};

const MARKER: &str = r#"<meta name="sableen-offline-worker" content="sableen-offline.js">"#;

fn write(root: &Path, name: &str, contents: &str) -> Result<()> {
    let mut temp = tempfile::NamedTempFile::new_in(root)?;
    temp.write_all(contents.as_bytes())?;
    temp.persist(root.join(name))?;
    Ok(())
}

pub fn stage(root: &Path) -> Result<()> {
    let mut metadata: serde_json::Map<String, serde_json::Value> =
        serde_json::from_reader(File::open(root.join("version.json"))?)?;
    let index = fs::read_to_string(root.join("index.html"))?;
    let html = if index.contains(MARKER) {
        index
    } else {
        ensure!(
            index.contains("</head>"),
            "Web entry point has no HTML head"
        );
        index.replacen("</head>", &format!("{MARKER}\n</head>"), 1)
    };
    let mut assets = Vec::new();
    for file in files(root)? {
        let relative = relative_name(root, &file)?;
        let name = relative.rsplit('/').next().unwrap_or_default();
        if name.starts_with('.') || name.ends_with(".symbols") || name.ends_with(".mp4") {
            continue;
        }
        let included = match relative.split_once('/') {
            Some(("canvaskit", _)) => matches!(name, "canvaskit.js" | "canvaskit.wasm"),
            Some((folder, _)) => matches!(folder, "assets" | "icons" | "pkg"),
            None => matches!(
                name,
                "index.html"
                    | "flutter_bootstrap.js"
                    | "sableen-stream.js"
                    | "main.dart.js"
                    | "favicon.png"
                    | "manifest.json"
            ),
        };
        if included {
            let (hash, size) = if relative == "index.html" {
                (digest(html.as_bytes())?, html.len() as u64)
            } else {
                let input = File::open(file)?;
                let size = input.metadata()?.len();
                (digest(input)?, size)
            };
            assets.push((relative, format!("sha256-{}", STANDARD.encode(hash)), size));
        }
    }
    assets.sort_unstable();
    let worker = include_str!("../../offline_worker.js")
        .replace("__SABLEEN_ASSETS__", &serde_json::to_string(&assets)?);
    let version = hex::encode(digest(worker.as_bytes())?);
    let worker_file = format!("sableen-offline-{version}.js");
    let worker = worker.replace("__SABLEEN_VERSION__", &version);
    write(root, &worker_file, &worker)?;
    write(root, "sableen-offline.js", &worker)?;
    write(root, "index.html", &html)?;
    metadata.insert("offline_worker".into(), worker_file.into());
    write(root, "version.json", &serde_json::to_string(&metadata)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn staging_is_repeatable_and_hashes_the_final_entry_point() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path();
        fs::write(root.join("index.html"), "<head></head>")?;
        fs::write(root.join("version.json"), r#"{"app_name":"sableen"}"#)?;
        fs::create_dir(root.join("assets"))?;
        fs::write(root.join("assets/show.mp4"), "media")?;
        fs::write(root.join("assets/catalog.json"), "{}")?;
        stage(root)?;
        let first = fs::read_to_string(root.join("sableen-offline.js"))?;
        for name in ["index.html", "assets/catalog.json"] {
            let bytes = fs::read(root.join(name))?;
            let integrity = format!("sha256-{}", STANDARD.encode(digest(&*bytes)?));
            let entry = serde_json::to_string(&(name, integrity, bytes.len()))?;
            assert!(first.contains(&entry), "missing or incorrect entry: {name}");
        }
        assert!(!first.contains("assets/show.mp4"));
        let metadata = fs::read_to_string(root.join("version.json"))?;
        let version: serde_json::Value = serde_json::from_str(&metadata)?;
        assert_eq!(version["app_name"], "sableen");
        let worker_file = version["offline_worker"].as_str().unwrap();
        assert_eq!(fs::read_to_string(root.join(worker_file))?, first);
        stage(root)?;
        assert_eq!(fs::read_to_string(root.join("sableen-offline.js"))?, first);
        assert_eq!(fs::read_to_string(root.join("version.json"))?, metadata);
        fs::write(root.join("assets/catalog.json"), r#"{"updated":true}"#)?;
        stage(root)?;
        let next: serde_json::Value =
            serde_json::from_reader(File::open(root.join("version.json"))?)?;
        assert_ne!(next["offline_worker"], version["offline_worker"]);
        Ok(())
    }
}
