pub(crate) mod license;
pub(crate) mod source;

use crate::media_range::byte_range;
use crate::mp4::Movie;
use source::{BLOCK, Source};
use std::collections::HashMap;
use std::io::{self, BufReader, Read};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use tiny_http::{Header, Method, Request, Response, Server, StatusCode};

const WORKERS: usize = 3;
static PROXY: Mutex<Option<Proxy>> = Mutex::new(None);

struct Session {
    movie: Movie,
    closed: AtomicBool,
}

struct Proxy {
    origin: String,
    sessions: Arc<Mutex<HashMap<String, Arc<Session>>>>,
}

impl Proxy {
    fn start() -> io::Result<Self> {
        let server = Arc::new(Server::http("127.0.0.1:0").map_err(io::Error::other)?);
        let proxy = Self {
            origin: format!("http://{}", server.server_addr()),
            sessions: Arc::default(),
        };
        for started in 0..WORKERS {
            let listener = server.clone();
            let sessions = proxy.sessions.clone();
            let worker = std::thread::Builder::new()
                .name("cenc-playback".into())
                .spawn(move || {
                    for req in listener.incoming_requests() {
                        let session = sessions.lock().ok().and_then(|s| s.get(req.url()).cloned());
                        if let Some(session) = session {
                            let _ = serve(req, &session.movie, &session.closed);
                        } else {
                            let _ = req.respond(empty(404));
                        }
                    }
                });
            if let Err(error) = worker {
                for _ in 0..started {
                    server.unblock();
                }
                return Err(error);
            }
        }
        Ok(proxy)
    }
}

pub(crate) fn open(source: String, size: u32, key_json: String, route: &str) -> io::Result<String> {
    let json = zeroize::Zeroizing::new(key_json);
    prepare(source, size, route, |_| license::from_hex(&json))
}

/// Opens a CENC stream with one derived content key. The MP4 must use exactly
/// one KID; every representation of one episode shares that key.
pub(crate) fn open_with_key(
    source: String,
    size: u32,
    key: &[u8; 16],
    route: &str,
) -> io::Result<String> {
    prepare(source, size, route, |ids| {
        if ids.len() != 1 {
            return Err(io::Error::other("MP4 uses more than one content key"));
        }
        let mut keys = HashMap::new();
        keys.insert(ids[0], zeroize::Zeroizing::new(*key));
        Ok(keys)
    })
}

pub(crate) fn open_licensed(
    source: String,
    size: u32,
    url: &str,
    media_route: &str,
    license_route: &str,
) -> io::Result<String> {
    prepare(source, size, media_route, |ids| {
        license::acquire(url, license_route, ids)
    })
}

fn prepare(
    source: String,
    size: u32,
    route: &str,
    resolve: impl FnOnce(&[license::KeyId]) -> io::Result<license::KeySet>,
) -> io::Result<String> {
    if !(1..=536_870_912).contains(&size) {
        return Err(io::Error::other("invalid CENC input size"));
    }
    let size = size as usize;
    let source = Source::open(source, size, route)?;
    register(Movie::open(source, size, resolve)?)
}

pub(crate) fn open_progressive(source: String, size: u32, route: &str) -> io::Result<String> {
    if !(1..=536_870_912).contains(&size) || !crate::api::library::valid_address(&source) {
        return Err(io::Error::other("invalid progressive MP4"));
    }
    let size = size as usize;
    register(Movie::progressive(
        Source::open(source, size, route)?,
        size,
    )?)
}

fn register(movie: Movie) -> io::Result<String> {
    let mut token = [0; 16];
    getrandom::fill(&mut token).map_err(|_| io::Error::other("media session token"))?;
    let path = format!("/{}.mp4", hex::encode(token));
    let mut guard = PROXY.lock().map_err(|_| io::Error::other("proxy lock"))?;
    let proxy = match guard.as_ref() {
        Some(proxy) => proxy,
        None => guard.insert(Proxy::start()?),
    };
    let url = format!("{}{path}", proxy.origin);
    proxy
        .sessions
        .lock()
        .map_err(|_| io::Error::other("session lock"))?
        .insert(
            path,
            Arc::new(Session {
                movie,
                closed: AtomicBool::new(false),
            }),
        );
    Ok(url)
}

pub(crate) fn prefetch(url: &str, directory: &str, percent: u32) -> io::Result<bool> {
    // Release both registry locks before disk or network I/O. A concurrent close
    // revokes the URL immediately, even if this last range is still in flight.
    let session = PROXY
        .lock()
        .ok()
        .and_then(|proxy| {
            let proxy = proxy.as_ref()?;
            let path = url.strip_prefix(&proxy.origin)?;
            proxy.sessions.lock().ok()?.get(path).cloned()
        })
        .ok_or_else(|| io::Error::other("closed media session"))?;
    session.movie.prefetch(directory, percent)
}

pub(crate) fn close(url: &str) {
    if let Ok(proxy) = PROXY.lock()
        && let Some(proxy) = proxy.as_ref()
        && let Some(path) = url.strip_prefix(&proxy.origin)
        && let Ok(mut sessions) = proxy.sessions.lock()
        && let Some(session) = sessions.remove(path)
    {
        session.closed.store(true, Ordering::Release);
    }
}

