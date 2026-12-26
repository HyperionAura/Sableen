use courierust::courierust_body::Body;
use courierust::courierust_http::response::Response;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

const DEFAULT_DELAY: Duration = Duration::from_secs(60);
const PLAYBACK_DELAY: Duration = Duration::from_secs(5);
const MAX_DEVICE_ENTRIES: usize = 16;

pub(super) struct Cooldown(Mutex<Option<(Instant, Duration)>>);

impl Cooldown {
    pub(super) const fn new() -> Self {
        Self(Mutex::new(None))
    }

    pub(super) fn check(&self) -> Result<(), String> {
        let mut state = self
            .0
            .lock()
            .map_err(|_| "Hongguo cooldown lock poisoned")?;
        if let Some(remaining) = remaining(*state, Instant::now()) {
            return Err(cooldown_error(remaining));
        }
        *state = None;
        Ok(())
    }

    pub(super) fn open(&self) -> Result<(), String> {
        self.extend(DEFAULT_DELAY)
    }

    /// Stop at the response that requested backoff, including on multi-proxy routes.
    pub(super) fn check_response(&self, response: &Response<Body>) -> Result<(), String> {
        let Some(delay) = response_delay(response, DEFAULT_DELAY) else {
            return Ok(());
        };
        self.extend(delay)?;
        Err(cooldown_status(response, delay))
    }

    fn extend(&self, delay: Duration) -> Result<(), String> {
        let mut state = self
            .0
            .lock()
            .map_err(|_| "Hongguo cooldown lock poisoned")?;
        let now = Instant::now();
        if remaining(*state, now).is_none_or(|left| delay > left) {
            *state = Some((now, delay));
        }
        Ok(())
    }

    #[cfg(test)]
    pub(super) fn reset(&self) {
        *self.0.lock().unwrap() = None;
    }
}

/// Playback limits belong to the installation that hit them. A rotated guest
/// gets a fresh key, so the previous device's cooldown cannot block the retry.
pub(super) struct DeviceCooldown(Mutex<Option<HashMap<String, (Instant, Duration)>>>);

impl DeviceCooldown {
    pub(super) const fn new() -> Self {
        Self(Mutex::new(None))
    }

    pub(super) fn check(&self, key: &str) -> Result<(), String> {
        let mut guard = self
            .0
            .lock()
            .map_err(|_| "Hongguo cooldown lock poisoned")?;
        let Some(entries) = guard.as_mut() else {
            return Ok(());
        };
        let Some(&(started, delay)) = entries.get(key) else {
            return Ok(());
        };
        match remaining(Some((started, delay)), Instant::now()) {
            Some(left) => Err(cooldown_error(left)),
            None => {
                entries.remove(key);
                Ok(())
            }
        }
    }

    pub(super) fn open(&self, key: &str) -> Result<(), String> {
        self.extend(key, PLAYBACK_DELAY).map(|_| ())
    }

    pub(super) fn open_error(&self, key: &str) -> Result<String, String> {
        // A concurrent request may already have received a longer Retry-After.
        // Report that wait without attributing it to an empty response.
        let delay = self.extend(key, PLAYBACK_DELAY)?;
        if delay > PLAYBACK_DELAY {
            return Ok(cooldown_error(delay));
        }
        Ok(format!(
            "{} (empty playback response)",
            cooldown_error(delay)
        ))
    }

    pub(super) fn check_response(
        &self,
        key: &str,
        response: &Response<Body>,
    ) -> Result<(), String> {
        let delay = response_delay(response, PLAYBACK_DELAY)
            .map(|delay| self.extend(key, delay))
            .transpose()?;
        // Honor Retry-After for subsequent lookups without scheduling an
        // automatic retry of a request that was explicitly denied.
        let status = response.status.as_u16();
        if matches!(status, 401 | 403) {
            return Err(format!("Hongguo playback HTTP {status}"));
        }
        match delay {
            Some(delay) => Err(cooldown_status(response, delay)),
            None => Ok(()),
        }
    }

