use crate::api::library::valid_address;
use crate::http::{RangeRequest, can_try_mirror, request_range, routed_clients};
use courierust::courierust_bytes::Bytes;
use courierust::courierust_client::Client;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::Mutex;

pub(super) const BLOCK: usize = 256 * 1024;

struct CachedBlock {
    start: usize,
    data: Bytes,
}

struct Prefix {
    file: File,
    len: usize,
}

pub(crate) struct Remote {
    client: Client,
    url: String,
    etag: Option<String>,
    blocks: [Mutex<Option<CachedBlock>>; 4],
    prefix: Mutex<Option<Prefix>>,
}

pub(crate) enum Source {
    File(Mutex<File>),
    Https(Box<Remote>),
}

impl Source {
    pub fn open(source: String, size: usize, route: &str) -> io::Result<Self> {
        if Path::new(&source).is_absolute() {
            let file = File::open(source)?;
            if file.metadata()?.len() != size as u64 {
                return Err(io::Error::other("encrypted file size changed"));
            }
            return Ok(Self::File(Mutex::new(file)));
        }
        if !valid_address(&source) {
            return Err(io::Error::other("expected a publisher HTTPS URL"));
        }
        let mut last = None;
        for client in routed_clients(route) {
            let (prefix, etag) = match fetch(
                &client,
                &source,
                size,
                0,
                size.min(4096),
                RangeRequest::Probe,
            ) {
                Ok(result) => result,
                Err(error) if can_try_mirror(&error) => {
                    last = Some(error);
                    continue;
                }
                Err(error) => return Err(error),
            };
            let mut remote = Remote::new(client, source, etag);
            remote.blocks[0] = Mutex::new(Some(CachedBlock {
                start: 0,
                data: prefix,
            }));
            return Ok(Self::Https(Box::new(remote)));
        }
        Err(last.unwrap_or_else(|| io::Error::other("no supported system proxy route")))
    }

    pub fn prefetch(&self, size: usize, end: usize, directory: &str) -> io::Result<bool> {
        let Self::Https(remote) = self else {
            return Ok(true);
        };
        // Cache upstream bytes only. Content keys and decrypted media never
        // leave the session. The OS removes this file on close or process exit.
        let lock = || {
            remote
                .prefix
                .lock()
                .map_err(|_| io::Error::other("prefix lock"))
        };
        let start = {
            let mut prefix = lock()?;
            if prefix.is_none() {
                *prefix = Some(Prefix {
                    file: tempfile::tempfile_in(directory)?,
                    len: 0,
                });
            }
            prefix.as_ref().unwrap().len
        };
        let target = end.next_multiple_of(BLOCK).min(size).min(64 << 20);
        if start >= target {
            return Ok(true);
        }
        // Share the immutable response with a concurrent playback reader.
        // Avoid allocating and copying a second full block for the file write.
        let bytes = remote.block(size, start, BLOCK.min(target - start))?;
        let mut guard = lock()?;
        let prefix = guard
            .as_mut()
            .ok_or_else(|| io::Error::other("prefix unavailable"))?;
        if prefix.len == start {
            prefix.file.seek(SeekFrom::Start(start as u64))?;
            prefix.file.write_all(&bytes)?;
            prefix.len += bytes.len();
        }
        let complete = prefix.len >= target;
        drop(guard);
        // Only evict this exact block after the entire write has committed.
        // A seek may already have populated this slot with a different range.
        if let Ok(mut slot) = remote.slot(start).try_lock()
            && slot.as_ref().is_some_and(|block| block.start == start)
        {
            *slot = None;
        }
        Ok(complete)
    }

    pub fn read(&self, size: usize, start: usize, buffer: &mut [u8]) -> io::Result<()> {
        if start > size || buffer.len() > size - start {
            return Err(io::Error::other("read outside MP4"));
        }
        if buffer.is_empty() {
            return Ok(());
        }
        match self {
            Self::File(file) => {
                let mut file = file.lock().map_err(|_| io::Error::other("file lock"))?;
                file.seek(SeekFrom::Start(start as u64))?;
                file.read_exact(buffer)
            }
            Self::Https(remote) => remote.read(size, start, buffer),
        }
    }
}

