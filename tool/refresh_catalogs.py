import argparse
import concurrent.futures
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
import math
import os
import re
import subprocess
import tempfile
import time
from urllib.parse import parse_qs, urlsplit
from html.parser import HTMLParser
from pathlib import Path
from publisher_feed import (
    RANKS,
    ROOT,
    catalog_inventory,
    check_inventory,
    find_catalog_title,
    load_feed,
)
from source_http import fetch_https, public_url

HONGGUO = "https://hongguoduanju.com"
GUEST_PAGES = ROOT.parent / "publishers" / "hongguo-guests.json"
SYNOPSES = ROOT.parent / "publishers" / "hongguo-synopses.json"
PLAYER_KEY = r"(?:[0-9]+|v1_[A-Za-z0-9_-]{8,128})"
DETAIL_PAGE = re.compile(rf"{re.escape(HONGGUO)}/detail\?series_id=([0-9]+)")
PLAYER_PAGE = re.compile(rf"{re.escape(HONGGUO)}/player/([0-9]+)(?:/({PLAYER_KEY}))?")
RANK_PAGE = re.compile(rf"{re.escape(HONGGUO)}/rank/[a-z0-9-]{{1,80}}")
PUBLIC_MP4 = re.compile(rf"/video/public/({PLAYER_KEY})/[0-9]+p\.mp4")
SERIES_GROUP = re.compile(rf"{re.escape(HONGGUO)}/#series-group-([0-9]+)")
CHINESE_DIGITS = "零一二三四五六七八九"
SEASON_TITLE = re.compile(
    r"(.+?)第([1-9][0-9]{0,3}|[一二三四五六七八九]?十[一二三四五六七八九]?|[一二三四五六七八九])[季部]"
)
COMPATIBILITY_CODECS = {
    "bvc2": "bvc2",
    "hev1": "hevc",
    "hvc1": "hevc",
    "av01": "av1",
    "vp09": "vp9",
}


def canonical_public_page(url):
    if not isinstance(url, str):
        return None
    address = url.strip().partition("#")[0]
    if not public_url(address):
        return None
    uri = urlsplit(address)
    if uri.hostname not in (
        "hongguoduanju.com",
        "www.hongguoduanju.com",
    ) or uri.port not in (None, 443):
        return None
    path = uri.path.removesuffix("/") or "/"
    if path == "/detail":
        try:
            ids = parse_qs(uri.query, keep_blank_values=True, errors="strict").get(
                "series_id", []
            )
        except UnicodeDecodeError:
            return None
        if len(ids) == 1 and re.fullmatch(r"[0-9]+", ids[0]):
            return f"{HONGGUO}/detail?series_id={ids[0]}"
    else:
        page = HONGGUO + path
        if path == "/" or PLAYER_PAGE.fullmatch(page) or RANK_PAGE.fullmatch(page):
            return page
    return None


def object_fields(value):
    return value if isinstance(value, dict) else {}


class Publication(HTMLParser):
    def __init__(self, page, *, http_status=200):
        super().__init__(convert_charrefs=True)
        self.http_status = http_status
        self.nodes = []
        self.public_video = {}
        self.series_detail = {}
        self.player_links = set()
        self.rank_links = set()
        self.script_type = None
        self.feed(page)
        self.close()

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "script":
            self.script_type = values.get("type", "")
        elif tag == "a":
            link = values.get("href") or ""
            if link.startswith(("/player/", "/rank/")):
                link = HONGGUO + link
            page = canonical_public_page(link)
            if page and PLAYER_PAGE.fullmatch(page):
                self.player_links.add(page)
            elif page and RANK_PAGE.fullmatch(page):
                self.rank_links.add(page)

    def handle_endtag(self, tag):
        if tag == "script":
            self.script_type = None

    def handle_data(self, data):
        if self.script_type == "application/ld+json":
            try:
                obj = json.loads(data)
            except json.JSONDecodeError:
                return
            for node in obj if isinstance(obj, list) else [obj]:
                if not isinstance(node, dict):
                    continue
                if isinstance(graph := node.get("@graph"), list):
                    self.nodes.extend(n for n in graph if isinstance(n, dict))
                elif "@type" in node:
                    self.nodes.append(node)
        elif self.script_type == "" and data.lstrip().startswith("_ROUTER_DATA = "):
            try:
                state, _ = json.JSONDecoder().raw_decode(
                    data.lstrip()[len("_ROUTER_DATA = ") :]
                )
            except json.JSONDecodeError:
                return
            loaders = object_fields(object_fields(state).get("loaderData"))
            detail = object_fields(loaders.get("detail_page")).get("seriesDetail")
            if isinstance(detail, dict):
                self.series_detail = detail
            for route in loaders.values():
                if isinstance(route, dict) and isinstance(
                    route.get("publicVideoSeo"), dict
                ):
                    self.public_video = route["publicVideoSeo"]


def publication(url):
    for attempt in range(2):
        status, body = fetch_https(url, limit=2 << 20, timeout=20)
        if status in (404, 410) or 300 <= status < 400:
            return Publication("", http_status=status)
        if status != 200:
            raise ValueError(f"{url} returned HTTP {status}")
        if body.strip():
            return Publication(body.decode("utf-8"))
        if attempt == 0:
            time.sleep(0.4)
    raise ValueError(f"Empty publication at {url}")


