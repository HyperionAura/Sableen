use super::library::valid_address;
use nextjson::{NsonDeserialize, NsonSerialize};
use std::collections::HashSet;

const MAX_RESPONSE: usize = 2 << 20;
const MAX_TITLES: usize = 200;
const MAX_CAST: usize = 50;
const MAX_EPISODES: u32 = 2000;

#[derive(Clone, Debug, NsonDeserialize, NsonSerialize)]
pub struct PublicTitle {
    pub id: String,
    pub title: String,
    pub tags: Vec<String>,
    pub cover: Option<String>,
    #[nextjson(default)]
    pub description: Option<String>,
    pub episode_count: Option<u32>,
    pub guest_keys: Vec<String>,
    pub comic: bool,
}

#[derive(Clone, Debug, NsonDeserialize, NsonSerialize)]
pub struct PublicCharts {
    pub updated: u32,
    pub titles: Vec<PublicTitle>,
}

#[derive(Clone, Debug, NsonDeserialize, NsonSerialize)]
pub struct PublicSearch {
    pub query: String,
    pub page: u32,
    pub total: u32,
    pub pages: u32,
    pub has_more: bool,
    pub titles: Vec<PublicTitle>,
}

#[derive(NsonDeserialize, NsonSerialize)]
pub struct PublicCastMember {
    pub id: String,
    pub name: String,
    pub role: String,
}

fn valid_credit(member: &PublicCastMember) -> bool {
    valid_id(&member.id)
        && !member.name.trim().is_empty()
        && member.name.len() <= 144
        && member.role.len() <= 240
        && !member
            .name
            .chars()
            .chain(member.role.chars())
            .any(char::is_control)
}

pub fn decode_public_cast(json: String) -> Result<Vec<PublicCastMember>, String> {
    if json.len() > 32 << 10 {
        return Err("public cast size".into());
    }
    let cast: Vec<PublicCastMember> = nextjson::from_str(&json).map_err(|_| "public cast JSON")?;
    let mut ids = HashSet::new();
    if cast.len() > MAX_CAST
        || !cast
            .iter()
            .all(|entry| valid_credit(entry) && ids.insert(entry.id.as_str()))
    {
        return Err("public cast entries".into());
    }
    Ok(cast)
}

fn valid_id(value: &str) -> bool {
    !value.is_empty() && value.len() <= 30 && value.bytes().all(|b| b.is_ascii_digit())
}

fn valid_key(value: &str) -> bool {
    value == "first"
        || valid_id(value)
        || value.strip_prefix("v1_").is_some_and(|suffix| {
            (8..=128).contains(&suffix.len())
                && suffix
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        })
}

fn valid_title(title: &PublicTitle) -> bool {
    let mut episode_keys = HashSet::new();
    valid_id(&title.id)
        && !title.title.trim().is_empty()
        && title.title.len() <= 384
        && !title.title.chars().any(char::is_control)
        && title.tags.len() <= 12
        && title.tags.iter().all(|tag| {
            !tag.trim().is_empty() && tag.len() <= 72 && !tag.chars().any(char::is_control)
        })
        && title.cover.as_deref().is_none_or(valid_address)
        && title
            .description
            .as_deref()
            .is_none_or(|text| text.len() <= 2400 && !text.chars().any(char::is_control))
        && title
            .episode_count
            .is_none_or(|n| (1..=MAX_EPISODES).contains(&n))
        && title.guest_keys.len() <= title.episode_count.unwrap_or(MAX_EPISODES) as usize
        && title.guest_keys.iter().enumerate().all(|(i, key)| {
            valid_key(key) && (key != "first" || i == 0) && episode_keys.insert(key.as_str())
        })
}

pub fn decode_public_charts(json: String) -> Result<PublicCharts, String> {
    if json.len() > MAX_RESPONSE {
        return Err("chart size".into());
    }
    let charts: PublicCharts = nextjson::from_str(&json).map_err(|_| "chart JSON")?;
    let mut ids = HashSet::new();
    if charts.updated == 0
        || charts.titles.is_empty()
        || charts.titles.len() > MAX_TITLES
        || !charts
            .titles
            .iter()
            .all(|title| valid_title(title) && ids.insert(title.id.as_str()))
    {
        return Err("chart titles".into());
    }
    Ok(charts)
}