impl Remote {
    fn new(client: Client, url: String, etag: Option<String>) -> Self {
        Self {
            client,
            url,
            etag,
            blocks: Default::default(),
            prefix: Mutex::new(None),
        }
    }

    fn read(&self, size: usize, pos: usize, out: &mut [u8]) -> io::Result<()> {
        let mut copied = 0;
        if let Ok(mut guard) = self.prefix.lock()
            && let Some(prefix) = guard.as_mut()
        {
            let count = out.len().min(prefix.len.saturating_sub(pos));
            if count > 0
                && prefix.file.seek(SeekFrom::Start(pos as u64)).is_ok()
                && prefix.file.read_exact(&mut out[..count]).is_ok()
            {
                copied = count;
            }
        }
        while copied < out.len() {
            let start = pos + copied;
            let count = (out.len() - copied).min(BLOCK - start % BLOCK);
            out[copied..copied + count].copy_from_slice(&self.block(size, start, count)?);
            copied += count;
        }
        Ok(())
    }

    fn slot(&self, pos: usize) -> &Mutex<Option<CachedBlock>> {
        &self.blocks[(pos / BLOCK) % self.blocks.len()]
    }

    fn block(&self, size: usize, pos: usize, count: usize) -> io::Result<Bytes> {
        let offset = pos % BLOCK;
        let start = pos - offset;
        let range = offset..offset + count;
        let mut slot = self
            .slot(pos)
            .lock()
            .map_err(|_| io::Error::other("block lock"))?;
        if let Some(block) = slot.as_ref()
            && block.start == start
            && block.data.len() >= range.end
        {
            return Ok(block.data.slice(range));
        }
        let Some(tag) = &self.etag else {
            drop(slot);
            return fetch(
                &self.client,
                &self.url,
                size,
                pos,
                count,
                RangeRequest::Read { etag: None },
            )
            .map(|(data, _)| data);
        };
        let (data, _) = fetch(
            &self.client,
            &self.url,
            size,
            start,
            BLOCK.min(size - start),
            RangeRequest::Read { etag: Some(tag) },
        )?;
        let bytes = data.slice(range);
        *slot = Some(CachedBlock { start, data });
        Ok(bytes)
    }
}