@contextmanager
def media_snapshot(url):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "episode.mp4"
        status, _ = fetch_https(url, limit=512 << 20, timeout=90, output=path)
        if status != 200 or path.stat().st_size == 0:
            raise ValueError(
                f"Media response does not contain a complete file (HTTP {status})"
            )
        yield path


def fingerprint(path):
    with path.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256")
    return {"bytes": path.stat().st_size, "sha256": digest.hexdigest()}


def video_track(path):
    result = subprocess.run(
        [
            os.environ.get("SABLEEN_FFPROBE", "ffprobe"),
            "-v",
            "error",
            "-protocol_whitelist",
            "file",
            "-f",
            "mov",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,duration,codec_tag_string:format=duration",
            "-of",
            "json",
            str(path),
        ],
        capture_output=True,
        check=True,
        timeout=25,
    )
    probe = json.loads(result.stdout)
    track = next(iter(probe.get("streams", [])), {})
    value = track.get("duration")
    if value in (None, "N/A"):
        value = object_fields(probe.get("format")).get("duration", 0)
    if not isinstance(value, (str, int, float)):
        raise ValueError(f"Invalid video duration at {path}")
    seconds = float(value)
    width, height = track.get("width", 0), track.get("height", 0)
    if not math.isfinite(seconds) or seconds <= 0 or min(width, height) <= 0:
        raise ValueError(f"Invalid video at {path}")
    return round(seconds * 1000), width, height, track["codec_tag_string"]


def decode_end(path, duration):
    frames = subprocess.check_output(
        [
            os.environ.get("SABLEEN_FFMPEG", "ffmpeg"),
            "-nostdin",
            "-v",
            "error",
            "-xerror",
            "-protocol_whitelist",
            "file",
            "-ss",
            f"{max(0, duration - 600) / 1000:.3f}",
            "-f",
            "mov",
            "-i",
            str(path),
            "-map",
            "0:v:0",
            "-frames:v",
            "1",
            "-f",
            "framemd5",
            "-",
        ],
        timeout=30,
        text=True,
    )
    if not any(row.startswith("0,") for row in frames.splitlines()):
        raise ValueError(f"Cannot decode video near {duration} ms in {path.name}")


def published_video(doc, series_id, page, *, include_metadata=False):
    """Resolve the public player page without treating aliases as catalog IDs."""
    base = f"{HONGGUO}/player/{series_id}"
    target = PLAYER_PAGE.fullmatch(page)
    if not target or target[1] != series_id:
        return None
    detail = f"{HONGGUO}/detail?series_id={series_id}"
    public = doc.public_video
    item = public.get("itemId")
    if public and (
        public.get("available") is not True
        or str(public.get("seriesId")) != series_id
        or not isinstance(item, (str, int))
        or not re.fullmatch(PLAYER_KEY, str(item))
    ):
        return None
    pages = {page}
    if page == base and public:
        pages.add(f"{base}/{item}")
    episodes = [
        n
        for n in doc.nodes
        if n.get("@type") == "TVEpisode"
        and isinstance(url := n.get("url"), str)
        and url in pages
        and n.get("@id") == url + "#episode"
        and type(n.get("episodeNumber")) is int
        and n["episodeNumber"] > 0
        and (target[2] is not None or n["episodeNumber"] == 1)
        and (
            object_fields(n.get("partOfSeason")).get("@id") == detail + "#season"
            or object_fields(n.get("partOfSeries")).get("@id") == detail + "#series"
        )
    ]
    if len(episodes) != 1:
        return None
    episode = episodes[0]
    video_id = object_fields(episode.get("video")).get("@id")
    if not isinstance(video_id, str) or not video_id:
        return None
    videos = [
        n
        for n in doc.nodes
        if n.get("@type") == "VideoObject"
        and n.get("url") == episode["url"]
        and n.get("@id") == video_id
        and object_fields(n.get("about")).get("@id") == episode["@id"]
    ]
    if len(videos) != 1:
        return None
    video = videos[0]
    identity = PLAYER_PAGE.fullmatch(episode["url"])[2]
    ids = {identity} if identity else set()
    if public:
        ids.add(str(item))
    primary = video.get("contentUrl")
    if isinstance(primary, str) and primary.startswith(HONGGUO + "/"):
        canonical = PUBLIC_MP4.fullmatch(primary.removeprefix(HONGGUO))
        if canonical:
            ids.add(canonical[1])
    if len(ids) != 1:
        return None
    item_id = ids.pop()
    # JSON-LD allows a VideoObject to refer to MediaObjects elsewhere in its graph.
    entries = video.get("encoding") or []
    encodings = []
    for entry in entries if isinstance(entries, list) else [entries]:
        if not isinstance(entry, dict):
            continue
        if set(entry) == {"@id"}:
            matches = [n for n in doc.nodes if n.get("@id") == entry["@id"]]
            if len(matches) != 1:
                continue
            entry = matches[0]
        about = entry.get("about")
        if (
            about is None
            or isinstance(about, dict)
            and about.get("@id") == episode["@id"]
        ):
            encodings.append(entry)
    video = {**video, "encoding": encodings}
    if include_metadata or public_encodings(video, item_id):
        return item_id, episode["episodeNumber"], video
    return None