pub fn decode_public_search(json: String) -> Result<PublicSearch, String> {
    if json.len() > MAX_RESPONSE {
        return Err("search size".into());
    }
    let search: PublicSearch = nextjson::from_str(&json).map_err(|_| "search JSON")?;
    let mut ids = HashSet::new();
    if search.query.trim().is_empty()
        || search.query.chars().count() > 80
        || !(1..=50).contains(&search.page)
        || search.titles.len() > MAX_TITLES
        || !search
            .titles
            .iter()
            .all(|title| valid_title(title) && ids.insert(title.id.as_str()))
    {
        return Err("search titles".into());
    }
    Ok(search)
}

#[cfg(not(target_arch = "wasm32"))]
mod official {
    use super::*;
    use courierust::courierust_client::Client;
    use courierust::courierust_http::method::Method;
    use nextjson::{Decoder, Value};
    use std::sync::{LazyLock, Mutex};
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
    use url::Url;

    const ORIGIN: &str = "https://hongguoduanju.com";
    const SEARCH_ENDPOINT: &str = "https://hongguoduanju.com/api/search/result";
    const SEARCH_UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36";
    const MAX_PAGES: u32 = 5;
    static CACHE: Mutex<Option<(Instant, String)>> = Mutex::new(None);
    fn slug(comic: bool) -> &'static str {
        if comic {
            "hot-comic-drama"
        } else {
            "hot-real-drama"
        }
    }

    fn member<'a>(value: &'a Value, key: &str) -> &'a Value {
        value.get(key).unwrap_or(&Value::Null)
    }

    pub(super) fn parse_page(
        html: &str,
        comic: bool,
        page: u32,
    ) -> Option<(Vec<PublicTitle>, u32)> {
        let json = router_data(html)?;
        let route = json
            .get("loaderData")?
            .get(&format!("rank_{}/page", slug(comic)))?;
        let content = route.get("content")?;
        let pagination = content.get("pagination")?;
        if member(content, "isSuccess").as_bool() != Some(true)
            || member(pagination, "pageNum").as_u64() != Some(u64::from(page))
        {
            return None;
        }
        let mut rows = member(content, "rankList")
            .as_array()?
            .iter()
            .collect::<Vec<_>>();
        rows.sort_by_key(|row| member(row, "rank").as_u64().unwrap_or(u64::MAX));
        let titles: Vec<_> = rows
            .into_iter()
            .filter_map(|row| parse_title(row, comic))
            .collect();
        let pages = member(pagination, "totalPages")
            .as_u64()?
            .min(u64::from(MAX_PAGES)) as u32;
        (!titles.is_empty() && pages >= page).then_some((titles, pages))
    }

    fn scripts(html: &str) -> impl Iterator<Item = (&str, &str)> {
        html.split("<script").skip(1).filter_map(|script| {
            let (attributes, contents) = script.split_once('>')?;
            Some((attributes, contents.split_once("</script>")?.0))
        })
    }

    fn router_data(html: &str) -> Option<Value> {
        scripts(html).find_map(|(_, contents)| {
            let json = contents.trim_start().strip_prefix("_ROUTER_DATA")?;
            let json = json.trim_start().strip_prefix('=')?.trim_start();
            Value::nextdecode(&mut Decoder::new(json.as_bytes())).ok()
        })
    }

    fn parse_title(row: &Value, comic: bool) -> Option<PublicTitle> {
        let id = member(row, "seriesId").as_str()?;
        if !valid_id(id) || member(row, "href").as_str()? != format!("/detail?series_id={id}") {
            return None;
        }
        let episode_count = member(row, "episodeCount")
            .as_u64()
            .filter(|n| (1..=u64::from(MAX_EPISODES)).contains(n))
            .map(|n| n as u32);
        let mut guest_keys = Vec::new();
        let open = member(row, "openEpisodeCount")
            .as_u64()
            .unwrap_or(0)
            .min(u64::from(episode_count.unwrap_or(MAX_EPISODES))) as usize;
        if open > 0
            && member(row, "reservationOnly").as_bool() == Some(false)
            && member(row, "playHref").as_str() == Some(&format!("/player/{id}"))
        {
            if let Some(keys) = member(row, "episodeVids").as_array() {
                let mut seen = HashSet::new();
                for key in keys.iter().take(open) {
                    let Some(key) = key.as_str().filter(|k| *k != "first" && valid_key(k)) else {
                        break;
                    };
                    if !seen.insert(key) {
                        break;
                    }
                    guest_keys.push(key.to_owned());
                }
            }
            if guest_keys.is_empty() {
                guest_keys.push("first".to_owned());
            }
        }
        let mut tags = Vec::new();
        for tag in member(row, "tags")
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
        {
            let tag = tag.trim();
            if !tag.is_empty()
                && tag.len() <= 72
                && !tag.chars().any(char::is_control)
                && !tags.iter().any(|previous| previous == tag)
            {
                tags.push(tag.to_owned());
            }
            if tags.len() == 12 {
                break;
            }
        }
        let title = PublicTitle {
            id: id.to_owned(),
            title: member(row, "title").as_str()?.trim().to_owned(),
            tags,
            cover: member(row, "cover")
                .as_str()
                .filter(|url| valid_address(url))
                .map(str::to_owned),
            description: member(row, "description")
                .as_str()
                .map(|text| text.split_whitespace().collect::<Vec<_>>().join(" "))
                .filter(|text| !text.is_empty() && text.len() <= 2400),
            episode_count,
            guest_keys,
            comic,
        };
        valid_title(&title).then_some(title)
    }

    fn fetch_page(client: &Client, comic: bool, page: u32) -> Option<(Vec<PublicTitle>, u32)> {
        let mut url = format!("{ORIGIN}/rank/{}", slug(comic));
        if page > 1 {
            url.push_str(&format!("?page={page}"));
        }
        let html = match crate::http::read_text(client, &url, MAX_RESPONSE) {
            Ok(html) => html,
            Err(error) => {
                eprintln!("Hongguo chart {} page {page}: {error}", slug(comic));
                return None;
            }
        };
        let parsed = parse_page(&html, comic, page);
        if parsed.is_none() {
            eprintln!(
                "Hongguo chart {} page {page}: invalid public catalog",
                slug(comic)
            );
        }
        parsed
    }

    fn fetch_category(client: &Client, comic: bool) -> Vec<PublicTitle> {
        let Some((mut titles, pages)) = fetch_page(client, comic, 1) else {
            return Vec::new();
        };
        for page in 2..=pages {
            if let Some((later, _)) = fetch_page(client, comic, page) {
                titles.extend(later);
            }
        }
        titles
    }

    pub(super) fn fetch() -> Result<String, String> {
        let mut cache = CACHE.lock().map_err(|_| "chart cache")?;
        if let Some((_, json)) = cache
            .as_ref()
            .filter(|(time, _)| time.elapsed() < Duration::from_secs(240))
        {
            return Ok(json.clone());
        }
        let client = crate::http::public_client();
        let (short, comics) = std::thread::scope(|scope| {
            let comics = scope.spawn(|| fetch_category(&client, true));
            let short = fetch_category(&client, false);
            (short, comics.join().unwrap_or_default())
        });
        let mut seen = HashSet::new();
        let mut titles = Vec::new();
        let mut short = short.into_iter();
        let mut comics = comics.into_iter();
        while short.len() + comics.len() > 0 && titles.len() < MAX_TITLES {
            for title in short.next().into_iter().chain(comics.next()) {
                if seen.insert(title.id.clone()) && titles.len() < MAX_TITLES {
                    titles.push(title);
                }
            }
        }
        if titles.is_empty() {
            return Err("official charts are unavailable".into());
        }
        let updated = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "system time")?
            .as_secs() as u32;
        let json =
            nextjson::to_string(&PublicCharts { updated, titles }).map_err(|_| "chart encoding")?;
        *cache = Some((Instant::now(), json.clone()));
        Ok(json)
    }

    fn text(value: &Value, key: &str) -> Option<String> {
        value
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(str::to_owned)
    }

    fn number(value: Option<&Value>) -> Option<u64> {
        value.and_then(|value| {
            value
                .as_u64()
                .or_else(|| value.as_str().and_then(|text| text.trim().parse().ok()))
        })
    }

    fn plain_text(value: &str) -> String {
        let mut text = String::with_capacity(value.len());
        let mut tag = false;
        for ch in value.chars() {
            match ch {
                '<' => tag = true,
                '>' => tag = false,
                _ if !tag => text.push(ch),
                _ => {}
            }
        }
        text.replace("&nbsp;", " ")
            .replace("&amp;", "&")
            .replace("&quot;", "\"")
            .replace("&#39;", "'")
            .replace("&lt;", "<")
            .replace("&gt;", ">")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    }

    fn tags(value: &Value) -> Vec<String> {
        let mut tags = Vec::new();
        for item in value
            .get("category_list")
            .or_else(|| value.get("tags"))
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let label = item
                .as_str()
                .map(str::to_owned)
                .or_else(|| text(item, "name"))
                .or_else(|| text(item, "tag_name"))
                .map(|tag| tag.trim().to_owned())
                .filter(|tag| !tag.is_empty() && tag.len() <= 72);
            if let Some(label) = label
                && !tags.iter().any(|previous| previous == &label)
            {
                tags.push(label);
            }
            if tags.len() == 12 {
                break;
            }
        }
        tags
    }

    fn episode_count(video: &Value) -> Option<u32> {
        number(video.get("episode_cnt"))
            .or_else(|| number(video.get("episode_count")))
            .and_then(|value| u32::try_from(value).ok())
            .filter(|value| (1..=MAX_EPISODES).contains(value))
            .or_else(|| {
                text(video, "episode_right_text")
                    .and_then(|value| {
                        value
                            .chars()
                            .filter(char::is_ascii_digit)
                            .collect::<String>()
                            .parse()
                            .ok()
                    })
                    .filter(|value| (1..=MAX_EPISODES).contains(value))
            })
    }

    pub(super) fn parse_search(
        payload: &[u8],
        query: &str,
        page: u32,
    ) -> Result<PublicSearch, String> {
        let doc: Value = nextjson::nextdecode(payload).map_err(|_| "search JSON")?;
        let list = doc
            .get("searchList")
            .and_then(Value::as_array)
            .ok_or("search schema")?;
        let mut titles = Vec::new();
        let mut seen = HashSet::new();
        let mut recognized = 0usize;
        for item in list {
            let video = item
                .get("video_data")
                .filter(|value| value.as_object().is_some_and(|fields| !fields.is_empty()))
                .unwrap_or(item);
            let id = text(video, "series_id")
                .or_else(|| text(item, "series_id"))
                .or_else(|| text(item, "keyword"));
            let title = text(video, "series_title")
                .or_else(|| text(video, "series_name"))
                .or_else(|| text(item, "name"));
            let (Some(id), Some(title)) = (id, title) else {
                continue;
            };
            if !valid_id(&id) || title.is_empty() || !seen.insert(id.clone()) {
                continue;
            }
            recognized += 1;
            let title = PublicTitle {
                id,
                title,
                tags: tags(video),
                cover: text(video, "series_cover")
                    .or_else(|| text(video, "cover"))
                    .filter(|url| valid_address(url)),
                description: text(video, "series_intro")
                    .or_else(|| text(video, "video_desc"))
                    .map(|value| plain_text(&value))
                    .filter(|value| !value.is_empty() && value.len() <= 2400),
                episode_count: episode_count(video),
                guest_keys: Vec::new(),
                comic: false,
            };
            if valid_title(&title) {
                titles.push(title);
            }
        }
        if recognized == 0 && !list.is_empty() {
            return Err("search schema".into());
        }
        let total = number(doc.get("totalCount"))
            .unwrap_or(titles.len() as u64)
            .min(u64::from(u32::MAX)) as u32;
        let pages = number(doc.get("totalPages")).unwrap_or(1).min(50) as u32;
        let page = number(doc.get("pageNum"))
            .and_then(|value| u32::try_from(value).ok())
            .filter(|value| *value >= 1)
            .unwrap_or(page);
        Ok(PublicSearch {
            query: query.to_owned(),
            page,
            total,
            pages,
            has_more: doc
                .get("hasMore")
                .and_then(Value::as_bool)
                .unwrap_or(page < pages),
            titles,
        })
    }

    pub(super) fn fetch_search(query: &str, page: u32) -> Result<String, String> {
        let mut url = Url::parse(SEARCH_ENDPOINT).map_err(|_| "search URL")?;
        url.query_pairs_mut()
            .append_pair("aid", "8662")
            .append_pair("query", query)
            .append_pair("page", &page.to_string());
        let response = crate::http::public_client()
            .request(url.as_str(), Method::GET)
            .header("accept", "application/json, text/plain, */*")
            .header("accept-language", "zh-CN,zh;q=0.9")
            .header("referer", format!("{ORIGIN}/"))
            .header("user-agent", SEARCH_UA)
            .send()
            .map_err(|error| format!("search request failed ({:?})", error.kind))?;
        let status = response.status.as_u16();
        if status != 200 {
            return Err(format!("search HTTP {status}"));
        }
        let body = response
            .body
            .collect_limited(MAX_RESPONSE)
            .map_err(|_| "search response size")?;
        let search = parse_search(&body, query, page)?;
        nextjson::to_string(&search).map_err(|_| "search encoding".into())
    }

    fn detail_url(id: &str) -> String {
        format!("{ORIGIN}/detail?series_id={id}")
    }

    fn fetch_detail(id: &str) -> Result<String, String> {
        crate::http::read_text(&crate::http::public_client(), &detail_url(id), MAX_RESPONSE)
    }

    pub(super) fn fetch_cast(id: &str) -> Result<String, String> {
        let html = fetch_detail(id)?;
        let cast = parse_cast(&html, id).ok_or("public series identity")?;
        nextjson::to_string(&cast).map_err(|_| "public cast encoding".into())
    }

    fn series_detail<'a>(json: &'a Value, id: &str) -> Option<&'a Value> {
        let series = json
            .get("loaderData")?
            .get("detail_page")?
            .get("seriesDetail")?;
        (member(series, "series_id").as_str() == Some(id)).then_some(series)
    }

    pub(super) fn fetch_episodes(id: &str) -> Result<(String, Vec<String>), String> {
        let html = fetch_detail(id)?;
        parse_episodes(&html, id).ok_or_else(|| "public series has no complete episode list".into())
    }

    pub(super) fn parse_episodes(html: &str, id: &str) -> Option<(String, Vec<String>)> {
        static JSON_LD: LazyLock<regex_lite::Regex> = LazyLock::new(|| {
            regex_lite::Regex::new(r#"(?i)\stype\s*=\s*("application/ld\+json"|'application/ld\+json'|application/ld\+json(?:\s|$))"#)
                .expect("valid JSON-LD attribute pattern")
        });
        let router = router_data(html)?;
        let detail = series_detail(&router, id)?;
        let ids = detail.get("vid_list")?.as_array()?;
        if !(1..=MAX_EPISODES as usize).contains(&ids.len()) {
            return None;
        }
        let mut unique = HashSet::with_capacity(ids.len());
        let ids: Vec<_> = ids
            .iter()
            .map(|value| {
                let id = value.as_str().filter(|id| valid_id(id) && id.len() >= 4)?;
                unique.insert(id).then(|| id.to_owned())
            })
            .collect::<Option<_>>()?;

        let url = detail_url(id);
        let mut found = false;
        for (attributes, contents) in scripts(html) {
            if !JSON_LD.is_match(attributes) {
                continue;
            }
            let Ok(doc) = nextjson::from_str::<Value>(contents.trim()) else {
                continue;
            };
            let nodes = doc
                .get("@graph")
                .and_then(Value::as_array)
                .or_else(|| doc.as_array())
                .map_or_else(|| std::slice::from_ref(&doc), Vec::as_slice);
            for node in nodes {
                if member(node, "url").as_str() != Some(url.as_str())
                    || !matches!(
                        member(node, "@type").as_str(),
                        Some("TVSeries" | "TVSeason")
                    )
                {
                    continue;
                }
                let Some(count) = node.get("numberOfEpisodes") else {
                    continue;
                };
                if count
                    .as_number()
                    .filter(|n| !n.is_f64())
                    .and_then(|n| n.as_u64())
                    != Some(ids.len() as u64)
                {
                    return None;
                }
                found = true;
            }
        }
        found.then(|| (text(detail, "series_name").unwrap_or_default(), ids))
    }

    pub(super) fn parse_cast(html: &str, id: &str) -> Option<Vec<PublicCastMember>> {
        let json = router_data(html)?;
        let series = series_detail(&json, id)?;
        let mut ids = HashSet::new();
        Some(
            member(series, "celebrities")
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|row| {
                    if member(row, "is_label").as_bool() == Some(true) {
                        return None;
                    }
                    let entry = PublicCastMember {
                        id: member(row, "celebrity_id").as_str()?.to_owned(),
                        name: member(row, "nickname").as_str()?.trim().to_owned(),
                        role: member(row, "sub_title")
                            .as_str()
                            .unwrap_or_default()
                            .trim()
                            .to_owned(),
                    };
                    (valid_credit(&entry) && ids.insert(entry.id.clone())).then_some(entry)
                })
                .take(MAX_CAST)
                .collect(),
        )
    }
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) fn fetch_public_episode_list(id: &str) -> Result<(String, Vec<String>), String> {
    if !valid_id(id) {
        return Err("invalid series ID".into());
    }
    official::fetch_episodes(id)
}

