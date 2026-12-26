use courierust::courierust_body::Body;
use courierust::courierust_client::{
    Client, ClientConfig, RetryPolicy, TlsSettings, no_proxy_from_env,
};
use courierust::courierust_error::ErrorKind;
use courierust::courierust_http::{method::Method, response::Response};
use courierust::courierust_tls::{RootStore, system_roots};
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

pub(crate) const MAX_PAGE: usize = 2 << 20;
pub(crate) const MEDIA_RANGES: usize = if cfg!(any(target_os = "android", target_os = "ios")) {
    4
} else {
    8
};
const DEFAULT_CONNECTIONS: usize = 3;

static ROOTS: LazyLock<RootStore> = LazyLock::new(|| {
    system_roots::load().unwrap_or_else(|_| {
        let mut roots = RootStore::new();
        for cert in webpki_root_certs::TLS_SERVER_ROOT_CERTS {
            roots.add_der(cert.as_ref().to_vec());
        }
        roots
    })
});

fn client(proxy: Option<String>, no_proxy: Vec<String>) -> Client {
    client_with(
        proxy,
        no_proxy,
        MAX_PAGE,
        Duration::from_secs(5),
        DEFAULT_CONNECTIONS,
        false,
    )
}

fn client_with(
    proxy: Option<String>,
    no_proxy: Vec<String>,
    max_body: usize,
    read_timeout: Duration,
    max_connections_per_host: usize,
    media: bool,
) -> Client {
    Client::with_config(ClientConfig {
        tls: Some(TlsSettings {
            roots: ROOTS.clone(),
            profile: media.then(courierust::courierust_fingerprint::chrome_tls_profile),
            ..TlsSettings::default()
        }),
        connect_timeout: Some(Duration::from_secs(4)),
        handshake_timeout: Some(Duration::from_secs(5)),
        read_timeout: Some(read_timeout),
        max_connections_per_host,
        // Ranges must refer to the original file bytes. Do not inflate an
        // unexpected encoded response before the range validator sees it.
        accept_encoding: !media,
        max_redirects: 0,
        max_body,
        user_agent: Some(concat!("Sableen/", env!("CARGO_PKG_VERSION")).into()),
        retry: Some(RetryPolicy {
            attempts: 2,
            ..RetryPolicy::default()
        }),
        proxy,
        no_proxy,
        ..ClientConfig::default()
    })
}

pub(crate) fn public_client() -> Client {
    let proxy = std::env::var("https_proxy")
        .or_else(|_| std::env::var("HTTPS_PROXY"))
        .ok()
        .filter(|value| !value.is_empty());
    client(proxy, no_proxy_from_env())
}

pub(crate) fn routed_clients(route: &str) -> impl Iterator<Item = Client> + '_ {
    routed_clients_with(route, MAX_PAGE, Duration::from_secs(5))
}

pub(crate) fn media_clients(route: &str) -> impl Iterator<Item = Client> + '_ {
    proxies(route).map(|proxy| {
        // Media CDN edges reject the sparse default ClientHello under
        // concurrent ranges with a TLS decode alert. Use a browser profile.
        client_with(
            proxy,
            Vec::new(),
            MAX_PAGE,
            Duration::from_secs(5),
            MEDIA_RANGES,
            true,
        )
    })
}

/// The session owner resolves the route for a redirect during the initial probe.
pub(crate) struct RangeRedirect(pub String);

impl std::fmt::Display for RangeRedirect {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("publisher range HTTP 302")
    }
}

impl std::fmt::Debug for RangeRedirect {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Display::fmt(self, f)
    }
}

impl std::error::Error for RangeRedirect {}

fn cdn_redirect(origin: &str, location: &str) -> Option<RangeRedirect> {
    // Disjoint host suffixes allow one hop per URL supplied by the player API.
    fn under(address: &str, suffix: &str) -> bool {
        crate::api::library::valid_address(address)
            && url::Url::parse(address).is_ok_and(|u| {
                u.port().is_none() && u.domain().is_some_and(|host| host.ends_with(suffix))
            })
    }
    (under(origin, ".qznovelvod.com") && under(location, ".bdcgslb.com"))
        .then(|| RangeRedirect(location.to_owned()))
}

