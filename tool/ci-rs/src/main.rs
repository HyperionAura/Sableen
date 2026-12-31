mod android;
mod assets;
mod document;
mod ios;
mod metadata;
mod release;
mod web;

use anyhow::{Context, Result, bail};
use sha2::{Digest, Sha256};
use std::{fs::File, io::Read, path::Path};

fn digest(mut reader: impl Read) -> Result<[u8; 32]> {
    let mut hash = Sha256::new();
    let mut buffer = [0; 64 << 10];
    loop {
        let count = reader.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
    }
    Ok(hash.finalize().into())
}

fn file_digest(path: &Path) -> Result<String> {
    Ok(hex::encode(digest(
        File::open(path).with_context(|| format!("open {}", path.display()))?,
    )?))
}

fn main() -> Result<()> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [cmd] if cmd == "version" => metadata::version(),
        [cmd, revision] if cmd == "flutter-revision" => metadata::flutter_revision(revision),
        [cmd, plan] if cmd == "source-outputs" => metadata::source_outputs(Path::new(plan)),
        [cmd, target] if cmd == "verify-assets" => assets::verify(Path::new(target)),
        [cmd, root] if cmd == "stage-web" => web::stage(Path::new(root)),
        [cmd] if cmd == "verify-release" => release::verify(
            Path::new("incoming"),
            Path::new("dist"),
            release::include_macos()?,
        ),
        [cmd] if cmd == "publish-release" => release::publish(),
        [cmd] if cmd == "android-catalog" => android::catalog(),
        #[cfg(feature = "android-offline")]
        [cmd] if cmd == "android-offline" => android::offline(None),
        #[cfg(feature = "android-offline")]
        [cmd, channel] if cmd == "android-offline" => android::offline(Some(channel)),
        [cmd] if cmd == "ios-device" => ios::select_device(),
        [cmd] if cmd == "ios-test" => ios::run(),
        _ => bail!(
            "Expected version, flutter-revision REV, source-outputs FILE, verify-assets PATH, stage-web DIR, verify-release, publish-release, android-catalog, android-offline [hongguo|comic], ios-device or ios-test"
        ),
    }
}