def public_encodings(video, item_id):
    urls = []
    entries = video.get("encoding") or []
    for entry in [video, *(entries if isinstance(entries, list) else [entries])]:
        if not isinstance(entry, dict):
            continue
        url = entry.get("contentUrl")
        if not public_url(url) or not re.match(
            r"^https://(?:[a-zA-Z0-9-]+\.)*hongguoduanju\.com/", url
        ):
            continue
        uri = urlsplit(url)
        if uri.query or uri.fragment or not uri.path.lower().endswith(".mp4"):
            continue
        canonical = PUBLIC_MP4.fullmatch(uri.path)
        if uri.path.startswith("/video/public/") and (
            canonical is None or canonical[1] != item_id
        ):
            continue
        if url not in urls:
            urls.append(url)
    return urls


def listed_ms(video):
    value = video.get("duration")
    if not isinstance(value, str) or len(value) > 32:
        return 0
    declared = re.fullmatch(
        r"PT(?:([0-9]+)H)?(?:([0-9]+)M)?(?:([0-9]+(?:\.[0-9]+)?)S)?", value
    )
    if not declared:
        return 0
    millis = round(
        1000
        * sum(float(v or 0) * unit for v, unit in zip(declared.groups(), (3600, 60, 1)))
    )
    return millis if 0 < millis <= 0xFFFFFFFF else 0


def has_full_file(episode):
    measured, listed = episode.get("durationMs"), episode.get("listedMs")
    return (
        type(measured) is int
        and measured > 0
        and type(listed) is int
        and listed > 0
        and abs(measured - listed) <= 1000
        and (episode.get("bytes") or 0) > 0
        and re.fullmatch("[0-9a-f]{64}", episode.get("sha256") or "") is not None
    )


@dataclass(frozen=True)
class SeasonIdentity:
    group: str
    title: str
    base_title: str
    number: int | None
    published_at: int | None


def season_identity(doc, detail, season):
    season_id = detail + "#season"
    group_id = object_fields(season.get("partOfSeries")).get("@id")
    group = SERIES_GROUP.fullmatch(group_id) if isinstance(group_id, str) else None
    if not group or season.get("@id") != season_id:
        return None
    router_group = object_fields(doc.series_detail.get("season_info")).get(
        "series_group_id"
    )
    groups = [
        node
        for node in doc.nodes
        if node.get("@type") == "TVSeries" and node.get("@id") == group_id
    ]
    if router_group != group[1] or len(groups) != 1:
        return None
    members = groups[0].get("containsSeason")
    if not isinstance(members, list) or not any(
        object_fields(member).get("@id") == season_id for member in members
    ):
        return None
    title = season.get("name")
    if not isinstance(title, str) or title != doc.series_detail.get("series_name"):
        return None
    base, from_title = title, None
    if match := SEASON_TITLE.fullmatch(title):
        base, label = match.groups()
        if label.isascii():
            from_title = int(label)
        elif "十" in label:
            tens, units = label.split("十")
            from_title = 10 * CHINESE_DIGITS.index(tens or "一") + CHINESE_DIGITS.index(
                units or "零"
            )
        else:
            from_title = CHINESE_DIGITS.index(label)
    number = season.get("seasonNumber")
    if number is not None and (
        type(number) is not int
        or not 1 <= number <= 9999
        or from_title is not None
        and number != from_title
    ):
        raise ValueError(f"Conflicting public season numbers at {detail}")
    published_at = doc.series_detail.get("first_visible_time")
    if isinstance(published_at, str) and re.fullmatch(r"[0-9]{1,12}", published_at):
        published_at = int(published_at)
    return SeasonIdentity(
        group[1],
        title,
        base,
        number or from_title,
        published_at if type(published_at) is int and published_at > 0 else None,
    )


def apply_season_order(dramas, identities):
    groups = {}
    for drama in dramas:
        drama.pop("series_group", None)
        drama.pop("season_number", None)
        identity = identities.get(drama["id"])
        if identity is not None:
            groups.setdefault(identity.group, []).append((drama, identity))

    def set_number(drama, group, number):
        drama.update(series_group=group, season_number=number)

    for group, members in groups.items():
        numbered = {}
        unnumbered = []
        for drama, identity in members:
            if identity.number is None:
                unnumbered.append((drama, identity))
                continue
            if identity.number in numbered:
                raise ValueError(
                    f"Duplicate season number {identity.number} for public group {group}"
                )
            numbered[identity.number] = (drama, identity)
        for number, (drama, _) in numbered.items():
            set_number(drama, group, number)
        if 1 not in numbered and 2 in numbered and len(unnumbered) == 1:
            drama, first = unnumbered[0]
            _, second = numbered[2]
            if (
                first.title == second.base_title
                and first.title != second.title
                and first.published_at
                and second.published_at
                and first.published_at < second.published_at
            ):
                set_number(drama, group, 1)


