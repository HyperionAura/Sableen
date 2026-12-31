use crate::{
    digest,
    document::{field, read, unsigned},
    file_digest,
};
use anyhow::{Context, Result, ensure};
use nextjson::{Map, Value, formats::Json};
use regex_lite::Regex;
use std::{
    collections::{BTreeSet, HashMap, HashSet},
    fs::{self, File},
    path::Path,
};
use url::Url;
use zip::ZipArchive;

const MEDIA_DIRS: [&str; 4] = ["catalogs", "posters", "publishers", "renditions"];
const EDITIONS: &str = "assets/publishers/flickreels.json";
const SOURCES: &str = "assets/publishers/flickreels-sources.json";
const GUESTS: &str = "assets/publishers/hongguo-guests.json";
const RENDITIONS: &str = "assets/renditions/index.json";

pub fn valid_hash(hash: &str) -> bool {
    hash.len() == 64
        && hash
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn rows(value: &Value) -> Result<&[Value]> {
    value
        .as_array()
        .map(Vec::as_slice)
        .context("Expected an array")
}

pub fn text<'a>(value: &'a Value, key: &str) -> Result<&'a str> {
    field(value, key)
        .as_str()
        .with_context(|| format!("Expected a string in {key}"))
}

fn positives(value: &Value, key: &str) -> Result<u64> {
    unsigned(field(value, key))
        .filter(|&n| n > 0)
        .with_context(|| format!("Expected a positive integer in {key}"))
}

fn same_value(left: &Value, right: &Value) -> bool {
    match (left, right) {
        (Value::Object(left), Value::Object(right)) => {
            left.len() == right.len()
                && left.iter().all(|(key, value)| {
                    right.get(key).is_some_and(|other| same_value(value, other))
                })
        }
        (Value::Array(left), Value::Array(right)) => {
            left.len() == right.len() && left.iter().zip(right).all(|(a, b)| same_value(a, b))
        }
        _ => left == right,
    }
}

fn check_guests(originals: &HashMap<String, Value>) -> Result<()> {
    let guests = read(GUESTS, Json)?;
    let series = field(&guests, "series")
        .as_object()
        .context("Missing guest page index")?;
    ensure!(
        unsigned(field(&guests, "version")) == Some(1) && series.len() == originals.len(),
        "Guest pages differ from the catalog"
    );
    let player = Regex::new(
        r"^https://hongguoduanju\.com/player/([0-9]+)(?:/([0-9]+|v1_[A-Za-z0-9_-]{8,128}))?$",
    )?;
    for (id, drama) in originals {
        let published = rows(field(drama, "published_ids"))?;
        let pages = series
            .get(id)
            .and_then(Value::as_object)
            .context("Series missing from guest page index")?;
        let mut seen = HashSet::new();
        for (episode, address) in pages.iter() {
            let address = address.as_str().context("Invalid guest URL")?;
            let route = player
                .captures(address)
                .context("Invalid guest player route")?;
            ensure!(
                seen.insert(address)
                    && published
                        .iter()
                        .any(|value| value.as_str() == Some(episode))
                    && route[1] == *id
                    && (route.get(2).is_some()
                        || published.first().and_then(Value::as_str) == Some(episode)),
                "Incorrect guest page for {id}/{episode}"
            );
        }
    }
    Ok(())
}