struct MovieRange<'a> {
    movie: &'a Movie,
    pos: usize,
    end: usize,
}

impl Read for MovieRange<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        // A seek can start in the middle of a cached block. Return its tail
        // immediately instead of waiting for the next upstream range too.
        let len = buf
            .len()
            .min(self.end - self.pos)
            .min(BLOCK - self.pos % BLOCK);
        if len > 0 {
            self.movie.read(self.pos, &mut buf[..len])?;
            self.pos += len;
        }
        Ok(len)
    }
}

struct SessionReader<'a, R> {
    data: R,
    closed: &'a AtomicBool,
}

impl<R: Read> Read for SessionReader<'_, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        // Revocation also applies to prefetched bytes and in-flight requests.
        let check_open = || {
            if self.closed.load(Ordering::Acquire) {
                Err(io::Error::other("closed media session"))
            } else {
                Ok(())
            }
        };
        check_open()?;
        let count = self.data.read(buf)?;
        check_open()?;
        Ok(count)
    }
}

fn header(name: &str, value: &str) -> Header {
    Header::from_bytes(name, value).expect("ASCII response header")
}

fn empty(status: u16) -> Response<io::Empty> {
    Response::empty(status).with_header(header("Cache-Control", "no-store"))
}

fn serve(req: Request, movie: &Movie, closed: &AtomicBool) -> io::Result<()> {
    if closed.load(Ordering::Acquire) {
        return req.respond(empty(410));
    }
    if !matches!(req.method(), Method::Get | Method::Head) {
        return req.respond(empty(405).with_header(header("Allow", "GET, HEAD")));
    }
    let mut headers = vec![
        header("Content-Type", "video/mp4"),
        header("Accept-Ranges", "bytes"),
        header("Cache-Control", "no-store"),
    ];
    let size = movie.size;
    let range = req.headers().iter().find(|h| h.field.equiv("Range"));
    let conditional = req.headers().iter().any(|h| h.field.equiv("If-Range"));
    let (status, start, end) = match range.filter(|_| !conditional) {
        Some(range) => {
            let Some((start, end)) = byte_range(range.value.as_str(), size as u64) else {
                return req.respond(
                    empty(416).with_header(header("Content-Range", &format!("bytes */{size}"))),
                );
            };
            headers.push(header(
                "Content-Range",
                &format!("bytes {start}-{end}/{size}"),
            ));
            (206, start as usize, end as usize + 1)
        }
        None => (200, 0, size),
    };
    if req.method() == &Method::Head {
        let response = Response::new(
            StatusCode(status),
            headers,
            io::empty(),
            Some(end - start),
            None,
        )
        .with_chunked_threshold(usize::MAX);
        return req.respond(response);
    }
    let reader = SessionReader {
        data: BufReader::with_capacity(
            BLOCK.min(end - start),
            MovieRange {
                movie,
                pos: start,
                end,
            },
        ),
        closed,
    };
    let response = Response::new(StatusCode(status), headers, reader, Some(end - start), None)
        .with_chunked_threshold(usize::MAX);
    req.respond(response)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::io::{BufRead, Write};
    use std::net::{Ipv4Addr, TcpStream};
    use std::time::Duration;

    /// Match a decoder's single-use connection. The pooled HTTP client strips
    /// Connection headers, leaving a truncated response waiting for a timeout.
    pub(crate) fn read_movie(url: &str, size: usize) -> io::Result<Vec<u8>> {
        let url = url::Url::parse(url).unwrap();
        assert_eq!(url.host_str(), Some("127.0.0.1"));
        let port = url.port().unwrap();
        let mut stream = TcpStream::connect((Ipv4Addr::LOCALHOST, port))?;
        stream.set_read_timeout(Some(Duration::from_secs(8)))?;
        write!(
            stream,
            "GET {} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n",
            url.path()
        )?;
        let mut reader = BufReader::new(stream);
        let mut lines = reader.by_ref().lines();
        let status = lines.next().transpose()?.unwrap_or_default();
        assert!(status.starts_with("HTTP/1.1 200 "), "{status}");
        let mut length = None;
        for line in lines {
            let line = line?;
            if line.is_empty() {
                break;
            }
            if let Some((name, value)) = line.split_once(':')
                && name.eq_ignore_ascii_case("Content-Length")
            {
                length = value.trim().parse::<usize>().ok();
            }
        }
        assert_eq!(length, Some(size));
        let mut bytes = vec![0; size];
        reader.read_exact(&mut bytes)?;
        Ok(bytes)
    }

    #[test]
    fn revocation_stops_reads_from_an_already_filled_buffer() {
        let closed = AtomicBool::new(false);
        let mut reader = SessionReader {
            data: BufReader::new(b"media".as_slice()),
            closed: &closed,
        };
        let mut byte = [0];
        reader.read_exact(&mut byte).unwrap();
        assert_eq!(reader.data.buffer(), b"edia");
        closed.store(true, Ordering::Release);
        assert!(reader.read(&mut byte).is_err());
    }
}
