use courierust::courierust_body::Body;
use courierust::courierust_bytes::Bytes;
use courierust::courierust_http::{method::Method, request::Request, response::Response};
use courierust::courierust_server::Server;
use percent_encoding::percent_decode_str;
use rust_lib_sableen::api::discovery::{
    fetch_public_cast, fetch_public_charts, fetch_public_search,
};
use rust_lib_sableen::media_range::{byte_range, chunk_lengths};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::num::NonZeroUsize;
use std::path::{Component, Path, PathBuf};

const MEDIA_PREFIX: &str = "/authorized-media";
const CHUNK_SIZE: NonZeroUsize = NonZeroUsize::new(64 * 1024).unwrap();
static HEAD_BYTES: [u8; CHUNK_SIZE.get()] = [0; CHUNK_SIZE.get()];

fn response(status: u16) -> Response<Body> {
    Response::with_status(status.into())
}

fn public_json(result: Result<String, String>) -> Response<Body> {
    let Ok(json) = result else {
        return response(503);
    };
    let mut reply = response(200);
    reply
        .headers
        .insert("content-type".into(), "application/json".into());
    reply
        .headers
        .insert("cache-control".into(), "no-store".into());
    // Courierust emits the representation length and suppresses the body on HEAD.
    reply.body = json.into();
    reply
}

fn resolve_file(root: &Path, raw: &str) -> Option<PathBuf> {
    let decoded = percent_decode_str(raw).decode_utf8().ok()?;
    if decoded.contains(['\\', ':', '\0']) {
        return None;
    }
    let relative = Path::new(decoded.trim_start_matches('/'));
    if !relative
        .components()
        .all(|part| matches!(part, Component::Normal(_)))
    {
        return None;
    }
    let candidate = root.join(relative);
    let candidate = if candidate.is_dir() {
        candidate.join("index.html")
    } else {
        candidate
    };
    let actual = candidate.canonicalize().ok()?;
    (actual.starts_with(root) && actual.is_file()).then_some(actual)
}

fn file_response(root: &Path, path: &str, req: &Request<Body>) -> Response<Body> {
    let Some(path) = resolve_file(root, path) else {
        return response(404);
    };
    let Ok(mut file) = File::open(&path) else {
        return response(404);
    };
    let Ok(metadata) = file.metadata() else {
        return response(500);
    };
    let size = metadata.len();
    let mut reply = response(200);
    reply.headers.insert("accept-ranges".into(), "bytes".into());
    let mime = mime_guess::from_path(&path).first_or_octet_stream();
    if matches!(mime.type_().as_str(), "video" | "audio") {
        reply
            .headers
            .insert("cache-control".into(), "no-store".into());
    }
    reply
        .headers
        .insert("content-type".into(), mime.essence_str().into());
    let (offset, length) = match req
        .headers
        .get("range")
        .filter(|_| req.headers.get("if-range").is_none())
    {
        Some(range) => {
            let parsed = range
                .to_str()
                .ok()
                .and_then(|range| byte_range(range, size));
            let Some((start, end)) = parsed else {
                reply.status = 416.into();
                reply
                    .headers
                    .insert("content-range".into(), format!("bytes */{size}").into());
                return reply;
            };
            reply.status = 206.into();
            reply.headers.insert(
                "content-range".into(),
                format!("bytes {start}-{end}/{size}").into(),
            );
            (start, end - start + 1)
        }
        None => (0, size),
    };
    let head = req.method == Method::HEAD;
    if !head && offset != 0 && file.seek(SeekFrom::Start(offset)).is_err() {
        return response(500);
    }
    if length <= CHUNK_SIZE.get() as u64 {
        // The transport derives Content-Length from Bytes and skips its body
        // on HEAD. A static slice supplies that length without a read or heap buffer.
        if head {
            reply.body = Bytes::from_static(&HEAD_BYTES[..length as usize]).into();
            return reply;
        }
        let mut data = vec![0; length as usize];
        if file.read_exact(&mut data).is_err() {
            return response(500);
        }
        reply.body = data.into();
        return reply;
    }
    let (sender, receiver) = std::sync::mpsc::sync_channel(2);
    if !head {
        let task = std::thread::Builder::new().spawn(move || {
            for count in chunk_lengths(length, CHUNK_SIZE) {
                let mut chunk = vec![0; count];
                let result = file.read_exact(&mut chunk).map(|()| chunk.into());
                let failed = result.is_err();
                if sender.send(result.map_err(Into::into)).is_err() || failed {
                    break;
                }
            }
        });
        if task.is_err() {
            return response(503);
        }
    }
    reply.body = Body::Channel(receiver);
    reply
}

