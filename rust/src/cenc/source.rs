use crate::api::library::valid_address;
use crate::http::{MEDIA_RANGES, RangeRequest, can_try_mirror, media_clients, request_range};
use courierust::courierust_bytes::Bytes;
use courierust::courierust_client::Client;
use std::collections::VecDeque;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::thread;

pub(super) const BLOCK: usize = 256 * 1024;
const PLAYBACK_BLOCKS: usize = MEDIA_RANGES / 2;
const PREFIX_LIMIT: usize = 64 << 20;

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
    // Parallel requests for the same block share a lane. Never hold the
    // cache lock over network I/O.
    lanes: [Mutex<()>; MEDIA_RANGES],
    blocks: Mutex<VecDeque<CachedBlock>>,
    writer: Mutex<()>,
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
        for client in media_clients(route) {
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
            remote.blocks.get_mut().unwrap().push_front(CachedBlock {
                start: 0,
                data: prefix,
            });
            return Ok(Self::Https(Box::new(remote)));
        }
        Err(last.unwrap_or_else(|| io::Error::other("no supported system proxy route")))
    }

    pub fn prefetch(
        &self,
        size: usize,
        end: usize,
        directory: &str,
        prime: bool,
        closed: &AtomicBool,
    ) -> io::Result<bool> {
        let Self::Https(remote) = self else {
            return Ok(true);
        };
        // Only writers serialize. Playback can read a committed prefix or join
        // the one outstanding range it needs while the other lanes are busy.
        let _writer = remote
            .writer
            .lock()
            .map_err(|_| io::Error::other("prefetch lock"))?;
        let check_open = || {
            if closed.load(Ordering::Acquire) {
                Err(io::Error::other("closed media session"))
            } else {
                Ok(())
            }
        };
        check_open()?;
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
        let target = end.min(PREFIX_LIMIT).next_multiple_of(BLOCK).min(size);
        if start >= target {
            return Ok(true);
        }
        // The first swipe warmup is one block. The caller also owns a lane.
        let lanes = if prime && start == 0 { 1 } else { MEDIA_RANGES };
        let stop = target.min(start + lanes * BLOCK);
        let load = |pos| {
            let _lane = remote.lane(pos)?;
            check_open()?;
            remote.block(size, pos, BLOCK.min(stop - pos), true, closed)
        };
        let commit = |pos, bytes: Bytes| -> io::Result<()> {
            let _lane = remote.lane(pos)?;
            let mut guard = lock()?;
            check_open()?;
            let prefix = guard.as_mut().unwrap();
            debug_assert_eq!(pos, prefix.len);
            prefix.file.seek(SeekFrom::Start(pos as u64))?;
            prefix.file.write_all(&bytes)?;
            prefix.len += bytes.len();
            drop(guard);
            remote.cache()?.retain(|block| block.start != pos);
            Ok(())
        };
        // Scope joins every worker on cancellation, partial failure or spawn
        // failure. Publish in file order without waiting for an entire batch.
        let result = thread::scope(|scope| {
            let mut tasks = Vec::with_capacity((stop - start - 1) / BLOCK);
            for pos in (start + BLOCK..stop).step_by(BLOCK) {
                check_open()?;
                let task = thread::Builder::new()
                    .name("media-range".into())
                    .spawn_scoped(scope, move || load(pos))?;
                tasks.push((pos, task));
            }
            commit(start, load(start)?)?;
            for (pos, task) in tasks {
                let bytes = task
                    .join()
                    .map_err(|_| io::Error::other("prefetch worker panicked"))??;
                commit(pos, bytes)?;
            }
            Ok(stop == target)
        });
        // A partial failure may leave later ranges ready for a retry.
        remote.cache()?.truncate(PLAYBACK_BLOCKS);
        result
    }

    pub fn read(
        &self,
        size: usize,
        start: usize,
        buffer: &mut [u8],
        closed: &AtomicBool,
    ) -> io::Result<()> {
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
            Self::Https(remote) => remote.read(size, start, buffer, closed),
        }
    }
}

impl Remote {
    fn new(client: Client, url: String, etag: Option<String>) -> Self {
        Self {
            client,
            url,
            etag,
            lanes: Default::default(),
            blocks: Default::default(),
            writer: Mutex::new(()),
            prefix: Mutex::new(None),
        }
    }