def public_season(detail):
    detail = canonical_public_page(detail)
    match = DETAIL_PAGE.fullmatch(detail or "")
    if not match:
        return None
    series_id = match[1]
    doc = publication(detail)
    seasons = [
        n
        for n in doc.nodes
        if n.get("url") == detail
        and n.get("@type") in ("TVSeries", "TVSeason")
        and type(n.get("numberOfEpisodes")) is int
    ]
    series = next(
        (n for n in seasons if n.get("episode")), seasons[0] if seasons else None
    )
    if series is None:
        return None
    metadata = doc.series_detail
    ids = metadata.get("vid_list")
    count = series["numberOfEpisodes"]
    if (
        metadata.get("series_id") != series_id
        or count < 1
        or not isinstance(ids, list)
        or len(ids) > count
        or any(n["numberOfEpisodes"] != count for n in seasons)
    ):
        raise ValueError(f"Invalid published episode metadata for {detail}")
    keys = {
        number: item
        for number, item in enumerate(ids, start=1)
        if isinstance(item, str) and re.fullmatch(PLAYER_KEY, item)
    }
    listed = series.get("episode") or []
    entries = {}
    for entry in (listed if isinstance(listed, list) else [listed]):
        if not isinstance(entry, dict) or not isinstance(url := entry.get("url"), str):
            continue
        page = canonical_public_page(url)
        player = PLAYER_PAGE.fullmatch(page or "")
        if player is None or player[1] != series_id:
            continue
        number = entry.get("episodeNumber")
        if (
            type(number) is not int
            or not 1 <= number <= count
            or entry.get("@id") != url + "#episode"
            or (player[2] is None and number != 1)
            or (
                entry.get("partOfSeason") is not None
                and object_fields(entry["partOfSeason"]).get("@id")
                != detail + "#season"
            )
        ):
            raise ValueError(f"Invalid published player link for {detail}: {url}")
        key = player[2] or keys.get(number)
        if key is None:
            continue
        if keys.setdefault(number, key) != key:
            raise ValueError(
                f"Conflicting public episode identifiers for {detail}, episode {number}"
            )
        entries.setdefault(
            number, {"url": page, "episodeNumber": number, "publicId": key}
        )

    numbers = {key: number for number, key in keys.items()}
    if len(numbers) != len(keys):
        raise ValueError(f"Duplicate episode ID in {detail}")
    numeric_ids = {
        number: key for number, key in keys.items() if key.isascii() and key.isdigit()
    }
    for link in sorted(doc.player_links):
        player = PLAYER_PAGE.fullmatch(link)
        if not player or player[1] != series_id:
            continue
        key = player[2] or (keys[1] if len(numeric_ids) == count else None)
        if key in numbers:
            number = numbers[key]
            entries.setdefault(
                number, {"url": link, "episodeNumber": number, "publicId": key}
            )
    return {
        **series,
        "episode": [entries[number] for number in sorted(entries)],
        "listed_count": len(ids),
        "numeric_ids": numeric_ids,
        "season_identity": season_identity(doc, detail, series),
    }


def guest_page_links(series, season):
    ids = series["episodeIds"]
    series_id = series["seriesId"]
    if (
        not season
        or season["numberOfEpisodes"] < len(ids)
        or any(
            ids[number - 1] != item
            for number, item in season["numeric_ids"].items()
            if number <= len(ids)
        )
    ):
        raise ValueError(
            f"Public guest pages disagree with the catalog for {series_id}"
        )
    return {
        ids[entry["episodeNumber"] - 1]: entry["url"]
        for entry in season["episode"]
        if entry["episodeNumber"] <= len(ids)
    }


def refresh_guest_pages():
    inventory = catalog_inventory()
    details = [
        f'{HONGGUO}/detail?series_id={series["seriesId"]}' for series in inventory
    ]
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        pages = {
            series["seriesId"]: guest_page_links(series, season)
            for series, season in zip(inventory, pool.map(public_season, details))
        }
    with tempfile.TemporaryDirectory(dir=GUEST_PAGES.parent) as directory:
        staged = Path(directory) / GUEST_PAGES.name
        staged.write_text(
            json.dumps({"version": 1, "series": pages}, indent=2) + "\n",
            encoding="utf-8",
        )
        os.replace(staged, GUEST_PAGES)
    print(
        f"{sum(map(len, pages.values()))} public guest player links across {len(pages)} titles"
    )


def published_rank(url):
    page = canonical_public_page(url)
    if not RANK_PAGE.fullmatch(page or ""):
        raise ValueError("Expected a public hongguoduanju.com ranking page")
    document = publication(page)
    if document.http_status != 200:
        raise ValueError(f"Ranking page returned HTTP {document.http_status}: {page}")
    listing = next(
        (
            node
            for node in document.nodes
            if node.get("@type") == "ItemList"
            and isinstance(node.get("itemListElement"), list)
        ),
        {},
    )
    items = []
    for item in listing.get("itemListElement", []):
        detail = canonical_public_page(object_fields(item).get("url"))
        if detail and DETAIL_PAGE.fullmatch(detail):
            items.append({**item, "url": detail})
    if not items:
        raise ValueError(f"No public series links are listed at {page}")
    return {"page": page, "name": listing.get("name"), "items": items}