const MEDIA_HOSTS: [&str; 4] = [
    ".qznovelvod.com",
    ".fqnovelvod.com",
    ".douyinvod.com",
    ".bdcgslb.com",
];

fn trusted_media_url(url: &url::Url) -> bool {
    url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && url.port().is_none()
        && url
            .domain()
            .is_some_and(|host| MEDIA_HOSTS.iter().any(|suffix| host.ends_with(suffix)))
        && crate::api::library::valid_address(url.as_str())
}

fn media_redirect(current: &str, location: &str) -> Option<(String, bool)> {
    let base = url::Url::parse(current).ok()?;
    if !trusted_media_url(&base) {
        return None;
    }
    let target = base.join(location).ok()?;
    if !trusted_media_url(&target) || base == target {
        return None;
    }
    let cross_host = base.host_str() != target.host_str();
    Some((target.into(), cross_host))
}

#[derive(Clone, Copy)]
pub(crate) enum RangeRequest<'a> {
    Probe,
    Read {
        etag: Option<&'a str>,
        closed: &'a AtomicBool,
    },
}

/// Size probes and MP4 reads must use the same untransformed representation.
/// Report only the error category or HTTP status, never the signed URL.
pub(crate) fn request_range<T>(
    client: &Client,
    url: &str,
    range: &str,
    purpose: RangeRequest<'_>,
    consume: impl Fn(Response<Body>) -> io::Result<T>,
) -> io::Result<T> {
    // A failed range can end the decoder's entire HTTP response. Retry only
    // the missing range, never forwarding the validator to another host.
    let check_open = || {
        if let RangeRequest::Read { closed, .. } = purpose
            && closed.load(Ordering::Acquire)
        {
            return Err(io::Error::other("closed media session"));
        }
        Ok(())
    };
    let started = Instant::now();
    let mut delays = [150, 450].into_iter().map(Duration::from_millis);
    let mut current = url.to_owned();
    let mut cross_host = false;
    let mut redirects = 0;
    loop {
        check_open()?;
        let conditional =
            matches!(purpose, RangeRequest::Read { etag: Some(_), .. }) && !cross_host;
        let send = || {
            let mut request = client
                .request(&current, Method::GET)
                .header("range", format!("bytes={range}"))
                .header("cache-control", "no-store")
                .header("accept-encoding", "identity");
            if let RangeRequest::Read {
                etag: Some(tag), ..
            } = purpose
                && conditional
            {
                request = request.header("if-match", tag);
            }
            request.send()
        };
        // Courierust already retries transport failures before handing us a
        // response. Status and short-body failures share one separate budget.
        let error = match send() {
            Ok(response) => {
                check_open()?;
                let status = response.status.as_u16();
                let retry_after = response.headers.get("retry-after").is_some();
                if matches!(purpose, RangeRequest::Read { .. })
                    && !retry_after
                    && matches!(status, 301 | 302 | 303 | 307 | 308)
                    && let Some((next, changed_host)) = response
                        .headers
                        .get("location")
                        .and_then(|value| value.to_str().ok())
                        .and_then(|location| media_redirect(&current, location))
                {
                    if redirects >= 4 {
                        return Err(io::Error::new(
                            io::ErrorKind::Unsupported,
                            "publisher range redirect limit",
                        ));
                    }
                    redirects += 1;
                    cross_host |= changed_host;
                    current = next;
                    drop(response);
                    continue;
                }
                let may_retry = matches!(purpose, RangeRequest::Read { .. }) && !retry_after;
                let error = if status == 206 {
                    match consume(response) {
                        Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => error,
                        result => return result,
                    }
                } else {
                    let error = range_error(&current, &response);
                    if !matches!(status, 302 | 408 | 500 | 502 | 503 | 504) {
                        return Err(error);
                    }
                    drop(response);
                    error
                };
                if !may_retry {
                    return Err(error);
                }
                error
            }
            Err(error) => {
                let kind = match error.kind {
                    ErrorKind::Io | ErrorKind::Canceled | ErrorKind::H2(_) => {
                        io::ErrorKind::ConnectionAborted
                    }
                    ErrorKind::Timeout => io::ErrorKind::TimedOut,
                    ErrorKind::UnexpectedEof => io::ErrorKind::UnexpectedEof,
                    _ => io::ErrorKind::Other,
                };
                let error =
                    io::Error::new(kind, format!("publisher request failed ({:?})", error.kind));
                if !matches!(purpose, RangeRequest::Read { .. }) {
                    return Err(error);
                }
                error
            }
        };
        let Some(delay) = delays.next() else {
            return Err(error);
        };
        if started.elapsed() + delay >= Duration::from_secs(4) {
            return Err(error);
        }
        check_open()?;
        std::thread::sleep(delay);
    }
}