fn check_editions(originals: &HashMap<String, Value>) -> Result<()> {
    let sources = read(SOURCES, Json)?;
    let catalog = read(EDITIONS, Json)?;
    let editions = rows(field(&catalog, "dramas"))?;
    let sources = rows(&sources)?;
    ensure!(
        unsigned(field(&catalog, "version")) == Some(1) && editions.len() == sources.len(),
        "Publisher sources and editions differ"
    );
    let id_pattern = Regex::new(r"^[a-z0-9-]{1,64}$")?;
    let page_pattern =
        Regex::new(r"^https://www\.flickreels\.net/(?:tc/)?playlist/[^/?#]+/[0-9]+/episode-$")?;
    let mut seen = HashSet::new();
    let mut hashes = HashSet::new();
    for (source, drama) in sources.iter().zip(editions) {
        let original_id = text(source, "catalogId")?;
        let original = originals
            .get(original_id)
            .context("Publisher source has no original title")?;
        let edition = text(source, "editionId")?;
        let count = positives(source, "episodeCount")?;
        let through = positives(source, "through")?;
        let page = text(source, "pageBase")?;
        let episode_name = text(source, "episodeName")?;
        let is_original = original_id == edition;
        ensure!(
            id_pattern.is_match(edition)
                && seen.insert(edition)
                && (is_original || !originals.contains_key(edition))
                && through <= count
                && count <= 2000
                && page_pattern.is_match(page)
                && !page.contains('\\')
                && episode_name.matches("{n}").count() == 1
                && !episode_name.replace("{n}", "").contains(['{', '}']),
            "Invalid publisher source {edition}"
        );
        let ids = if is_original {
            let ids = rows(field(original, "published_ids"))?;
            ensure!(
                ids.len() as u64 == count,
                "Original episode count differs for {edition}"
            );
            ids.to_vec()
        } else {
            (1..=count)
                .map(|n| Value::from(format!("{edition}-{n}")))
                .collect()
        };
        let mut expected: Map = [
            ("id", edition.into()),
            ("title", field(original, "title").clone()),
            ("tags", field(original, "tags").clone()),
        ]
        .into_iter()
        .collect();
        if !is_original {
            expected.insert("episode_count".into(), count.into());
            expected.insert("published_ids".into(), ids.clone().into());
            let group = field(original, "series_group");
            if !group.is_null() {
                expected.insert("series_group".into(), group.clone());
                expected.insert(
                    "season_number".into(),
                    field(original, "season_number").clone(),
                );
            }
        }
        let episodes = rows(field(drama, "episodes"))?;
        ensure!(
            episodes.len() as u64 == through
                && drama.as_object().is_some_and(|object| {
                    object.len() == expected.len() + 1
                        && expected.iter().all(|(key, value)| {
                            object
                                .get(key)
                                .is_some_and(|actual| same_value(actual, value))
                        })
                }),
            "Publisher coverage differs for {edition}"
        );
        for (index, (episode, id)) in episodes.iter().zip(&ids).enumerate() {
            let number = index + 1;
            let url = Url::parse(&format!("{page}{number}"))?;
            let hash = text(episode, "sha256")?;
            ensure!(
                episode.as_object().is_some_and(|entry| entry.len() == 7)
                    && same_value(field(episode, "id"), id)
                    && field(episode, "title").as_str() == Some(format!("第{number}集").as_str())
                    && field(episode, "url").as_str() == Some(url.as_str())
                    && positives(episode, "bytes")?.is_multiple_of(188)
                    && positives(episode, "durationMs")?.abs_diff(positives(episode, "listedMs")?)
                        <= 1000
                    && valid_hash(hash)
                    && hashes.insert(hash),
                "Invalid publisher episode {edition}/{number}"
            );
        }
    }
    Ok(())
}

fn inventory() -> Result<BTreeSet<String>> {
    const SYNOPSES: &str = "assets/publishers/hongguo-synopses.json";
    let mut expected = [EDITIONS, SOURCES, GUESTS, RENDITIONS, SYNOPSES]
        .map(str::to_owned)
        .into_iter()
        .collect::<BTreeSet<_>>();
    let mut originals = HashMap::new();
    let mut hashes = HashSet::new();
    let poster_key = Regex::new(r"^[0-9]+$")?;
    for category in ["hongguo", "comic"] {
        let path = format!("assets/catalogs/{category}.json");
        let data = read(&path, Json)?;
        expected.insert(path);
        for drama in rows(field(&data, "dramas"))? {
            let id = text(drama, "id")?;
            ensure!(
                originals.insert(id.to_owned(), drama.clone()).is_none(),
                "Duplicate title {id}"
            );
            let episodes = rows(field(drama, "episodes"))?;
            let first = field(drama, "published_ids")
                .as_array()
                .and_then(|ids| ids.first())
                .and_then(Value::as_str)
                .or_else(|| episodes.first().and_then(|ep| field(ep, "id").as_str()))
                .filter(|value| poster_key.is_match(value))
                .context("Missing or invalid poster key")?;
            expected.insert(format!("assets/posters/{category}-{first}.webp"));
            for episode in episodes {
                for file in std::iter::once(episode)
                    .chain(field(episode, "encodings").as_array().into_iter().flatten())
                {
                    hashes.insert(text(file, "sha256")?.to_owned());
                }
            }
        }
    }
    let synopsis_file = read(SYNOPSES, Json)?;
    ensure!(
        unsigned(field(&synopsis_file, "version")) == Some(1),
        "Invalid synopsis version"
    );
    let synopses = field(&synopsis_file, "synopses")
        .as_object()
        .context("Invalid synopsis index")?;
    ensure!(!synopses.is_empty(), "Missing catalog synopses");
    for (id, value) in synopses.iter() {
        ensure!(
            originals.contains_key(id)
                && value
                    .as_str()
                    .is_some_and(|text| { !text.trim().is_empty() && text.len() <= 2400 }),
            "Invalid synopsis for {id}"
        );
    }
    check_editions(&originals)?;
    check_guests(&originals)?;
    let renditions: Value = read(RENDITIONS, Json)?;
    for (source_hash, rendition) in renditions
        .as_object()
        .context("Invalid rendition index")?
        .iter()
    {
        let hash = text(rendition, "sha256")?;
        ensure!(
            hashes.contains(source_hash) && valid_hash(hash),
            "Unmatched rendition {source_hash}"
        );
        let name = format!("assets/renditions/{hash}.mp4");
        let path = Path::new(&name);
        ensure!(
            path.metadata()?.len() == positives(rendition, "bytes")? && file_digest(path)? == hash,
            "Invalid rendition {name}"
        );
        expected.insert(name);
    }
    Ok(expected)
}