def refresh_synopses():
    ids = sorted({
        row["id"]
        for category in RANKS
        for row in json.loads((ROOT / f"{category}.json").read_bytes())["dramas"]
    })

    def synopsis(series_id):
        if not re.fullmatch(r"[0-9]{4,30}", series_id):
            raise ValueError(f"Invalid public series ID {series_id}")
        page = publication(f"{HONGGUO}/detail?series_id={series_id}")
        if page.http_status != 200 or str(page.series_detail.get("series_id")) != series_id:
            raise ValueError(f"Publisher detail unavailable for {series_id}")
        value = page.series_detail.get("series_intro")
        if value is None:
            return None
        if not isinstance(value, str):
            raise ValueError(f"Invalid synopsis for {series_id}")
        text = " ".join(value.split())
        if len(text.encode("utf-8")) > 2400:
            raise ValueError(f"Synopsis exceeds the catalog limit for {series_id}")
        return text or None

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        descriptions = {
            series_id: text
            for series_id, text in zip(ids, pool.map(synopsis, ids), strict=True)
            if text is not None
        }
    if not descriptions:
        raise ValueError("The publisher returned no descriptions")
    with tempfile.NamedTemporaryFile(dir=SYNOPSES.parent, mode="w", encoding="utf-8", delete=False) as stage:
        json.dump({"version": 1, "synopses": descriptions}, stage, ensure_ascii=False, indent=2)
        stage.write("\n")
    os.replace(stage.name, SYNOPSES)
    print(f"{len(descriptions)}/{len(ids)} publisher synopses")


def published_series(detail, feed=None):
    series = public_season(detail)
    if series is None:
        return None
    count = series["numberOfEpisodes"]
    numeric_ids = series["numeric_ids"]
    detail = series["url"]
    series_id = DETAIL_PAGE.fullmatch(detail)[1]
    deliveries = (feed or {}).get(series_id, {})
    if len(numeric_ids) == count:
        ids = [numeric_ids[number] for number in range(1, count + 1)]
    else:
        if not deliveries:
            raise ValueError(
                f'{detail} declares {count} episodes but exposes {series["listed_count"]} entries '
                f"and {len(numeric_ids)} catalog IDs; a complete publisher feed is required"
            )
        ids = sorted(deliveries, key=lambda item: deliveries[item].number)
        if len(ids) != count or any(
            deliveries[item].number != number
            for number, item in enumerate(ids, start=1)
        ):
            raise ValueError(
                f"{detail}: a complete publisher feed is required for {count} published episodes; "
                f"delivery has {len(deliveries)} records"
            )
        if any(ids[number - 1] != item for number, item in numeric_ids.items()):
            raise ValueError(
                f"Publisher feed disagrees with visible episode IDs for {detail}"
            )
    return {**series, "published_ids": ids}


def quality_files(primary, verified, listed):
    """Keep one interchangeable file per decoded size, with the default first."""
    _, duration, _, _, _, _ = primary
    sizes = set()
    files = []
    for candidate in [primary, *sorted(verified, key=lambda v: v[5] != "avc1")]:
        url, actual, width, height, evidence, codec = candidate
        if (
            (width, height) in sizes
            or abs(actual - duration) > 250
            or (
                listed
                and (abs(actual - listed) <= 1000) != (abs(duration - listed) <= 1000)
            )
            or (
                candidate != primary
                and codec != "avc1"
                and codec not in COMPATIBILITY_CODECS
            )
        ):
            continue
        files.append({"width": width, "height": height, "url": url, **evidence})
        sizes.add((width, height))
    return files if len(files) > 1 else []


def playable_encodings(verified, listed, folder):
    from transcode_bytevc2 import prepare_rendition

    candidates = [v for v in verified if v[5] == "avc1" or v[5] in COMPATIBILITY_CODECS]
    converted = {}
    while candidates:
        primary = max(
            candidates,
            key=lambda v: (
                bool(listed) and abs(v[1] - listed) <= 1000,
                min(v[2:4]) >= 1080 and max(v[2:4]) >= 1920,
                v[2] * v[3],
                v[5] == "avc1",
                v[1],
            ),
        )
        choices = quality_files(primary, candidates, listed)
        urls = {primary[0], *(file["url"] for file in choices)}
        needed = {}
        for candidate in candidates:
            url, _, _, _, evidence, tag = candidate
            if url not in urls or tag not in COMPATIBILITY_CODECS:
                continue
            digest = evidence["sha256"]
            try:
                if digest not in converted:
                    converted[digest] = prepare_rendition(url, evidence, folder, tag)
                needed[digest] = converted[digest]
            except (ValueError, subprocess.SubprocessError, OSError) as error:
                print(f"Cannot prepare {tag} file {digest}: {error}", flush=True)
                candidates = [c for c in candidates if c != candidate]
                break
        else:
            return primary, choices, needed
    raise ValueError("No verified encoding could be prepared for playback")