fn app(directory: PathBuf, media: Option<PathBuf>) -> impl Fn(Request<Body>) -> Response<Body> {
    move |req| {
        let path = req.uri.path();
        let mut reply = if req.method != Method::GET && req.method != Method::HEAD {
            let mut reply = response(405);
            reply.headers.insert("allow".into(), "GET, HEAD".into());
            reply
        } else if path == "/api/discovery" {
            public_json(fetch_public_charts())
        } else if path == "/api/search" {
            let mut query = String::new();
            let mut page = 1;
            for (key, value) in
                url::form_urlencoded::parse(req.uri.query().unwrap_or_default().as_bytes())
            {
                match key.as_ref() {
                    "query" => query = value.into_owned(),
                    "page" => page = value.parse().unwrap_or(1),
                    _ => {}
                }
            }
            public_json(fetch_public_search(query, page))
        } else if let Some(id) = path
            .strip_prefix("/api/series/")
            .and_then(|rest| rest.strip_suffix("/cast"))
        {
            public_json(fetch_public_cast(id.into()))
        } else if let Some(path) = path
            .strip_prefix(MEDIA_PREFIX)
            .filter(|suffix| suffix.is_empty() || suffix.starts_with('/'))
        {
            media
                .as_deref()
                .map_or_else(|| response(404), |root| file_response(root, path, &req))
        } else {
            file_response(&directory, path, &req)
        };
        reply
            .headers
            .insert("cross-origin-opener-policy".into(), "same-origin".into());
        reply.headers.insert(
            "cross-origin-embedder-policy".into(),
            "credentialless".into(),
        );
        reply
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let directory = std::env::args_os()
        .nth(1)
        .map(PathBuf::from)
        .unwrap_or_else(|| "build/web".into());
    if !directory.join("index.html").is_file() {
        return Err("pass the directory containing the compiled Flutter Web index.html".into());
    }
    let media = std::env::var_os("SABLEEN_MEDIA_DIR").map(PathBuf::from);
    if media.as_ref().is_some_and(|path| !path.is_dir()) {
        return Err(
            "SABLEEN_MEDIA_DIR must name a directory of media cleared for distribution".into(),
        );
    }
    let media = media.map(std::fs::canonicalize).transpose()?;
    let address = std::env::var("SABLEEN_LISTEN").unwrap_or_else(|_| "127.0.0.1:8080".into());
    let server = Server::bind(address)?;
    eprintln!("Sableen listening on http://{}", server.local_addr()?);
    server.serve(app(directory.canonicalize()?, media))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use courierust::courierust_client::Client;

    #[test]
    fn clear_media_supports_exact_seek_ranges() {
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root =
            std::env::temp_dir().join(format!("sableen-media-{}-{unique}", std::process::id()));
        let directory = root.join("web");
        let media = root.join("media");
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::create_dir(&media).unwrap();
        let bytes: Vec<u8> = (0..=255).cycle().take(150_000).collect();
        std::fs::write(media.join("sample.mp4"), &bytes).unwrap();
        let server = Server::bind("127.0.0.1:0").unwrap();
        let url = format!(
            "http://{}/authorized-media/sample.mp4",
            server.local_addr().unwrap()
        );
        let server = server
            .serve_background(app(
                directory.canonicalize().unwrap(),
                Some(media.canonicalize().unwrap()),
            ))
            .unwrap();
        let client = Client::new();
        for (header, start, end) in [
            ("bytes=4-70000", 4, 70000),
            ("bytes=80000-", 80000, 149999),
            ("bytes=-16", 149984, 149999),
        ] {
            let result = client
                .request(&url, Method::GET)
                .header("range", header)
                .send()
                .unwrap();
            assert_eq!(result.status.as_u16(), 206);
            assert_eq!(
                result
                    .headers
                    .get("cache-control")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                "no-store"
            );
            assert_eq!(
                result
                    .headers
                    .get("content-range")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                format!("bytes {start}-{end}/150000")
            );
            assert_eq!(
                result
                    .headers
                    .get("content-type")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                "video/mp4"
            );
            assert_eq!(
                result
                    .headers
                    .get("accept-ranges")
                    .unwrap()
                    .to_str()
                    .unwrap(),
                "bytes"
            );
            assert_eq!(
                result.body.collect().unwrap().as_slice(),
                &bytes[start..=end]
            );
        }
        let result = client
            .request(&url, Method::GET)
            .header("range", "bytes=222222-")
            .send()
            .unwrap();
        assert_eq!(result.status.as_u16(), 416);
        assert_eq!(
            result
                .headers
                .get("content-range")
                .unwrap()
                .to_str()
                .unwrap(),
            "bytes */150000"
        );
        let result = client.head(&url).unwrap();
        assert_eq!(result.status.as_u16(), 200);
        assert!(result.body.collect().unwrap().is_empty());
        let result = client
            .request(&url, Method::HEAD)
            .header("range", "bytes=-16")
            .send()
            .unwrap();
        assert_eq!(result.status.as_u16(), 206);
        assert_eq!(
            result
                .headers
                .get("content-length")
                .unwrap()
                .to_str()
                .unwrap(),
            "16"
        );
        assert!(result.body.collect().unwrap().is_empty());
        drop(client);
        drop(server);
        std::fs::remove_dir_all(root).unwrap();
    }
}