    fn extend(&self, key: &str, delay: Duration) -> Result<Duration, String> {
        let mut guard = self
            .0
            .lock()
            .map_err(|_| "Hongguo cooldown lock poisoned")?;
        let entries = guard.get_or_insert_with(HashMap::new);
        let now = Instant::now();
        entries.retain(|_, (started, delay)| remaining(Some((*started, *delay)), now).is_some());
        if entries.len() >= MAX_DEVICE_ENTRIES && !entries.contains_key(key) {
            let evict = entries
                .iter()
                .min_by_key(|(_, (started, delay))| remaining(Some((*started, *delay)), now))
                .map(|(key, _)| key.clone());
            if let Some(evict) = evict {
                entries.remove(&evict);
            }
        }
        if let Some(left) = remaining(entries.get(key).copied(), now)
            && left >= delay
        {
            return Ok(left);
        }
        entries.insert(key.to_owned(), (now, delay));
        Ok(delay)
    }

    #[cfg(test)]
    pub(super) fn reset(&self) {
        *self.0.lock().unwrap() = None;
    }
}

fn cooldown_error(remaining: Duration) -> String {
    let seconds = remaining
        .as_secs()
        .saturating_add(u64::from(remaining.subsec_nanos() != 0));
    format!("RATE_LIMIT_COOLDOWN: retry in {seconds} seconds")
}

fn cooldown_status(response: &Response<Body>, delay: Duration) -> String {
    format!(
        "{} (HTTP {})",
        cooldown_error(delay),
        response.status.as_u16()
    )
}

fn response_delay(response: &Response<Body>, fallback: Duration) -> Option<Duration> {
    let status = response.status.as_u16();
    let retry = response.headers.get("retry-after");
    if status != 429 && (status < 400 || retry.is_none()) {
        return None;
    }
    let now = SystemTime::now();
    Some(
        retry
            .and_then(|header| header.to_str().ok())
            .and_then(|value| retry_delay(value.trim(), now))
            .unwrap_or(fallback)
            .max(fallback),
    )
}

fn remaining(state: Option<(Instant, Duration)>, now: Instant) -> Option<Duration> {
    let (start, delay) = state?;
    delay
        .checked_sub(now.saturating_duration_since(start))
        .filter(|left| !left.is_zero())
}

