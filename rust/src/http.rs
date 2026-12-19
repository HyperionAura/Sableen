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
pub(crate) const MEDIA_RANGES: usize = 8;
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
    )
}

fn client_with(
    proxy: Option<String>,
    no_proxy: Vec<String>,
    max_body: usize,
    read_timeout: Duration,
    max_connections_per_host: usize,
) -> Client {
    Client::with_config(ClientConfig {
        tls: Some(TlsSettings {
            roots: ROOTS.clone(),
            ..TlsSettings::default()
        }),
        connect_timeout: Some(Duration::from_secs(4)),
        handshake_timeout: Some(Duration::from_secs(5)),
        read_timeout: Some(read_timeout),
        max_connections_per_host,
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
        client_with(
            proxy,
            Vec::new(),
            MAX_PAGE,
            Duration::from_secs(5),
            MEDIA_RANGES,
        )
    })
}

/// Only the Hongguo session owner may start a new request to this address.
/// Range readers never follow redirects or forward an ETag between hosts.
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
pub(crate) fn request_range(
    client: &Client,
    url: &str,
    range: &str,
    purpose: RangeRequest<'_>,
) -> io::Result<Response<Body>> {
    let send = || {
        let mut request = client
            .request(url, Method::GET)
            .header("range", format!("bytes={range}"))
            .header("cache-control", "no-store")
            .header("accept-encoding", "identity");
        if let RangeRequest::Read {
            etag: Some(tag), ..
        } = purpose
        {
            request = request.header("if-match", tag);
        }
        request.send()
    };
    // Allow a transient CDN dispatch to settle. Never send a range or its
    // validator to a new host after the player has started consuming bytes.
    let check_open = || {
        if let RangeRequest::Read { closed, .. } = purpose
            && closed.load(Ordering::Acquire)
        {
            return Err(io::Error::other("closed media session"));
        }
        Ok(())
    };
    check_open()?;
    let mut result = send();
    if matches!(purpose, RangeRequest::Read { .. }) {
        for delay in [150, 450] {
            check_open()?;
            let Ok(response) = &result else { break };
            if response.status.as_u16() != 302 || response.headers.get("retry-after").is_some() {
                break;
            }
            drop(result);
            std::thread::sleep(Duration::from_millis(delay));
            check_open()?;
            result = send();
        }
    }
    let response = result.map_err(|error| {
        let kind = match error.kind {
            ErrorKind::Io | ErrorKind::Canceled | ErrorKind::H2(_) => {
                io::ErrorKind::ConnectionAborted
            }
            ErrorKind::Timeout => io::ErrorKind::TimedOut,
            ErrorKind::UnexpectedEof => io::ErrorKind::UnexpectedEof,
            _ => io::ErrorKind::Other,
        };
        io::Error::new(kind, format!("publisher request failed ({:?})", error.kind))
    })?;
    let status = response.status.as_u16();
    if status != 206 {
        if status == 302
            && response.headers.get("retry-after").is_none()
            && let Some(redirect) = response
                .headers
                .get("location")
                .and_then(|value| value.to_str().ok())
                .and_then(|location| cdn_redirect(url, location))
        {
            return Err(io::Error::other(redirect));
        }
        let kind = match status {
            _ if response.headers.get("retry-after").is_some() => io::ErrorKind::Other,
            404 | 410 => io::ErrorKind::NotFound,
            408 | 504 => io::ErrorKind::TimedOut,
            500 | 502 | 503 => io::ErrorKind::ResourceBusy,
            // A server returning an unusable redirect cannot serve this range.
            // Only a mirror supplied by the original model may be tried instead.
            200 | 302 | 416 => io::ErrorKind::Unsupported,
            _ => io::ErrorKind::Other,
        };
        return Err(io::Error::new(
            kind,
            format!("publisher range HTTP {status}"),
        ));
    }
    Ok(response)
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
            let error = request_range(&client, &url, "0-0", RangeRequest::Probe)
                .err()
                .unwrap();
            if path.ends_with("redirect") {
                assert_eq!(error.to_string(), "publisher range HTTP 302");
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