    fn read_prefix(&self, pos: usize, out: &mut [u8]) -> usize {
        if let Ok(mut guard) = self.prefix.lock()
            && let Some(prefix) = guard.as_mut()
        {
            let count = out.len().min(prefix.len.saturating_sub(pos));
            if count > 0
                && prefix.file.seek(SeekFrom::Start(pos as u64)).is_ok()
                && prefix.file.read_exact(&mut out[..count]).is_ok()
            {
                return count;
            }
        }
        0
    }

    fn read(&self, size: usize, pos: usize, out: &mut [u8], closed: &AtomicBool) -> io::Result<()> {
        let mut copied = self.read_prefix(pos, out);
        while copied < out.len() {
            let start = pos + copied;
            let _lane = self.lane(start)?;
            // The writer may have published and evicted this block while we
            // waited for its request. Use the file instead of downloading twice.
            let ready = self.read_prefix(start, &mut out[copied..]);
            if ready > 0 {
                copied += ready;
                continue;
            }
            let count = (out.len() - copied).min(BLOCK - start % BLOCK);
            out[copied..copied + count]
                .copy_from_slice(&self.block(size, start, count, false, closed)?);
            copied += count;
        }
        Ok(())
    }

    fn lane(&self, pos: usize) -> io::Result<MutexGuard<'_, ()>> {
        self.lanes[(pos / BLOCK) % MEDIA_RANGES]
            .lock()
            .map_err(|_| io::Error::other("range lock"))
    }

    fn cache(&self) -> io::Result<MutexGuard<'_, VecDeque<CachedBlock>>> {
        self.blocks
            .lock()
            .map_err(|_| io::Error::other("block lock"))
    }

    // Caller holds the lane until the fetched block is visible to readers.
    fn block(
        &self,
        size: usize,
        pos: usize,
        count: usize,
        prefetch: bool,
        closed: &AtomicBool,
    ) -> io::Result<Bytes> {
        let offset = pos % BLOCK;
        let start = pos - offset;
        let range = offset..offset + count;
        if let Some(block) = self
            .cache()?
            .iter()
            .find(|block| block.start == start && block.data.len() >= range.end)
        {
            return Ok(block.data.slice(range));
        }
        let purpose = RangeRequest::Read {
            etag: self.etag.as_deref(),
            closed,
        };
        // Untagged demand reads use only the exact requested bytes. An aligned
        // prefetch already owns the whole block, so share it until it commits.
        if self.etag.is_none() && !prefetch {
            return fetch(&self.client, &self.url, size, pos, count, purpose).map(|(data, _)| data);
        }
        let (data, _) = fetch(
            &self.client,
            &self.url,
            size,
            start,
            BLOCK.min(size - start),
            purpose,
        )?;
        if closed.load(Ordering::Acquire) {
            return Err(io::Error::other("closed media session"));
        }
        let bytes = data.slice(range);
        let mut blocks = self.cache()?;
        blocks.retain(|block| block.start != start);
        let limit = if prefetch {
            MEDIA_RANGES
        } else {
            PLAYBACK_BLOCKS
        };
        blocks.truncate(limit - 1);
        blocks.push_front(CachedBlock { start, data });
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
    let expected_range = format!("bytes {range}/{size}");
    request_range(client, url, &range, purpose, |response| {
        let header = |name: &str| response.headers.get(name).and_then(|h| h.to_str().ok());
        if header("content-range") != Some(expected_range.as_str())
            || header("content-encoding").is_some_and(|v| !v.eq_ignore_ascii_case("identity"))
        {
            return Err(io::Error::other("invalid publisher range response"));
        }
        let tag = header("etag")
            .filter(|v| v.starts_with('"') && v.ends_with('"'))
            .map(str::to_owned);
        if let RangeRequest::Read {
            etag: Some(expected),
            ..
        } = purpose
            && tag.as_deref() != Some(expected)
        {
            return Err(io::Error::other("publisher media changed during playback"));
        }
        let body = response.body.collect_limited(len).map_err(|err| {
            use courierust::courierust_error::ErrorKind;
            match err.kind {
                ErrorKind::UnexpectedEof | ErrorKind::Io | ErrorKind::H2(_) => {
                    io::Error::new(io::ErrorKind::UnexpectedEof, "interrupted publisher range")
                }
                _ => io::Error::other("invalid publisher body"),
            }
        })?;
        if body.len() != len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "short publisher range",
            ));
        }
        Ok((body, tag))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media_range::byte_range;
    use crate::mp4::Movie;
    use courierust::courierust_body::Body;
    use courierust::courierust_http::{request::Request, response::Response};
    use courierust::courierust_server::{Server, ServerConfig};
    use std::sync::{
        Arc, Condvar,
        atomic::{AtomicUsize, Ordering},
    };
    use std::time::Duration;

    #[test]
    fn truncated_ranges_share_the_status_retry_budget_and_never_mix_versions() {
        let server = Server::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", server.local_addr().unwrap());
        let counts = Arc::new(Mutex::new(std::collections::HashMap::new()));
        let seen = counts.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                let path = req.uri.path();
                assert_eq!(
                    req.headers.get("range").unwrap().to_str().unwrap(),
                    "bytes=8-11"
                );
                assert_eq!(
                    req.headers.get("if-match").unwrap().to_str().unwrap(),
                    "\"v1\""
                );
                let mut log = seen.lock().unwrap();
                let count = log.entry(path.to_owned()).or_insert(0);
                *count += 1;
                if path == "/mixed" && *count == 1 {
                    return Response::with_status(503.into());
                }
                let mut reply = Response::with_status(206.into());
                let changed = path == "/changed" && *count > 1;
                let tag = if changed { "\"v2\"" } else { "\"v1\"" };
                reply.headers.insert("etag".into(), tag.into());
                reply
                    .headers
                    .insert("content-range".into(), "bytes 8-11/16".into());
                if path == "/later" {
                    reply.headers.insert("retry-after".into(), "30".into());
                }
                reply.body = match path {
                    "/long" => vec![0; 5],
                    "/recover" | "/changed" if *count > 1 => vec![1, 2, 3, 4],
                    _ => vec![99; 2],
                }
                .into();
                reply
            })
            .unwrap();
        let client = Client::new();
        let closed = AtomicBool::new(false);
        let read = |path: &str| {
            fetch(
                &client,
                &format!("{base}{path}"),
                16,
                8,
                4,
                RangeRequest::Read {
                    etag: Some("\"v1\""),
                    closed: &closed,
                },
            )
        };
        assert_eq!(read("/recover").unwrap().0.as_slice(), &[1, 2, 3, 4]);
        assert_eq!(
            read("/mixed").unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        for path in ["/changed", "/long", "/later"] {
            assert!(read(path).is_err());
        }
        server.stop();
        server.join().unwrap();
        let log = counts.lock().unwrap();
        for (path, n) in [
            ("/recover", 2),
            ("/mixed", 3),
            ("/changed", 2),
            ("/long", 1),
            ("/later", 1),
        ] {
            assert_eq!(log[path], n, "{path}");
        }
    }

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
        let closed = AtomicBool::new(false);
        for blocks in [3, 3, 6] {
            while !source
                .prefetch(size, blocks * BLOCK - 3, directory, false, &closed)
                .unwrap()
            {}
            assert_eq!(ranges.lock().unwrap().len(), blocks);
            let Source::Https(remote) = &source else {
                unreachable!()
            };
            assert!(remote.cache().unwrap().is_empty());
        }
        let mut bytes = vec![0; BLOCK * 6];
        source.read(size, 0, &mut bytes, &closed).unwrap();
        for (i, chunk) in bytes.as_chunks::<BLOCK>().0.iter().enumerate() {
            assert!(chunk.iter().all(|&byte| byte as usize == i));
        }
        assert_eq!(ranges.lock().unwrap().len(), 6);
        let mut crossing = [0; 8];
        source
            .read(size, 6 * BLOCK - 4, &mut crossing, &closed)
            .unwrap();
        assert_eq!(crossing, [5, 5, 5, 5, 6, 6, 6, 6]);
        let mut observed = ranges.lock().unwrap().clone();
        observed.sort_unstable();
        assert_eq!(observed, (0..7).map(|i| i * BLOCK).collect::<Vec<_>>());
        drop(source);
        assert_eq!(std::fs::read_dir(cache.path()).unwrap().count(), 0);
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn prefetch_uses_the_platform_range_budget_with_a_bounded_client_pool() {
        let tail = MEDIA_RANGES + 1;
        let size = BLOCK * tail + 7;
        let full_mask = (1usize << MEDIA_RANGES) - 1;
        // The event scheduler handles a batch of ready sockets on one worker.
        // Give each connection its own worker so the barrier cannot block
        // another request from the same batch, even on a two-core runner.
        let server = Server::bind_with_config(
            "127.0.0.1:0",
            ServerConfig {
                event_driven: false,
                threads: MEDIA_RANGES,
                ..Default::default()
            },
        )
        .unwrap();
        let url = format!("http://{}/test.mp4", server.local_addr().unwrap());
        let requests = Arc::new(AtomicUsize::new(0));
        let gate = Arc::new((Mutex::new(0), Condvar::new()));
        let observed_requests = requests.clone();
        let batch = gate.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                observed_requests.fetch_add(1, Ordering::Relaxed);
                let range = req.headers.get("range").unwrap().to_str().unwrap();
                let (lo, hi) = byte_range(range, size as u64).unwrap();
                // Require all distinct middle ranges before returning
                // any response. A serial implementation fails with a timeout.
                if lo > 0 && lo < (tail * BLOCK) as u64 {
                    let (mask, ready) = &*batch;
                    let mut seen = mask.lock().unwrap();
                    *seen |= 1 << (lo as usize / BLOCK - 1);
                    ready.notify_all();
                    let (seen, timeout) = ready
                        .wait_timeout_while(seen, Duration::from_secs(3), |mask| *mask != full_mask)
                        .unwrap();
                    if timeout.timed_out() {
                        eprintln!(
                            "Timed out waiting for {MEDIA_RANGES} ranges, received mask {seen:08b}",
                            seen = *seen
                        );
                        return Response::with_status(408.into());
                    }
                }
                let mut reply = Response::with_status(206.into());
                reply.headers.insert(
                    "content-range".into(),
                    format!("bytes {lo}-{hi}/{size}").into(),
                );
                reply.headers.insert("etag".into(), "\"v1\"".into());
                reply.body = vec![0; (hi - lo + 1) as usize].into();
                reply
            })
            .unwrap();
        let cache = tempfile::tempdir().unwrap();
        let source = Source::Https(Box::new(Remote::new(
            media_clients("DIRECT").next().unwrap(),
            url,
            Some("\"v1\"".into()),
        )));
        let closed = AtomicBool::new(false);
        let directory = cache.path().to_str().unwrap();
        assert!(
            !source
                .prefetch(size, size, directory, true, &closed)
                .unwrap()
        );
        assert_eq!(requests.load(Ordering::Relaxed), 1);
        assert!(
            !source
                .prefetch(size, size, directory, false, &closed)
                .unwrap()
        );
        assert_eq!(requests.load(Ordering::Relaxed), tail);
        assert_eq!(*gate.0.lock().unwrap(), full_mask);
        assert!(
            source
                .prefetch(size, size, directory, false, &closed)
                .unwrap()
        );
        assert_eq!(requests.load(Ordering::Relaxed), tail + 1);
        let Source::Https(remote) = &source else {
            unreachable!()
        };
        assert!(remote.cache().unwrap().is_empty());
        // Discard the prefix to exercise the foreground cache independently.
        *remote.prefix.lock().unwrap() = None;
        for block in 0..MEDIA_RANGES {
            source.read(size, block * BLOCK, &mut [0], &closed).unwrap();
        }
        assert_eq!(remote.cache().unwrap().len(), PLAYBACK_BLOCKS);
        source
            .read(size, (MEDIA_RANGES - 1) * BLOCK + 3, &mut [0], &closed)
            .unwrap();
        // A foreground reader waiting on a lane must not start another HTTP
        // request if the session was revoked while it waited.
        closed.store(true, Ordering::Release);
        assert!(
            source
                .read(size, MEDIA_RANGES * BLOCK, &mut [0], &closed)
                .is_err()
        );
        assert_eq!(requests.load(Ordering::Relaxed), tail + 1 + MEDIA_RANGES);
        drop(source);
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn prefetch_stops_at_the_disk_limit_even_when_the_target_is_larger() {
        let size = PREFIX_LIMIT + 2 * BLOCK;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/test.mp4", server.local_addr().unwrap());
        let server = server
            .serve_background(move |req: Request<Body>| {
                let raw = req.headers.get("range").unwrap().to_str().unwrap();
                let (lo, hi) = byte_range(raw, size as u64).unwrap();
                if lo as usize != PREFIX_LIMIT - BLOCK || hi as usize != PREFIX_LIMIT - 1 {
                    return Response::with_status(416.into());
                }
                let mut reply = Response::with_status(206.into());
                reply.headers.insert(
                    "content-range".into(),
                    format!("bytes {lo}-{hi}/{size}").into(),
                );
                reply.body = vec![7; BLOCK].into();
                reply
            })
            .unwrap();
        let dir = tempfile::tempdir().unwrap();
        let remote = Remote::new(Client::new(), url, None);
        let file = tempfile::tempfile_in(dir.path()).unwrap();
        file.set_len((PREFIX_LIMIT - BLOCK) as u64).unwrap();
        *remote.prefix.lock().unwrap() = Some(Prefix {
            file,
            len: PREFIX_LIMIT - BLOCK,
        });
        let source = Source::Https(Box::new(remote));
        let closed = AtomicBool::new(false);
        assert!(
            source
                .prefetch(size, size, dir.path().to_str().unwrap(), false, &closed)
                .unwrap()
        );
        let mut last = [0; 1];
        source
            .read(size, PREFIX_LIMIT - 1, &mut last, &closed)
            .unwrap();
        assert_eq!(last, [7]);
        let Source::Https(remote) = &source else {
            unreachable!()
        };
        assert_eq!(
            remote
                .prefix
                .lock()
                .unwrap()
                .as_ref()
                .unwrap()
                .file
                .metadata()
                .unwrap()
                .len(),
            64 << 20
        );
        drop(source);
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn failed_batch_preserves_contiguous_bytes_and_reuses_later_ranges() {
        let size = 3 * BLOCK;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/test.mp4", server.local_addr().unwrap());
        let counts = Arc::new(Mutex::new([0; 3]));
        let seen = counts.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                let raw = req.headers.get("range").unwrap().to_str().unwrap();
                let (lo, hi) = byte_range(raw, size as u64).unwrap();
                let i = lo as usize / BLOCK;
                let mut hits = seen.lock().unwrap();
                hits[i] += 1;
                if i == 1 && hits[i] == 1 {
                    return Response::with_status(416.into());
                }
                let mut reply = Response::with_status(206.into());
                reply.headers.insert(
                    "content-range".into(),
                    format!("bytes {lo}-{hi}/{size}").into(),
                );
                reply.headers.insert("etag".into(), "\"v1\"".into());
                reply.body = vec![i as u8; BLOCK].into();
                reply
            })
            .unwrap();
        let cache = tempfile::tempdir().unwrap();
        let source = Source::Https(Box::new(Remote::new(
            Client::new(),
            url,
            Some("\"v1\"".into()),
        )));
        let closed = AtomicBool::new(false);
        let fill = || source.prefetch(size, size, cache.path().to_str().unwrap(), false, &closed);
        assert!(fill().is_err());
        let Source::Https(remote) = &source else {
            unreachable!()
        };
        assert_eq!(remote.prefix.lock().unwrap().as_ref().unwrap().len, BLOCK);
        assert_eq!(*counts.lock().unwrap(), [1, 1, 1]);
        thread::scope(|scope| {
            let other = scope.spawn(fill);
            assert!(fill().unwrap());
            assert!(other.join().unwrap().unwrap());
        });
        let mut crossing = [0; 4];
        source
            .read(size, 2 * BLOCK - 2, &mut crossing, &closed)
            .unwrap();
        assert_eq!(crossing, [1, 1, 2, 2]);
        assert_eq!(*counts.lock().unwrap(), [1, 2, 1]);
        drop(source);
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn cancelled_batch_cannot_commit_or_restart_after_close() {
        let size = BLOCK * 8;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/test.mp4", server.local_addr().unwrap());
        let closed = Arc::new(AtomicBool::new(false));
        let cancel = closed.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                let raw = req.headers.get("range").unwrap().to_str().unwrap();
                let (lo, hi) = byte_range(raw, size as u64).unwrap();
                if lo == 0 {
                    cancel.store(true, Ordering::Release);
                }
                let mut reply = Response::with_status(206.into());
                reply.headers.insert(
                    "content-range".into(),
                    format!("bytes {lo}-{hi}/{size}").into(),
                );
                reply.body = vec![0; BLOCK].into();
                reply
            })
            .unwrap();
        let cache = tempfile::tempdir().unwrap();
        let source = Source::Https(Box::new(Remote::new(Client::new(), url, None)));
        let fill = || source.prefetch(size, size, cache.path().to_str().unwrap(), false, &closed);
        assert!(fill().is_err());
        assert!(closed.load(Ordering::Acquire));
        assert!(fill().is_err());
        let Source::Https(remote) = &source else {
            unreachable!()
        };
        assert_eq!(remote.prefix.lock().unwrap().as_ref().unwrap().len, 0);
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
                    etag: tag.as_deref(),
                    closed: &AtomicBool::new(false),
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
                    etag: tag.as_deref(),
                    closed: &AtomicBool::new(false),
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
