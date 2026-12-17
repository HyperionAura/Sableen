pub(crate) mod license;
pub(crate) mod source;

use crate::media_range::byte_range;
use crate::mp4::Movie;
use courierust::courierust_h1::{
    RequestLine, host_header_error, parse_request_line, read_headers, write_response_head,
};
use courierust::courierust_http::{
    header::HeaderMap, method::Method, status::StatusCode, version::Version,
};
use courierust::courierust_io;
use source::{BLOCK, Source};
use std::collections::HashMap;
use std::io::{self, BufReader, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
    mpsc,
};
use std::time::{Duration, Instant};

const WORKERS: usize = 3;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(5);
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
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        let proxy = Self {
            origin: format!("http://{}", listener.local_addr()?),
            sessions: Arc::default(),
        };
        let (sender, receiver) = mpsc::sync_channel(WORKERS);
        let receiver = Arc::new(Mutex::new(receiver));
        for _ in 0..WORKERS {
            let receiver = receiver.clone();
            let sessions = proxy.sessions.clone();
            std::thread::Builder::new()
                .name("cenc-playback".into())
                .spawn(move || {
                    loop {
                        let stream = receiver.lock().ok().and_then(|queue| queue.recv().ok());
                        let Some(stream) = stream else { break };
                        let _ = serve_connection(stream, &sessions);
                    }
                })?;
        }
        std::thread::Builder::new()
            .name("cenc-listener".into())
            .spawn(move || {
                for stream in listener.incoming() {
                    match stream {
                        Ok(stream) => {
                            if sender.send(stream).is_err() {
                                break;
                            }
                        }
                        Err(error)
                            if matches!(
                                error.kind(),
                                io::ErrorKind::Interrupted | io::ErrorKind::ConnectionAborted
                            ) => {}
                        Err(_) => break,
                    }
                }
            })?;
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

struct RequestReader<'a> {
    stream: &'a TcpStream,
    deadline: Instant,
}

impl courierust_io::Read for RequestReader<'_> {
    fn read(&mut self, buf: &mut [u8]) -> courierust::courierust_error::Result<usize> {
        let remaining = self.deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(courierust::courierust_error::Error::timeout(
                "MP4 request timeout",
            ));
        }
        self.stream.set_read_timeout(Some(remaining))?;
        Ok(Read::read(&mut self.stream, buf)?)
    }
}

fn read_request(stream: &TcpStream) -> io::Result<(RequestLine, HeaderMap)> {
    let mut reader = courierust_io::BufReader::new(
        RequestReader {
            stream,
            deadline: Instant::now() + REQUEST_TIMEOUT,
        },
        4096,
    );
    let line = reader.read_until(b'\n', 8192)?;
    if !line.ends_with(b"\r\n") {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "incomplete request line",
        ));
    }
    let request = parse_request_line(&line)?;
    let headers = read_headers(&mut reader)?;
    if let Some(error) = host_header_error(request.version, &headers) {
        return Err(io::Error::new(io::ErrorKind::InvalidData, error));
    }
    Ok((request, headers))
}

fn reply(
    stream: &mut TcpStream,
    status: u16,
    mut headers: HeaderMap,
    length: usize,
) -> io::Result<()> {
    headers.insert("content-length".into(), length.to_string().into());
    headers.insert("cache-control".into(), "no-store".into());
    headers.insert("connection".into(), "close".into());
    let mut head = Vec::with_capacity(256);
    write_response_head(
        &mut head,
        StatusCode::from_u16(status),
        Version::HTTP_11,
        &headers,
    )?;
    stream.write_all(&head)
}

fn serve_connection(
    mut stream: TcpStream,
    sessions: &Mutex<HashMap<String, Arc<Session>>>,
) -> io::Result<()> {
    stream.set_nodelay(true)?;
    let (request, request_headers) = match read_request(&stream) {
        Ok(request) => request,
        Err(_) => return reply(&mut stream, 400, HeaderMap::new(), 0),
    };
    let session = sessions
        .lock()
        .ok()
        .and_then(|s| s.get(request.target.as_str()).cloned());
    let Some(session) = session else {
        return reply(&mut stream, 404, HeaderMap::new(), 0);
    };
    let mut headers = HeaderMap::new();
    if session.closed.load(Ordering::Acquire) {
        return reply(&mut stream, 410, headers, 0);
    }
    if !matches!(request.method, Method::GET | Method::HEAD) {
        headers.insert("allow".into(), "GET, HEAD".into());
        return reply(&mut stream, 405, headers, 0);
    }
    let movie = &session.movie;
    let size = movie.size;
    let range = request_headers
        .get("range")
        .filter(|_| request_headers.get("if-range").is_none());
    let (status, start, end) = match range {
        Some(range) => {
            let bounds = range
                .to_str()
                .ok()
                .and_then(|range| byte_range(range, size as u64));
            let Some((start, end)) = bounds else {
                headers.insert("content-range".into(), format!("bytes */{size}").into());
                return reply(&mut stream, 416, headers, 0);
            };
            headers.insert(
                "content-range".into(),
                format!("bytes {start}-{end}/{size}").into(),
            );
            (206, start as usize, end as usize + 1)
        }
        None => (200, 0, size),
    };
    headers.insert("content-type".into(), "video/mp4".into());
    headers.insert("accept-ranges".into(), "bytes".into());
    reply(&mut stream, status, headers, end - start)?;
    if request.method == Method::HEAD {
        return Ok(());
    }
    let mut reader = SessionReader {
        data: BufReader::with_capacity(
            BLOCK.min(end - start),
            MovieRange {
                movie,
                pos: start,
                end,
            },
        ),
        closed: &session.closed,
    };
    // A connection belongs to this response. Dropping it also terminates a
    // partially written body if an upstream read fails.
    io::copy(&mut reader, &mut stream).map(|_| ())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::io::{BufRead, Write};
    use std::net::{Ipv4Addr, TcpStream};
    use std::time::Duration;

    pub(super) fn movie_response(url: &str, size: usize) -> io::Result<BufReader<TcpStream>> {
        let url = url::Url::parse(url).unwrap();
        assert_eq!(url.host_str(), Some("127.0.0.1"));
        let port = url.port().unwrap();
        let mut stream = TcpStream::connect((Ipv4Addr::LOCALHOST, port))?;
        stream.set_read_timeout(Some(Duration::from_secs(4)))?;
        write!(
            stream,
            "GET {} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: keep-alive\r\n\r\n",
            url.path()
        )?;
        let mut reader = BufReader::new(stream);
        let mut lines = reader.by_ref().lines();
        let status = lines.next().transpose()?.unwrap_or_default();
        assert!(status.starts_with("HTTP/1.1 200 "), "{status}");
        let mut length = None;
        let mut closes = false;
        for line in lines {
            let line = line?;
            if line.is_empty() {
                break;
            }
            if let Some((name, value)) = line.split_once(':') {
                if name.eq_ignore_ascii_case("Content-Length") {
                    length = value.trim().parse::<usize>().ok();
                } else if name.eq_ignore_ascii_case("Connection") {
                    closes = value.trim().eq_ignore_ascii_case("close");
                }
            }
        }
        assert_eq!(length, Some(size));
        assert!(
            closes,
            "the loopback response must advertise connection closure"
        );
        Ok(reader)
    }

    pub(crate) fn read_movie(url: &str, size: usize) -> io::Result<Vec<u8>> {
        let mut reader = movie_response(url, size)?;
        let mut bytes = vec![0; size];
        reader.read_exact(&mut bytes)?;
        assert_eq!(reader.read(&mut [0])?, 0);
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