fn range_error(url: &str, response: &Response<Body>) -> io::Error {
    let status = response.status.as_u16();
    if response.headers.get("retry-after").is_some() {
        return io::Error::other("publisher range backoff");
    }
    if status == 302
        && let Some(redirect) = response
            .headers
            .get("location")
            .and_then(|value| value.to_str().ok())
            .and_then(|location| cdn_redirect(url, location))
    {
        return io::Error::other(redirect);
    }
    let kind = match status {
        404 | 410 => io::ErrorKind::NotFound,
        408 | 504 => io::ErrorKind::TimedOut,
        500 | 502 | 503 => io::ErrorKind::ResourceBusy,
        // A server returning an unusable redirect cannot serve this range.
        // Only a mirror supplied by the original model may be tried instead.
        200 | 302 | 416 => io::ErrorKind::Unsupported,
        _ => io::ErrorKind::Other,
    };
    io::Error::new(kind, format!("publisher range HTTP {status}"))
}

pub(crate) fn can_try_mirror(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::ConnectionAborted
            | io::ErrorKind::TimedOut
            | io::ErrorKind::UnexpectedEof
            | io::ErrorKind::NotFound
            | io::ErrorKind::ResourceBusy
            | io::ErrorKind::Unsupported
    )
}

pub(crate) fn routed_clients_with(
    route: &str,
    max_body: usize,
    read_timeout: Duration,
) -> impl Iterator<Item = Client> + '_ {
    proxies(route).map(move |proxy| {
        client_with(
            proxy,
            Vec::new(),
            max_body,
            read_timeout,
            DEFAULT_CONNECTIONS,
            false,
        )
    })
}

fn proxies(route: &str) -> impl Iterator<Item = Option<String>> + '_ {
    route
        .split(';')
        .map(str::trim)
        .filter_map(|entry| match entry {
            "DIRECT" => Some(None),
            entry => Some(Some(format!("http://{}", entry.strip_prefix("PROXY ")?))),
        })
}

struct ApiClient {
    proxy: Option<String>,
    max_body: usize,
    created: Instant,
    client: Client,
}

/// Reuse transports only for the fixed API origin. Each request still resolves
/// its route and supplies its own headers. Never cache proxy credentials.
pub(crate) fn api_clients(route: &str, max_body: usize) -> impl Iterator<Item = Client> + '_ {
    static CLIENTS: Mutex<Vec<ApiClient>> = Mutex::new(Vec::new());
    proxies(route).map(move |proxy| {
        let build = || {
            client_with(
                proxy.clone(),
                Vec::new(),
                max_body,
                Duration::from_secs(12),
                DEFAULT_CONNECTIONS,
                false,
            )
        };
        if proxy.as_deref().is_some_and(|p| p.contains('@')) {
            return build();
        }
        let Ok(mut slots) = CLIENTS.lock() else {
            return build();
        };
        slots.retain(|slot| slot.created.elapsed() < Duration::from_secs(30));
        if let Some(slot) = slots
            .iter()
            .find(|s| s.proxy == proxy && s.max_body == max_body)
        {
            return slot.client.clone();
        }
        if slots.len() >= 4 {
            slots.remove(0);
        }
        let client = build();
        slots.push(ApiClient {
            proxy,
            max_body,
            created: Instant::now(),
            client: client.clone(),
        });
        client
    })
}