def episode_sources(resolved, item_id, number, delivery, *, public_id=None):
    video = {}
    public_id = public_id or item_id
    if resolved:
        if resolved[:2] != (public_id, number) or (
            public_id != item_id and not delivery
        ):
            raise ValueError(f"Published episode identity changed for {item_id}")
        video = resolved[2]
    total = listed_ms(video)
    urls = public_encodings(video, item_id) if public_id == item_id else []
    if delivery:
        if number != delivery.number or (
            total and abs(total - delivery.duration_ms) > 1000
        ):
            raise ValueError(
                f"Publisher feed disagrees with the episode listing for {item_id}"
            )
        total = total or delivery.duration_ms
        urls = list(dict.fromkeys([*urls, *delivery.hashes]))
    return total, urls


def hongguo_title(item, feed=None, *, series=None, renditions_dir=None):
    detail = canonical_public_page(item.get("url"))
    match = DETAIL_PAGE.fullmatch(detail or "")
    if match is None:
        return None
    if series is None:
        series = published_series(detail, feed)
    if not series:
        return None
    series_id = match[1]
    episodes = []
    tags = []
    base = f"{HONGGUO}/player/{series_id}"
    supplied = (feed or {}).get(series_id, {})
    entries = {entry["episodeNumber"]: entry for entry in series["episode"]}
    for item_id, delivery in supplied.items():
        number = delivery.number
        if (
            number > len(series["published_ids"])
            or series["published_ids"][number - 1] != item_id
        ):
            raise ValueError(
                f"Publisher feed disagrees with the episode order for {series_id}/{item_id}"
            )
    for number, item_id in enumerate(series["published_ids"], start=1):
        entry = entries.get(number)
        listed_page = entry["url"] if entry else None
        page = listed_page if listed_page in (base, f"{base}/{item_id}") else None
        location = listed_page or f"{series_id}/{item_id}"
        delivery = supplied.get(item_id)
        resolved = (
            published_video(
                publication(listed_page),
                series_id,
                listed_page,
                include_metadata=delivery is not None,
            )
            if listed_page
            else None
        )
        total, urls = episode_sources(
            resolved,
            item_id,
            number,
            delivery,
            public_id=entry.get("publicId") if entry else None,
        )
        if not urls:
            continue
        verified = []
        for url in urls:
            supplied_file = delivery is not None and url in delivery.hashes
            try:
                with media_snapshot(url) as path:
                    actual, width, height, codec = video_track(path)
                    evidence = fingerprint(path)
                    if supplied_file:
                        if (
                            evidence["sha256"] != delivery.hashes[url]
                            or abs(actual - delivery.duration_ms) > 1000
                            or abs(actual - total) > 1000
                            or codec not in {"avc1", *COMPATIBILITY_CODECS}
                        ):
                            raise ValueError(
                                f"Publisher file does not match the full episode {item_id}"
                            )
                    if total > 0 and abs(actual - total) <= 1000:
                        decode_end(path, actual)
                    verified.append((url, actual, width, height, evidence, codec))
            except (subprocess.SubprocessError, ValueError, KeyError) as error:
                if supplied_file:
                    raise
                print(
                    f"Unavailable published media for {location}: {error}", flush=True
                )
        if not verified:
            raise ValueError(f"No usable published media for {location}")
        primary, choices, converted = playable_encodings(
            verified, total, renditions_dir or ROOT.parent / "renditions"
        )
        media, actual, _, _, evidence, _ = primary
        if delivery:
            selected_sizes = {
                (primary[2], primary[3]),
                *((f["width"], f["height"]) for f in choices),
            }
            if abs(actual - total) > 1000 or any(
                v[2:4] not in selected_sizes
                for v in verified
                if v[0] in delivery.hashes
            ):
                raise ValueError(f"Incomplete publisher renditions for {item_id}")
        mirrors = [
            url
            for url, _, _, _, other, _ in verified
            if url != media and other == evidence
        ][:3]
        label = f"第{number}集"
        if not total or abs(actual - total) > 1000:
            label += f" · {round(actual / 1000)} 秒片段"
        episodes.append(
            {
                "id": item_id,
                "title": label,
                "url": media,
                **({"page": page} if page else {}),
                "durationMs": actual,
                "listedMs": total,
                **evidence,
                **({"mirrors": mirrors} if mirrors else {}),
            }
        )
        if choices:
            episodes[-1]["encodings"] = choices
        if converted:
            episodes[-1]["_renditions"] = converted
        if resolved:
            tags.extend(resolved[2].get("genre") or [])
    if series["published_ids"]:
        return {
            "id": series_id,
            "title": series["name"],
            "tags": list(dict.fromkeys(tags)) or ["短剧"],
            "cover": item.get("image"),
            "episode_count": series.get("numberOfEpisodes"),
            "published_ids": series["published_ids"],
            "episodes": episodes,
            "_season_identity": series.get("season_identity"),
        }
    return None


def save(name, dramas):
    if not dramas:
        raise ValueError(f"Empty catalog: {name}")
    data = (
        json.dumps({"version": 1, "dramas": dramas}, ensure_ascii=False, indent=2)
        + "\n"
    )
    ROOT.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        dir=ROOT, delete=False, mode="w", encoding="utf-8", newline="\n"
    ) as tmp:
        tmp.write(data)
    os.replace(tmp.name, ROOT / f"{name}.json")
    print(
        f'{name}: {len(dramas)} titles, {sum(len(d["episodes"]) for d in dramas)} videos'
    )


