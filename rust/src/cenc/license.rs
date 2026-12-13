use crate::{api::library::valid_address, http::routed_clients};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use courierust::courierust_http::method::Method;
use nextjson::{NsonDeserialize, NsonSerialize};
use std::{collections::HashMap, io};
use zeroize::Zeroizing;

pub(crate) type KeyId = [u8; 16];
pub(crate) type Secret = Zeroizing<[u8; 16]>;
pub(crate) type KeySet = HashMap<KeyId, Secret>;
const MAX_LICENSE: usize = 16 * 1024;

// Existing FFI callers can also supply an in-memory hexadecimal key map.
pub(super) fn from_hex(json: &str) -> io::Result<KeySet> {
    if json.len() > MAX_LICENSE {
        return Err(io::Error::other("CENC key map too large"));
    }
    let doc: nextjson::Value =
        nextjson::from_str(json).map_err(|_| io::Error::other("invalid CENC key map"))?;
    let mut keys = KeySet::new();
    for (id, value) in doc
        .as_object()
        .ok_or(io::Error::other("expected CENC key map"))?
        .iter()
    {
        let mut kid = KeyId::default();
        let mut key = Secret::default();
        hex::decode_to_slice(id, &mut kid).map_err(|_| io::Error::other("invalid CENC KID"))?;
        let text = value
            .as_str()
            .ok_or(io::Error::other("invalid content key"))?;
        hex::decode_to_slice(text, &mut *key)
            .map_err(|_| io::Error::other("invalid AES-128 key"))?;
        if keys.insert(kid, key).is_some() {
            return Err(io::Error::other("duplicate CENC KID"));
        }
    }
    Ok(keys)
}

#[derive(NsonSerialize)]
struct Challenge {
    kids: Vec<String>,
    #[nextjson(rename = "type")]
    session_type: &'static str,
}

#[derive(NsonDeserialize)]
struct License<'a> {
    #[nextjson(borrow)]
    keys: Vec<Jwk<'a>>,
    #[nextjson(rename = "type", borrow)]
    session_type: Option<&'a str>,
}

#[derive(NsonDeserialize)]
struct Jwk<'a> {
    #[nextjson(borrow)]
    kty: &'a str,
    #[nextjson(borrow)]
    kid: &'a str,
    #[nextjson(borrow)]
    k: &'a str,
}

fn decode(value: &str, dest: &mut [u8; 16]) -> io::Result<()> {
    if value.len() != 22 || URL_SAFE_NO_PAD.decode_slice(value, dest) != Ok(16) {
        return Err(io::Error::other(
            "invalid base64url AES-128 value in license",
        ));
    }
    Ok(())
}

fn parse(bytes: &[u8], ids: &[KeyId]) -> io::Result<KeySet> {
    let license: License =
        nextjson::nextdecode(bytes).map_err(|_| io::Error::other("invalid Clear Key response"))?;
    if license.session_type.is_some_and(|ty| ty != "temporary") || license.keys.len() != ids.len() {
        return Err(io::Error::other(
            "unexpected Clear Key session type or key count",
        ));
    }
    let mut keys = KeySet::with_capacity(ids.len());
    for jwk in license.keys {
        let mut id = KeyId::default();
        decode(jwk.kid, &mut id)?;
        if jwk.kty != "oct" || !ids.contains(&id) || keys.contains_key(&id) {
            return Err(io::Error::other(
                "unexpected Clear Key identifier or key type",
            ));
        }
        let mut key = Secret::default();
        decode(jwk.k, &mut key)?;
        keys.insert(id, key);
    }
    Ok(keys)
}

pub(super) fn acquire(url: &str, route: &str, ids: &[KeyId]) -> io::Result<KeySet> {
    if !valid_address(url) {
        return Err(io::Error::other("expected a publisher HTTPS license URL"));
    }
    post(url, route, ids)
}

fn post(url: &str, route: &str, ids: &[KeyId]) -> io::Result<KeySet> {
    let challenge = nextjson::to_string(&Challenge {
        kids: ids.iter().map(|kid| URL_SAFE_NO_PAD.encode(kid)).collect(),
        session_type: "temporary",
    })
    .map_err(|_| io::Error::other("Clear Key request encoding failed"))?;
    for client in routed_clients(route) {
        let Ok(response) = client
            .request(url, Method::POST)
            .header("content-type", "application/json")
            .header("accept", "application/json")
            .header("cache-control", "no-store")
            .body(challenge.clone())
            .send()
        else {
            continue;
        };
        let status = response.status.as_u16();
        if status != 200 {
            if matches!(status, 429 | 500..=599) {
                continue;
            }
            return Err(io::Error::other(format!("publisher license HTTP {status}")));
        }
        let body = response
            .body
            .collect_limited(MAX_LICENSE)
            .map_err(|_| io::Error::other("Clear Key response exceeds limit"))?;
        return parse(&Zeroizing::new(body.into_vec()), ids);
    }
    Err(io::Error::other("publisher license request failed"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{cenc::source::Source, mp4::Movie};
    use courierust::courierust_body::Body;
    use courierust::courierust_http::{request::Request, response::Response};
    use courierust::courierust_server::Server;

    const RESPONSE: &str = r#"{"keys":[{"kty":"oct","kid":"EBESExQVFhcYGRobHB0eHw","k":"AAECAwQFBgcICQoLDA0ODw"}],"type":"temporary"}"#;

    #[test]
    fn both_tracks_share_a_temporary_license_requested_by_kid() {
        let fixture = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/data/cenc-av.mp4");
        let size = include_bytes!("../../tests/data/cenc-av.mp4").len();
        let server = Server::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/license", server.local_addr().unwrap());
        let server = server
            .serve_background(|req: Request<Body>| {
                assert_eq!(req.method, Method::POST);
                assert_eq!(req.uri.path(), "/license");
                assert_eq!(
                    req.headers.get("cache-control").unwrap().to_str().unwrap(),
                    "no-store"
                );
                let challenge = req.body.collect().unwrap();
                let json: nextjson::Value = nextjson::nextdecode(&challenge).unwrap();
                let expected: nextjson::Value =
                    nextjson::from_str(r#"{"kids":["EBESExQVFhcYGRobHB0eHw"],"type":"temporary"}"#)
                        .unwrap();
                assert_eq!(json, expected);
                let mut reply = Response::with_status(200.into());
                reply.body = RESPONSE.into();
                reply
            })
            .unwrap();
        let source = Source::open(fixture.into(), size, "DIRECT").unwrap();
        let movie = Movie::open(source, size, |ids| post(&url, "DIRECT", ids)).unwrap();
        let mut tail = [0; 16];
        movie.read(size - tail.len(), &mut tail).unwrap();
        assert_ne!(
            tail,
            include_bytes!("../../tests/data/cenc-av.mp4")[size - tail.len()..]
        );
        server.stop();
        server.join().unwrap();
    }

    #[test]
    fn rejects_unrequested_keys_and_persistent_sessions() {
        let mut kid = KeyId::default();
        decode("EBESExQVFhcYGRobHB0eHw", &mut kid).unwrap();
        assert!(parse(RESPONSE.as_bytes(), &[KeyId::default()]).is_err());
        for invalid in [
            RESPONSE.replace("temporary", "persistent-license"),
            RESPONSE.replace("oct", "RSA"),
            RESPONSE.replace("DA0ODw", "DA0ODw=="),
        ] {
            assert!(parse(invalid.as_bytes(), &[kid]).is_err());
        }
        assert!(acquire("http://publisher.example/license", "DIRECT", &[kid]).is_err());
    }
}