pub fn fetch_public_charts() -> Result<String, String> {
    #[cfg(not(target_arch = "wasm32"))]
    {
        official::fetch()
    }
    #[cfg(target_arch = "wasm32")]
    {
        Err("use the Web discovery server".into())
    }
}

pub fn fetch_public_cast(id: String) -> Result<String, String> {
    if !valid_id(&id) {
        return Err("invalid series ID".into());
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        official::fetch_cast(&id)
    }
    #[cfg(target_arch = "wasm32")]
    {
        Err("use the Web discovery server".into())
    }
}

pub fn fetch_public_search(query: String, page: u32) -> Result<String, String> {
    let query = query.trim();
    if query.is_empty()
        || query.chars().count() > 80
        || query.chars().any(char::is_control)
        || !(1..=50).contains(&page)
    {
        return Err("invalid search query".into());
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        official::fetch_search(query, page)
    }
    #[cfg(target_arch = "wasm32")]
    {
        let _ = (query, page);
        Err("use the Web discovery server".into())
    }
}

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use super::official::{parse_cast, parse_episodes, parse_page, parse_search};
    use super::{PublicCharts, decode_public_charts};

    #[test]
    fn credits_use_the_requested_series_and_deduplicate_actor_ids() {
        let html = r#"<script>_ROUTER_DATA = {"loaderData":{"detail_page":{
                 "seriesDetail":{"series_id":"702","celebrities":[
                    {"is_label":false,"celebrity_id":"123","nickname":"主演","sub_title":"饰 角色"},
                    {"is_label":false,"celebrity_id":"123","nickname":"重复"},
                    {"is_label":true,"celebrity_id":"124","nickname":"标签"}
                 ]}}}};</script>"#;
        let cast = parse_cast(html, "702").unwrap();
        assert_eq!(cast.len(), 1);
        assert_eq!(cast[0].name, "主演");
        assert_eq!(cast[0].role, "饰 角色");
        assert!(parse_cast(html, "703").is_none());
    }

    #[test]
    fn public_chart_binds_episodes_to_the_current_title_and_paginated_route() {
        let html = r#"<script type="text/javascript">_ROUTER_DATA = {"loaderData":{
            "rank_hot-real-drama/page":{"content":{"isSuccess":true,
                "pagination":{"pageNum":2,"totalPages":5}, "rankList":[
                {"seriesId":"701","title":"第二部","href":"/detail?series_id=701","rank":22,
                 "episodeCount":20,"openEpisodeCount":1,"reservationOnly":true,
                 "playHref":"/player/701","episodeVids":["v1_firstkey"]},
                {"seriesId":"702","title":"第一部","href":"/detail?series_id=702","rank":21,
                 "tags":["家庭","家庭"],"episodeCount":88,"openEpisodeCount":2,"reservationOnly":false,
                 "playHref":"/player/702","episodeVids":["v1_firstkey","v1_secondkey","v1_thirdkey"]},
                {"seriesId":"703","title":"其他作品","href":"/detail?series_id=999","rank":23}
            ]}}}};</script>"#;
        let (titles, pages) = parse_page(html, false, 2).unwrap();
        assert_eq!(pages, 5);
        assert_eq!(titles.len(), 2);
        assert_eq!(titles[0].id, "702");
        assert_eq!(titles[0].tags, ["家庭"]);
        assert_eq!(titles[0].guest_keys, ["v1_firstkey", "v1_secondkey"]);
        assert!(titles[1].guest_keys.is_empty());
        assert!(parse_page(html, true, 2).is_none());
        assert!(parse_page(html, false, 1).is_none());
    }

    #[test]
    fn public_search_parses_nested_video_data_and_deduplicates() {
        let payload = r#"{
          "searchList":[
            {"doc_type":23,"name":"我只想当纨绔，却成一代权臣","keyword":"7692348059732151321",
             "video_data":{"series_id":"7692348059732151321","series_title":"我只想当纨绔，却成一代权臣",
               "series_intro":"<b>权谋</b> 故事","series_cover":"https://p3-novel.byteimg.com/a.webp",
               "episode_cnt":488,"category_list":[{"name":"古装"},{"name":"权谋"},{"name":"古装"}]}},
            {"doc_type":23,"name":"重复","video_data":{"series_id":"7692348059732151321","series_title":"重复"}},
            {"doc_type":1,"name":"搜索建议"}
          ],
          "totalCount":"208","pageNum":1,"totalPages":21,"hasMore":true
        }"#
        .as_bytes();
        let search = parse_search(payload, "我只想当纨绔", 1).unwrap();
        assert_eq!(search.total, 208);
        assert_eq!(search.pages, 21);
        assert!(search.has_more);
        assert_eq!(search.titles.len(), 1);
        assert_eq!(search.titles[0].tags, ["古装", "权谋"]);
        assert_eq!(search.titles[0].description.as_deref(), Some("权谋 故事"));
        assert_eq!(search.titles[0].episode_count, Some(488));
    }

    #[test]
    #[ignore = "live Hongguo public search; requires network access"]
    fn live_public_search_finds_keyword_title() {
        let json = super::fetch_public_search("我只想当纨绔".into(), 1).unwrap();
        let search = super::decode_public_search(json).unwrap();
        assert!(search.total >= 1);
        assert!(
            search
                .titles
                .iter()
                .any(|title| title.title.contains("我只想当纨绔"))
        );
    }

    #[test]
    fn public_charts_keep_every_explicitly_open_episode() {
        let keys =
            nextjson::to_string(&(1..=42).map(|id| id.to_string()).collect::<Vec<_>>()).unwrap();
        let html = format!(
            r#"<script>_ROUTER_DATA = {{"loaderData":{{"rank_hot-real-drama/page":{{"content":{{
            "isSuccess":true,"pagination":{{"pageNum":1,"totalPages":1}},"rankList":[{{
                "seriesId":"702","href":"/detail?series_id=702","playHref":"/player/702","title":"剧目",
                "episodeCount":42,"openEpisodeCount":41,"reservationOnly":false,"episodeVids":{keys}
            }}]}}}}}}}}; window.ready = true;</script>"#
        );
        let (titles, _) = parse_page(&html, false, 1).unwrap();
        let json = nextjson::to_string(&PublicCharts { updated: 1, titles }).unwrap();
        let decoded = decode_public_charts(json).unwrap();
        assert_eq!(decoded.titles[0].guest_keys.len(), 41);
        assert_eq!(decoded.titles[0].guest_keys.last().unwrap(), "41");
    }

    #[test]
    fn public_episode_list_requires_complete_numeric_ids_for_the_requested_title() {
        let html = r#"<script type = 'application/ld+json'>{"@graph":[
          {"@type":"TVSeason","url":"https://hongguoduanju.com/detail?series_id=1234","numberOfEpisodes":2}
        ]}</script><script>_ROUTER_DATA = {"loaderData":{"detail_page":{"seriesDetail":{
          "series_id":"1234","series_name":"Public title","vid_list":["9007199254740992","9007199254740993"]
        }}}};</script>"#;
        let (title, ids) = parse_episodes(html, "1234").unwrap();
        assert_eq!(title, "Public title");
        assert_eq!(ids, ["9007199254740992", "9007199254740993"]);
        assert!(parse_episodes(html, "1235").is_none());
        for invalid in [
            html.replace("numberOfEpisodes\":2", "numberOfEpisodes\":3"),
            html.replace("9007199254740993", "9007199254740992"),
            html.replace("9007199254740993", "v1_episode_alias"),
        ] {
            assert!(parse_episodes(&invalid, "1234").is_none());
        }
    }
}