def encode_poster(args, image=None):
    encoder = [
        "-frames:v",
        "1",
        "-an",
        "-vf",
        "scale=560:560:force_original_aspect_ratio=decrease",
        "-c:v",
        "libwebp",
        "-quality",
        "78",
        "-f",
        "image2pipe",
        "pipe:1",
    ]
    ffmpeg = ["ffmpeg", "-nostdin", "-loglevel", "error"]
    encoded = subprocess.run(
        ffmpeg + args + encoder,
        input=image,
        capture_output=True,
        check=True,
        timeout=20,
    ).stdout
    if encoded[:4] != b"RIFF" or encoded[8:12] != b"WEBP":
        raise ValueError("Invalid WebP output")
    return encoded


def cover_image(url):
    if not url or not re.fullmatch(
        r"https://p\d+-novel(?:-seo)?\.byteimg\.com/[^\s]+", url
    ):
        raise ValueError("No supported publisher cover")
    status, image = fetch_https(url, limit=8 << 20, timeout=15)
    if status != 200 or not image:
        raise ValueError(f"Publisher cover unavailable (HTTP {status})")
    args = ["-protocol_whitelist", "pipe", "-max_pixels", "25000000", "-i", "pipe:0"]
    return encode_poster(args, image)


def poster(publisher, drama, primary):
    first_id = drama["published_ids"][0]
    if not re.fullmatch(r"[0-9]+", first_id):
        raise ValueError("Invalid poster ID")
    folder = ROOT.parent / "posters"
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"{publisher}-{first_id}.webp"
    try:
        encoded = primary.result()
    except (ValueError, subprocess.SubprocessError):
        # A missing cover can use a frame from this exact verified episode.
        if not drama["episodes"]:
            raise
        first = drama["episodes"][0]
        with media_snapshot(first["url"]) as path:
            if fingerprint(path)["sha256"] != first["sha256"]:
                raise ValueError(f"Media changed while generating {target.name}")
            encoded = encode_poster(
                [
                    "-protocol_whitelist",
                    "file",
                    "-max_pixels",
                    "25000000",
                    "-f",
                    "mov",
                    "-i",
                    str(path),
                ]
            )
    with tempfile.NamedTemporaryFile(dir=folder, delete=False) as tmp:
        tmp.write(encoded)
    os.replace(tmp.name, target)


def refresh_season_metadata():
    catalogs = {
        category: json.loads((ROOT / f"{category}.json").read_bytes())["dramas"]
        for category in RANKS
    }
    ids = [drama["id"] for titles in catalogs.values() for drama in titles]
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        seasons = list(
            pool.map(
                lambda series: public_season(f"{HONGGUO}/detail?series_id={series}"),
                ids,
            )
        )
    if any(season is None for season in seasons):
        raise ValueError("A catalog title has no verifiable public season metadata")
    evidence = {
        series: season["season_identity"] for series, season in zip(ids, seasons)
    }
    for titles in catalogs.values():
        apply_season_order(titles, evidence)
    for category, titles in catalogs.items():
        save(category, titles)


def delivered_season(detail, feed):
    season = published_series(detail, feed)
    if season is None:
        raise ValueError(f"No verifiable season metadata at {detail}")
    deliveries = feed[DETAIL_PAGE.fullmatch(detail)[1]]
    ids = season["published_ids"]
    if len(deliveries) != len(ids) or any(
        item not in deliveries or deliveries[item].number != number
        for number, item in enumerate(ids, start=1)
    ):
        raise ValueError(
            f"{detail}: publisher feed disagrees with the {len(ids)} published episodes"
        )
    return season