pub fn files(dir: &Path) -> Result<Vec<std::path::PathBuf>> {
    let mut files = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        ensure!(
            !kind.is_symlink(),
            "Unexpected symlink in package: {}",
            entry.path().display()
        );
        if kind.is_dir() {
            files.extend(self::files(&entry.path())?);
        } else if kind.is_file() {
            files.push(entry.path());
        }
    }
    Ok(files)
}

pub fn relative_name(root: &Path, path: &Path) -> Result<String> {
    Ok(path
        .strip_prefix(root)?
        .iter()
        .map(|part| part.to_str().context("Non-UTF-8 asset name"))
        .collect::<Result<Vec<_>>>()?
        .join("/"))
}

fn folder_inventory(target: &Path) -> Result<BTreeSet<String>> {
    let mut names = BTreeSet::new();
    for category in MEDIA_DIRS {
        for file in files(&target.join("assets").join(category))? {
            names.insert(relative_name(target, &file)?);
        }
    }
    Ok(names)
}

pub fn verify(target: &Path) -> Result<()> {
    let expected = inventory()?;
    ensure!(
        folder_inventory(Path::new("."))? == expected,
        "Source catalog and media assets differ"
    );
    if target
        .extension()
        .is_some_and(|extension| extension == "apk")
    {
        let mut apk = ZipArchive::new(File::open(target)?)?;
        let prefix = "assets/flutter_assets/";
        let mut actual = BTreeSet::new();
        for index in 0..apk.len() {
            let entry = apk.by_index_raw(index)?;
            let entry_name = entry.name()?;
            if let Some(name) = entry_name.strip_prefix(prefix)
                && !entry.is_dir()
                && MEDIA_DIRS
                    .iter()
                    .any(|dir| name.starts_with(&format!("assets/{dir}/")))
            {
                ensure!(actual.insert(name.to_owned()), "Duplicate APK asset {name}");
            }
        }
        ensure!(
            actual == expected,
            "APK contains stale or missing catalog assets"
        );
        for name in &expected {
            let asset = apk.by_name(&format!("{prefix}{name}"))?;
            let reference = File::open(name)?;
            ensure!(
                asset.size() == reference.metadata()?.len() && digest(asset)? == digest(reference)?,
                "APK asset differs: {name}"
            );
        }
        for abi in ["arm64-v8a", "armeabi-v7a", "x86_64"] {
            for library in [
                "libapp.so",
                "libflutter.so",
                "librust_lib_sableen.so",
                "libmpv.so",
            ] {
                let name = format!("lib/{abi}/{library}");
                ensure!(
                    apk.by_name(&name)
                        .with_context(|| format!("Missing APK library {name}"))?
                        .size()
                        > 0,
                    "Empty APK library {name}"
                );
            }
        }
    } else {
        ensure!(
            folder_inventory(target)? == expected,
            "Package contains stale or missing catalog assets"
        );
        for name in &expected {
            ensure!(
                file_digest(&target.join(name))? == file_digest(Path::new(name))?,
                "Package asset differs: {name}"
            );
        }
    }
    println!(
        "Verified {} bundled files in {}",
        expected.len(),
        target.display()
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use nextjson::json;

    #[test]
    fn edition_values_compare_object_keys_independently_of_order() {
        let original = json!({"tags": [{"label": "Drama", "weight": 1}, "new"]});
        let reordered = json!({"tags": [{"weight": 1, "label": "Drama"}, "new"]});
        let changed = json!({"tags": ["new", {"weight": 1, "label": "Drama"}]});
        assert!(same_value(&original, &reordered));
        assert!(!same_value(&original, &changed));
    }
}