fn retry_delay(value: &str, now: SystemTime) -> Option<Duration> {
    value.parse().ok().map(Duration::from_secs).or_else(|| {
        let date = httpdate::parse_http_date(value).ok()?;
        date.duration_since(now).ok()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limit_stops_requests_and_reset_releases_test_state() {
        let cooldown = Cooldown::new();
        let mut response = Response::with_status(429.into());
        response.headers.insert("retry-after".into(), "120".into());
        assert!(cooldown.check_response(&response).is_err());
        assert!(
            cooldown
                .check()
                .unwrap_err()
                .starts_with("RATE_LIMIT_COOLDOWN")
        );
        cooldown.open().unwrap();
        let state = *cooldown.0.lock().unwrap();
        let start = state.unwrap().0;
        assert_eq!(remaining(state, start), Some(Duration::from_secs(120)));
        assert_eq!(remaining(state, start + Duration::from_secs(120)), None);
        cooldown.reset();
        assert!(cooldown.check().is_ok());
    }

    #[test]
    fn playback_waits_five_seconds_without_shortening_server_backoff() {
        let cooldown = DeviceCooldown::new();
        assert_eq!(
            cooldown.open_error("a").unwrap(),
            "RATE_LIMIT_COOLDOWN: retry in 5 seconds (empty playback response)"
        );
        let state = cooldown.0.lock().unwrap().as_ref().unwrap()["a"];
        assert_eq!(
            remaining(Some(state), state.0 + Duration::from_secs(5)),
            None
        );
        let mut response = Response::with_status(429.into());
        assert_eq!(
            response_delay(&response, DEFAULT_DELAY),
            Some(DEFAULT_DELAY)
        );
        assert_eq!(
            cooldown.check_response("b", &response).unwrap_err(),
            "RATE_LIMIT_COOLDOWN: retry in 5 seconds (HTTP 429)"
        );
        for seconds in [8, 60, 180] {
            response
                .headers
                .insert("retry-after".into(), seconds.to_string().into());
            assert_eq!(
                cooldown.check_response("a", &response).unwrap_err(),
                format!("RATE_LIMIT_COOLDOWN: retry in {seconds} seconds (HTTP 429)")
            );
            assert_eq!(
                cooldown.open_error("a").unwrap(),
                format!("RATE_LIMIT_COOLDOWN: retry in {seconds} seconds")
            );
        }
    }

    #[test]
    fn device_cooldown_isolates_rotated_installations() {
        let cooldown = DeviceCooldown::new();
        let mut response = Response::with_status(429.into());
        response.headers.insert("retry-after".into(), "120".into());
        assert_eq!(
            cooldown.check_response("device-a", &response).unwrap_err(),
            "RATE_LIMIT_COOLDOWN: retry in 120 seconds (HTTP 429)"
        );
        assert!(
            cooldown
                .check("device-a")
                .unwrap_err()
                .starts_with("RATE_LIMIT_COOLDOWN")
        );
        assert!(cooldown.check("device-b").is_ok());
        cooldown.open("device-b").unwrap();
        assert!(cooldown.check("device-b").is_err());
        assert!(cooldown.check("device-a").is_err());
        cooldown.reset();
        assert!(cooldown.check("device-a").is_ok());
        assert!(cooldown.check("device-b").is_ok());
    }

    #[test]
    fn denial_stays_terminal_even_with_retry_after() {
        for status in [401_u16, 403] {
            let cooldown = DeviceCooldown::new();
            let mut response = Response::with_status(status.into());
            let denied = format!("Hongguo playback HTTP {status}");
            assert_eq!(cooldown.check_response("a", &response).unwrap_err(), denied);
            assert!(cooldown.check("a").is_ok());
            response.headers.insert("retry-after".into(), "180".into());
            assert_eq!(cooldown.check_response("a", &response).unwrap_err(), denied);
            assert!(cooldown.check("a").is_err());
            assert!(cooldown.check("b").is_ok());
        }
    }

    #[test]
    fn device_cooldown_bounds_expired_and_active_entries() {
        let cooldown = DeviceCooldown::new();
        for index in 0..(MAX_DEVICE_ENTRIES + 4) {
            cooldown.open(&format!("device-{index}")).unwrap();
        }
        let guard = cooldown.0.lock().unwrap();
        let entries = guard.as_ref().unwrap();
        assert_eq!(entries.len(), MAX_DEVICE_ENTRIES);
        assert!(entries.contains_key(&format!("device-{}", MAX_DEVICE_ENTRIES + 3)));
        assert!(!entries.contains_key("device-0"));
    }

    #[test]
    fn retry_after_accepts_http_dates_and_ordinary_failures_can_fall_back() {
        let cooldown = Cooldown::new();
        let mut response = Response::with_status(503.into());
        assert!(cooldown.check_response(&response).is_ok());
        response
            .headers
            .insert("retry-after".into(), "invalid".into());
        assert!(cooldown.check_response(&response).is_err());
        assert_eq!(cooldown.0.lock().unwrap().unwrap().1, DEFAULT_DELAY);

        let now = httpdate::parse_http_date("Thu, 17 Dec 2026 00:00:00 GMT").unwrap();
        assert_eq!(
            retry_delay("Thu, 17 Dec 2026 00:02:00 GMT", now),
            Some(Duration::from_secs(120))
        );
    }
}