def refresh_title_from_feed(series_id, feed):
    catalogs = {
        category: json.loads((ROOT / f"{category}.json").read_bytes())["dramas"]
        for category in RANKS
    }
    category, current = find_catalog_title(catalogs, series_id)
    selected_feed = {series_id: feed[series_id]} if series_id in feed else {}
    check_inventory(selected_feed, catalog_inventory({category: [current]}))
    page = f"{HONGGUO}/detail?series_id={series_id}"
    season = delivered_season(page, selected_feed)

    folder = ROOT.parent / "renditions"
    folder.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=folder) as staging:
        stage = Path(staging)
        updated = hongguo_title(
            {"url": page, "image": current.get("cover")},
            selected_feed,
            series=season,
            renditions_dir=stage,
        )
        if (
            updated is None
            or [e["id"] for e in updated["episodes"]] != season["published_ids"]
        ):
            raise ValueError(f"Incomplete full season for {series_id}")
        owners = {}
        converted = {}
        for episode in updated["episodes"]:
            if not has_full_file(episode):
                raise ValueError(f'Incomplete media for {episode["id"]}')
            for file in [episode, *episode.get("encodings", [])]:
                digest = file["sha256"]
                if owners.setdefault(digest, episode["id"]) != episode["id"]:
                    raise ValueError(f"Multiple episodes share media in {series_id}")
            converted.update(episode.pop("_renditions", {}))

        current.update(
            {
                key: updated[key]
                for key in ("published_ids", "episode_count", "episodes")
            }
        )
        referenced = {
            file["sha256"]
            for titles in catalogs.values()
            for drama in titles
            for episode in drama["episodes"]
            for file in [episode, *episode.get("encodings", [])]
        }
        index = folder / "index.json"
        previous = json.loads(index.read_bytes()) if index.exists() else {}
        merged = {**previous, **converted}
        retained = {
            digest: record for digest, record in merged.items() if digest in referenced
        }
        for digest in {record["sha256"] for record in converted.values()}:
            name = f"{digest}.mp4"
            os.replace(stage / name, folder / name)
        if merged != previous:
            write_renditions(folder, merged)
        save(category, catalogs[category])
        if merged != retained:
            write_renditions(folder, retained)
        for digest in {r["sha256"] for r in previous.values()} - {
            r["sha256"] for r in retained.values()
        }:
            if re.fullmatch("[a-f0-9]{64}", digest):
                (folder / f"{digest}.mp4").unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description="Refresh the bundled Hongguo catalogs")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--season-metadata",
        action="store_true",
        help="Update public series and season metadata only",
    )
    mode.add_argument(
        "--guest-pages",
        action="store_true",
        help="Update official guest player links for the bundled titles",
    )
    mode.add_argument(
        "--synopses",
        action="store_true",
        help="Update public publisher synopses for the bundled titles",
    )
    mode.add_argument(
        "--series",
        metavar="SERIES_ID",
        help="Import a full season from the authorized publisher feed",
    )
    args = parser.parse_args()
    if args.season_metadata:
        refresh_season_metadata()
        return
    if args.guest_pages:
        refresh_guest_pages()
        return
    if args.synopses:
        refresh_synopses()
        return
    covers = set()
    renditions = {}
    prepared = {}
    feed_url = os.environ.get("SABLEEN_PUBLISHER_FEED")
    if args.series is not None and not feed_url:
        parser.error("--series requires SABLEEN_PUBLISHER_FEED")
    feed = load_feed(feed_url)
    if args.series is not None:
        refresh_title_from_feed(args.series, feed)
        return
    existing = {}
    if feed_url:
        for category in RANKS:
            existing[category] = json.loads((ROOT / f"{category}.json").read_bytes())[
                "dramas"
            ]
        check_inventory(feed, catalog_inventory(existing))
    with (
        concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool,
        concurrent.futures.ThreadPoolExecutor(max_workers=2) as images,
    ):
        published = {}
        if feed_url:
            pages = sorted(
                f'{HONGGUO}/detail?series_id={d["id"]}'
                for dramas in existing.values()
                for d in dramas
            )
            published = dict(
                zip(pages, pool.map(lambda page: delivered_season(page, feed), pages))
            )
        for category, slug in RANKS.items():
            if feed_url:
                items = [
                    {
                        "url": f'{HONGGUO}/detail?series_id={d["id"]}',
                        "image": d.get("cover"),
                    }
                    for d in existing[category]
                ]
            else:
                items = published_rank(f"{HONGGUO}/rank/{slug}")["items"]
            titles, pending, primary = [], [], {}
            for drama in pool.map(
                lambda item: hongguo_title(
                    item, feed, series=published.get(item["url"])
                ),
                items,
            ):
                if drama is None:
                    continue
                for episode in drama["episodes"]:
                    renditions.update(episode.pop("_renditions", {}))
                titles.append(drama)
                url = drama.get("cover")
                if url not in primary:
                    primary[url] = images.submit(cover_image, url)
                pending.append(images.submit(poster, category, drama, primary[url]))
            for future in pending:
                future.result()
            if not titles or (feed_url and len(titles) != len(items)):
                raise ValueError(f"Incomplete refresh for {category}")
            apply_season_order(
                titles, {drama["id"]: drama.pop("_season_identity") for drama in titles}
            )
            prepared[category] = titles
            covers.update(f"{category}-{d['published_ids'][0]}.webp" for d in titles)
    folder = ROOT.parent / "renditions"
    # Keep both generations playable while the two catalogs are being replaced.
    folder.mkdir(parents=True, exist_ok=True)
    index = folder / "index.json"
    previous = json.loads(index.read_bytes()) if index.exists() else {}
    write_renditions(folder, {**previous, **renditions})
    for category, titles in prepared.items():
        save(category, titles)
    write_renditions(folder, renditions)
    retained = {r["sha256"] for r in renditions.values()}
    for old in folder.glob("*.mp4"):
        if re.fullmatch("[a-f0-9]{64}", old.stem) and old.stem not in retained:
            old.unlink()
    for category in RANKS:
        for old in (ROOT.parent / "posters").glob(f"{category}-*.webp"):
            if old.name not in covers:
                old.unlink()


def write_renditions(folder, renditions):
    with tempfile.NamedTemporaryFile(
        dir=folder, delete=False, mode="w", encoding="utf-8"
    ) as index:
        json.dump(renditions, index, indent=2, sort_keys=True)
        index.write("\n")
    os.replace(index.name, folder / "index.json")


if __name__ == "__main__":
    main()