fn fetch(
    client: &Client,
    url: &str,
    size: usize,
    start: usize,
    len: usize,
    purpose: RangeRequest<'_>,
) -> io::Result<(Bytes, Option<String>)> {
    if len == 0 || start >= size || len > size - start {
        return Err(io::Error::other("invalid upstream range"));
    }
    let range = format!("{start}-{}", start + len - 1);
    let response = request_range(client, url, &range, purpose)?;
    let header = |name: &str| response.headers.get(name).and_then(|h| h.to_str().ok());
    if header("content-range") != Some(&format!("bytes {range}/{size}"))
        || header("content-encoding").is_some_and(|v| !v.eq_ignore_ascii_case("identity"))
    {
        return Err(io::Error::other("invalid publisher range response"));
    }
    let tag = header("etag")
        .filter(|v| v.starts_with('"') && v.ends_with('"'))
        .map(str::to_owned);
    if let RangeRequest::Read {
        etag: Some(expected),
    } = purpose
        && tag.as_deref() != Some(expected)
    {
        return Err(io::Error::other("publisher media changed during playback"));
    }
    let body = response
        .body
        .collect_limited(len)
        .map_err(|_| io::Error::other("invalid publisher body"))?;
    if body.len() != len {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "short publisher range",
        ));
    }
    Ok((body, tag))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media_range::byte_range;
    use crate::mp4::Movie;
    use courierust::courierust_body::Body;
    use courierust::courierust_http::{request::Request, response::Response};
    use courierust::courierust_server::Server;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    #[test]
    fn keep_alive_request_sees_eof_after_repeated_media_dispatch() {
        let size = 2 * BLOCK;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let origin = format!("http://{}/movie.mp4", server.local_addr().unwrap());
        let attempts = Arc::new(AtomicUsize::new(0));
        let observed = attempts.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                let range = req.headers.get("range").unwrap().to_str().unwrap();
                let (lo, hi) = byte_range(range, size as u64).unwrap();
                if lo >= BLOCK as u64 {
                    observed.fetch_add(1, Ordering::Relaxed);
                    return Response::with_status(302.into());
                }
                let mut bytes = vec![0; (hi - lo + 1) as usize];
                if lo == 0 {
                    bytes[..16].copy_from_slice(b"\0\0\0\x08moov\0\0\0\0mdat");
                }
                let mut reply = Response::with_status(206.into());
                reply.headers.insert(
                    "content-range".into(),
                    format!("bytes {lo}-{hi}/{size}").into(),
                );
                reply.body = bytes.into();
                reply
            })
            .unwrap();
        let source = Source::Https(Box::new(Remote::new(Client::new(), origin, None)));
        let movie = Movie::progressive(source, size).unwrap();
        let url = crate::cenc::register(movie).unwrap();
        let mut bytes = Vec::new();
        let result = crate::cenc::tests::movie_response(&url, size)
            .and_then(|mut body| body.read_to_end(&mut bytes));
        let prefix = Client::new()
            .request(&url, courierust::courierust_http::method::Method::GET)
            .header("range", "bytes=0-7")
            .send();
        crate::cenc::close(&url);
        server.stop();
        server.join().unwrap();
        assert_eq!(attempts.load(Ordering::Relaxed), 3);
        assert_eq!(result.unwrap(), BLOCK);
        assert_eq!(&bytes[..8], b"\0\0\0\x08moov");
        let prefix = prefix.unwrap();
        assert_eq!(prefix.status.as_u16(), 206);
        assert_eq!(prefix.bytes().unwrap().as_slice(), &bytes[..8]);
    }

    #[test]
    fn prefetch_extends_the_encrypted_prefix_and_replays_after_ram_eviction() {
        let size = BLOCK * 9;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/test.mp4", server.local_addr().unwrap());
        let ranges = Arc::new(Mutex::new(Vec::new()));
        let observed = ranges.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                let range = req.headers.get("range").unwrap().to_str().unwrap();
                let (lo, hi) = byte_range(range, size as u64).unwrap();
                observed.lock().unwrap().push(lo as usize);
                let mut reply = Response::with_status(206.into());
                reply.headers.insert(
                    "content-range".into(),
                    format!("bytes {lo}-{hi}/{size}").into(),
                );
                reply.headers.insert("etag".into(), "\"v1\"".into());
                reply.body = vec![(lo as usize / BLOCK) as u8; (hi - lo + 1) as usize].into();
                reply
            })
            .unwrap();
        let cache = tempfile::tempdir().unwrap();
        let directory = cache.path().to_str().unwrap();
        let source = Source::Https(Box::new(Remote::new(
            Client::new(),
            url,
            Some("\"v1\"".into()),
        )));
        for blocks in [3, 3, 6] {
            while !source
                .prefetch(size, blocks * BLOCK - 3, directory)
                .unwrap()
            {}
            assert_eq!(ranges.lock().unwrap().len(), blocks);
            let Source::Https(remote) = &source else {
                unreachable!()
            };
            assert!(
                remote
                    .blocks
                    .iter()
                    .all(|slot| slot.lock().unwrap().is_none())
            );
        }
        let mut bytes = vec![0; BLOCK * 6];
        source.read(size, 0, &mut bytes).unwrap();
        for (i, chunk) in bytes.as_chunks::<BLOCK>().0.iter().enumerate() {
            assert!(chunk.iter().all(|&byte| byte as usize == i));
        }
        assert_eq!(ranges.lock().unwrap().len(), 6);
        let mut crossing = [0; 8];
        source.read(size, 6 * BLOCK - 4, &mut crossing).unwrap();
        assert_eq!(crossing, [5, 5, 5, 5, 6, 6, 6, 6]);
        assert_eq!(
            *ranges.lock().unwrap(),
            (0..7).map(|i| i * BLOCK).collect::<Vec<_>>()
        );
        drop(source);
        assert_eq!(std::fs::read_dir(cache.path()).unwrap().count(), 0);
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn seeks_over_upstream_ranges_and_checks_the_representation() {
        let sample = include_bytes!("../../tests/data/cenc-av.mp4");
        // Valid version-zero PSSH with an extended size and a 16-byte system ID.
        let mut input = sample.to_vec();
        input.extend_from_slice(b"\0\0\0\x01pssh");
        input.extend_from_slice(&40u64.to_be_bytes());
        input.extend_from_slice(&[0; 4]);
        input.extend_from_slice(&[0xaa; 16]);
        input.extend_from_slice(&[0; 4]);
        let size = input.len();
        let server = Server::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/test.mp4", server.local_addr().unwrap());
        let reads = Arc::new(AtomicUsize::new(0));
        let observed = reads.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                observed.fetch_add(1, Ordering::Relaxed);
                assert_eq!(
                    req.headers.get("cache-control").unwrap().to_str().unwrap(),
                    "no-store"
                );
                assert_eq!(
                    req.headers.get("if-match").unwrap().to_str().unwrap(),
                    "\"v1\""
                );
                let range = req.headers.get("range").unwrap().to_str().unwrap();
                let (lo, hi) = byte_range(range, size as u64).unwrap();
                let mut reply = Response::with_status(206.into());
                reply.headers.insert(
                    "content-range".into(),
                    format!("bytes {lo}-{hi}/{size}").into(),
                );
                let tag = if req.uri.path() == "/changed" {
                    "\"v2\""
                } else {
                    "\"v1\""
                };
                reply.headers.insert("etag".into(), tag.into());
                reply.body = input[lo as usize..=hi as usize].to_vec().into();
                reply
            })
            .unwrap();
        let client = Client::new();
        let tag = Some("\"v1\"".to_string());
        assert!(
            fetch(
                &client,
                &url.replace("test.mp4", "changed"),
                size,
                1,
                1,
                RangeRequest::Read {
                    etag: tag.as_deref()
                }
            )
            .is_err()
        );
        assert!(
            fetch(
                &client,
                &url,
                size + 1,
                1,
                1,
                RangeRequest::Read {
                    etag: tag.as_deref()
                }
            )
            .is_err()
        );
        let source = Source::Https(Box::new(Remote::new(client, url, tag)));
        let before = reads.load(Ordering::Relaxed);
        let movie = Movie::open(source, size, |_| {
            crate::cenc::license::from_hex(
                r#"{"101112131415161718191a1b1c1d1e1f":"000102030405060708090a0b0c0d0e0f"}"#,
            )
        })
        .unwrap();
        assert_eq!(reads.load(Ordering::Relaxed) - before, 1);
        let mut tail = [0; 32];
        movie.read(sample.len() - tail.len(), &mut tail).unwrap();
        assert_ne!(tail[..], sample[sample.len() - tail.len()..]);
        let mut expected = b"\0\0\0\x01free".to_vec();
        expected.extend_from_slice(&40u64.to_be_bytes());
        expected.resize(40, 0);
        for (i, expected) in expected.into_iter().enumerate() {
            let mut byte = [0];
            movie.read(sample.len() + i, &mut byte).unwrap();
            assert_eq!(byte[0], expected);
        }
        assert_eq!(reads.load(Ordering::Relaxed) - before, 1);
        drop(movie);
        server.stop();
        server.join().unwrap();
    }
}