pub(crate) fn read_publisher_text(
    url: &str,
    accept: &str,
    limit: usize,
    route: &str,
) -> Result<String, String> {
    let mut last_error = "no supported system proxy route".into();
    for client in routed_clients(route) {
        let get = || {
            client
                .request(url, Method::GET)
                .header("accept", accept)
                .header("cache-control", "no-store")
                .send()
        };
        let response = match get() {
            Ok(response)
                if matches!(response.status.as_u16(), 404 | 502 | 503 | 504)
                    && response.headers.get("retry-after").is_none() =>
            {
                drop(response);
                std::thread::sleep(Duration::from_secs(1));
                get()
            }
            other => other,
        };
        match response {
            Ok(response) => return text_body(response, limit),
            Err(error) => last_error = format!("request failed ({:?})", error.kind),
        }
    }
    Err(last_error)
}

pub(crate) fn read_text(client: &Client, url: &str, limit: usize) -> Result<String, String> {
    let result = client
        .request(url, Method::GET)
        .header("accept", "text/html")
        .send()
        .map_err(|error| format!("request failed ({:?})", error.kind))?;
    text_body(result, limit)
}

fn text_body(result: Response<Body>, limit: usize) -> Result<String, String> {
    let status = result.status.as_u16();
    if status != 200 {
        return Err(format!("HTTP {status}"));
    }
    let body = result
        .body
        .collect_limited(limit)
        .map_err(|_| "invalid or oversized response body")?;
    body.to_str()
        .map(str::to_owned)
        .map_err(|_| "response UTF-8".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    #[test]
    fn cdn_dispatch_is_one_way_and_redacts_signed_addresses() {
        let origin = "https://v5-reading-video.qznovelvod.com/file";
        let location = "https://NODE.bdcgslb.com/media?signature=secret";
        let dispatch = cdn_redirect(origin, location).unwrap();
        assert_eq!(dispatch.0, location);
        let error = io::Error::other(dispatch);
        assert!(!can_try_mirror(&error));
        assert!(!format!("{error} {error:?}").contains("secret"));
        assert_eq!(error.downcast::<RangeRedirect>().unwrap().0, location);
        assert!(cdn_redirect(location, location).is_none());
        assert!(cdn_redirect("https://fakeqznovelvod.com/file", location).is_none());
        for invalid in [
            "http://node.bdcgslb.com/file",
            "https://127.0.0.1/file",
            "https://node.bdcgslb.com.evil.example/file",
            "https://untrusted@node.bdcgslb.com/file",
            "https://node.bdcgslb.com:8080/file",
            "//node.bdcgslb.com/file",
        ] {
            assert!(cdn_redirect(origin, invalid).is_none());
        }
    }

    #[test]
    fn media_redirects_stay_on_trusted_https_cdns() {
        let origin = "https://v5-reading-video.qznovelvod.com/file?signature=one";
        let target = "https://node.bdcgslb.com/media?signature=two";
        assert_eq!(media_redirect(origin, target), Some((target.into(), true)));
        assert!(!media_redirect(origin, "/chunk").unwrap().1);
        assert!(media_redirect(origin, origin).is_none());
        assert_eq!(
            media_redirect(origin, "//node.bdcgslb.com/media"),
            Some(("https://node.bdcgslb.com/media".into(), true))
        );
        assert!(media_redirect("https://v5.fqnovelvod.com/a", target).is_some());
        assert!(media_redirect("https://v5.douyinvod.com/a", target).is_some());
        for invalid in [
            "http://node.bdcgslb.com/media",
            "https://127.0.0.1/media",
            "https://node.bdcgslb.com.evil.example/media",
            "https://node.bdcgslb.com:8443/media",
            "https://user@node.bdcgslb.com/media",
            "https://example.org/media",
            "javascript:alert(1)",
        ] {
            assert!(media_redirect(origin, invalid).is_none(), "{invalid}");
            assert!(media_redirect(invalid, target).is_none(), "{invalid}");
        }
    }

    #[test]
    fn a_dropped_read_connection_uses_the_bounded_range_retry_budget() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            for index in 0..4 {
                let (mut socket, _) = listener.accept().unwrap();
                if index < 3 {
                    continue;
                }
                socket
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let mut buffer = [0u8; 1024];
                let _ = std::io::Read::read(&mut socket, &mut buffer);
                socket
                    .write_all(
                        b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 4-7/8\r\nContent-Length: 4\r\nConnection: close\r\n\r\nabcd",
                    )
                    .unwrap();
            }
        });
        let client = media_clients("DIRECT").next().unwrap();
        let closed = AtomicBool::new(false);
        let result = request_range(
            &client,
            &format!("{origin}/movie"),
            "4-7",
            RangeRequest::Read {
                etag: Some("\"v1\""),
                closed: &closed,
            },
            |response| Ok(response.status.as_u16()),
        )
        .unwrap();
        assert_eq!(result, 206);
        server.join().unwrap();
    }

    #[test]
    fn range_failover_respects_access_and_retry_after() {
        use courierust::courierust_http::request::Request;
        use courierust::courierust_server::Server;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let origin = format!("http://{}", server.local_addr().unwrap());
        let server = server
            .serve_background(|req: Request<Body>| {
                let status = match req.uri.path() {
                    "/redirect" | "/delayed-redirect" => 302,
                    "/denied" => 403,
                    "/limited" => 429,
                    "/missing" => 404,
                    _ => 503,
                };
                let mut response = Response::with_status(status.into());
                if status == 302 {
                    response.headers.insert(
                        "location".into(),
                        "https://example.invalid/file?secret=value".into(),
                    );
                }
                if matches!(req.uri.path(), "/later" | "/delayed-redirect") {
                    response.headers.insert("retry-after".into(), "20".into());
                }
                response
            })
            .unwrap();
        let client = routed_clients("DIRECT").next().unwrap();
        for (path, retry) in [
            ("denied", false),
            ("limited", false),
            ("later", false),
            ("missing", true),
            ("redirect", true),
            ("delayed-redirect", false),
            ("overloaded", true),
        ] {
            let url = format!("{origin}/{path}?secret=redacted");
            let error = request_range(&client, &url, "0-0", RangeRequest::Probe, Ok)
                .err()
                .unwrap();
            if path == "redirect" {
                assert_eq!(error.to_string(), "publisher range HTTP 302");
            }
            if matches!(path, "delayed-redirect" | "later") {
                assert_eq!(error.to_string(), "publisher range backoff");
            }
            assert_eq!(can_try_mirror(&error), retry, "{path}");
            assert!(!error.to_string().contains("secret"));
        }
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn a_transient_dispatch_retries_only_the_original_media_range() {
        use courierust::courierust_http::request::Request;
        use courierust::courierust_server::Server;
        use std::sync::Arc;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let origin = format!("http://{}", server.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let seen = Arc::clone(&requests);
        let closed = Arc::new(AtomicBool::new(false));
        let cancel = Arc::clone(&closed);
        let server = server
            .serve_background(move |req: Request<Body>| {
                let mut log = seen.lock().unwrap();
                let path = req.uri.path();
                log.push(path.to_owned());
                assert_eq!(
                    req.headers.get("range").unwrap().to_str().unwrap(),
                    "bytes=64-95"
                );
                assert_eq!(
                    req.headers.get("if-match").map(|h| h.to_str().unwrap()),
                    (path != "/untagged").then_some("\"movie\"")
                );
                let attempt = log.iter().filter(|p| *p == path).count();
                if (path == "/movie" && attempt == 2) || (path == "/untagged" && attempt == 3) {
                    return Response::with_status(206.into());
                }
                let mut reply = Response::with_status(302.into());
                reply.headers.insert("location".into(), "/other".into());
                if path == "/later" {
                    reply.headers.insert("retry-after".into(), "30".into());
                } else if path == "/cancel" {
                    cancel.store(true, Ordering::Release);
                }
                reply
            })
            .unwrap();
        let client = routed_clients("DIRECT").next().unwrap();
        let get = |path| {
            request_range(
                &client,
                &format!("{origin}/{path}"),
                "64-95",
                RangeRequest::Read {
                    etag: (path != "untagged").then_some("\"movie\""),
                    closed: &closed,
                },
                Ok,
            )
        };
        assert_eq!(get("movie").unwrap().status.as_u16(), 206);
        assert_eq!(get("untagged").unwrap().status.as_u16(), 206);
        assert!(get("persistent").is_err());
        assert!(get("later").is_err());
        assert!(get("cancel").is_err());
        assert!(get("already-closed").is_err());
        assert_eq!(
            *requests.lock().unwrap(),
            [
                "/movie",
                "/movie",
                "/untagged",
                "/untagged",
                "/untagged",
                "/persistent",
                "/persistent",
                "/persistent",
                "/later",
                "/cancel"
            ]
        );
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn transient_range_errors_recover_without_retrying_denials_or_probes() {
        use courierust::courierust_http::request::Request;
        use courierust::courierust_server::Server;
        use std::sync::Arc;
        let server = Server::bind("127.0.0.1:0").unwrap();
        let origin = format!("http://{}", server.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let log = requests.clone();
        let server = server
            .serve_background(move |req: Request<Body>| {
                let mut seen = log.lock().unwrap();
                let path = req.uri.path();
                let repeated = seen.iter().any(|entry| entry == path);
                seen.push(path.to_owned());
                assert_eq!(
                    req.headers.get("range").unwrap().to_str().unwrap(),
                    "bytes=4-7"
                );
                if path != "/probe" {
                    assert_eq!(
                        req.headers.get("if-match").unwrap().to_str().unwrap(),
                        "\"v1\""
                    );
                }
                let status = match path {
                    "/limit" => 429,
                    "/denied" => 403,
                    "/down" | "/later" | "/probe" => 503,
                    _ if repeated => 206,
                    _ => path[1..].parse::<u16>().unwrap(),
                };
                let mut response = Response::with_status(status.into());
                if path == "/later" {
                    response.headers.insert("retry-after".into(), "30".into());
                }
                response
            })
            .unwrap();
        let client = media_clients("DIRECT").next().unwrap();
        let closed = AtomicBool::new(false);
        for (path, count, success) in [
            ("/408", 2, true),
            ("/500", 2, true),
            ("/502", 2, true),
            ("/503", 2, true),
            ("/504", 2, true),
            ("/down", 3, false),
            ("/limit", 1, false),
            ("/denied", 1, false),
            ("/later", 1, false),
            ("/probe", 1, false),
        ] {
            let purpose = if path == "/probe" {
                RangeRequest::Probe
            } else {
                RangeRequest::Read {
                    etag: Some("\"v1\""),
                    closed: &closed,
                }
            };
            let result = request_range(&client, &format!("{origin}{path}"), "4-7", purpose, Ok);
            assert_eq!(result.is_ok(), success, "{path}");
            assert_eq!(
                requests
                    .lock()
                    .unwrap()
                    .iter()
                    .filter(|p| *p == path)
                    .count(),
                count,
                "{path}"
            );
        }
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn publisher_recovers_from_a_temporary_404() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/episode-17", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            for status in ["404 Not Found", "200 OK"] {
                let (mut stream, _) = listener.accept().unwrap();
                let mut lines = BufReader::new(&stream).lines();
                assert_eq!(lines.next().unwrap().unwrap(), "GET /episode-17 HTTP/1.1");
                for line in lines {
                    if line.unwrap().is_empty() {
                        break;
                    }
                }
                write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Length: 4\r\nConnection: close\r\n\r\npage"
                )
                .unwrap();
            }
        });
        assert_eq!(
            read_publisher_text(&url, "text/html", 1024, "DIRECT").unwrap(),
            "page"
        );
        server.join().unwrap();
    }
}
