const assert = require("node:assert/strict");
const { createHash, randomInt } = require("node:crypto");
const fs = require("node:fs");
const http = require("node:http");
const path = require("node:path");
const { chromium } = require("playwright-core");

const root = path.resolve(process.argv[2]);
const mime = {
  ".html": "text/html",
  ".js": "text/javascript",
  ".wasm": "application/wasm",
  ".mp4": "video/mp4",
  ".json": "application/json",
};
let disconnected = false;
const mediaRanges = new Map();
const deployment = new Map();
const offlineWorkerPath = /\/sableen-offline(?:-[a-f0-9]{64})?\.js$/;
const server = http.createServer((req, res) => {
  if (disconnected) {
    req.socket.destroy();
    return;
  }
  const pathname = new URL(req.url, "http://localhost").pathname;
  const updateRequest = pathname === '/version.json' || offlineWorkerPath.test(pathname);
  if (updateRequest) {
    console.log('Update request:', pathname, deployment.has(pathname) ? 'fixture' : 'archive');
  }
  if (deployment.has(pathname)) {
    res.writeHead(200, {
      'Content-Type': mime[path.extname(pathname)],
      'Cache-Control': 'no-store',
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'credentialless',
    }).end(deployment.get(pathname));
    return;
  }
  const file = path.resolve(
    root,
    "." + (pathname === "/" ? "/index.html" : decodeURIComponent(pathname)),
  );
  if (
    !file.startsWith(root + path.sep) ||
    !fs.statSync(file, { throwIfNoEntry: false })?.isFile()
  ) {
    res.writeHead(404).end();
    return;
  }
  const size = fs.statSync(file).size;
  const ranges = mediaRanges.get(pathname);
  if (ranges) ranges.push(req.headers.range);
  const headers = {
    "Content-Type": mime[path.extname(file)] || "application/octet-stream",
    "Content-Length": size,
    "Accept-Ranges": "bytes",
    ...(path.extname(file) === '.mp4' || updateRequest ? { 'Cache-Control': 'no-store' } : {}),
    "Cross-Origin-Opener-Policy": "same-origin",
    "Cross-Origin-Embedder-Policy": "credentialless",
  };
  if (req.headers.range) {
    const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range);
    const start = range ? Number(range[1]) : size;
    const end = range?.[2] ? Math.min(size - 1, Number(range[2])) : size - 1;
    if (start > end)
      return res.writeHead(416, { "Content-Range": `bytes */${size}` }).end();
    res.writeHead(206, {
      ...headers,
      "Content-Range": `bytes ${start}-${end}/${size}`,
      "Content-Length": end - start + 1,
    });
    fs.createReadStream(file, { start, end }).pipe(res);
    return;
  }
  res.writeHead(200, headers);
  fs.createReadStream(file).pipe(res);
});

function fullEpisodes(drama) {
  const files = new Map(
    drama.episodes
      .filter(
        (e) =>
          e.sha256 &&
          e.bytes > 0 &&
          e.listedMs > 0 &&
          e.durationMs > 0 &&
          Math.abs(e.listedMs - e.durationMs) <= 1000,
      )
      .map((e) => [e.id, e]),
  );
  return drama.published_ids.map((id) => files.get(id));
}

function publicPreview(drama) {
  return drama.episodes.find(e => e.sha256 && e.bytes > 0 &&
    e.durationMs > 0 && e.durationMs < e.listedMs - 1000 &&
    /^https:\/\/hongguoduanju\.com\/video\/public\/v1_[\w-]{8,128}\/360p\.mp4$/.test(e.url));
}

function readCatalogs() {
  return [["红果短剧", "hongguo"], ["红果漫剧", "comic"]].map(([label, file]) => [
    label,
    JSON.parse(fs.readFileSync(path.join(root, 'assets/assets/catalogs', `${file}.json`), 'utf8')).dramas,
  ]);
}

function playbackSource(episode, renditions, base) {
  const converted = renditions[episode.sha256];
  return new URL(
    converted
      ? `assets/assets/renditions/${converted.sha256}.mp4`
      : episode.url,
    base,
  ).href;
}

function channel(page, name) {
  return page.getByRole('button', { name, exact: true });
}

function selectedChannel(page, name) {
  // Flutter Web exposes the selected segment as the current button.
  return channel(page, name).and(page.locator('[aria-current="true"]'));
}

async function selectChannel(page, name) {
  await channel(page, name).press('Space');
  await selectedChannel(page, name).waitFor();
}

async function selectColumns(page, name) {
  await page.getByRole('tab', { name: '设置', exact: true }).press('Enter');
  await page.getByRole('button', { name: /剧场布局/ }).press('Enter');
  const dialog = page.getByRole('alertdialog');
  await dialog.getByRole('radio', { name, exact: true }).click();
  await dialog.getByRole('radio', { name, exact: true, checked: true }).waitFor();
  await dialog.getByRole('button', { name: '应用', exact: true }).click();
  await dialog.waitFor({ state: 'hidden' });
  await page.getByRole('tab', { name: '剧场', exact: true }).press('Enter');
}

async function openCatalog(page) {
  await page.locator('flt-semantics-placeholder').dispatchEvent('click');
  const input = page.getByRole('searchbox');
  const catalog = page.getByRole('button', { name: '剧场', exact: true });
  const deadline = Date.now() + 30000;
  for (;;) {
    if (await input.isVisible()) return;
    if (await catalog.isVisible()) {
      await catalog.dispatchEvent('click');
      await input.waitFor();
      return;
    }
    assert(Date.now() < deadline, 'The startup player never exposed the catalog');
    // Keep moving until Flutter attaches the player and its hover region.
    await page.mouse.move(80, 70);
    await page.mouse.move(100, 80);
    await new Promise(resolve => setTimeout(resolve, 200));
  }
}

async function searchTitles(page, title, previous) {
  const input = page.getByRole('searchbox');
  await input.click();
  // Flutter focuses the accessibility field before attaching its text editor.
  const editor = page.locator('input:focus[placeholder]');
  if (previous !== undefined) {
    await page.waitForFunction(value => document.activeElement?.value === value,
      previous, { polling: 100 });
  }
  await editor.fill(title);
  await editor.press('Enter');
}

async function checkPlaybackControls(page, publisher) {
  await page.mouse.move(85, 80);
  if (publisher === '红果短剧') {
    await page.getByRole('button', { name: '1×', exact: true }).press('Enter');
    await page.getByText('1.25×', { exact: true }).last().click();
  }
  await page.waitForFunction(
    () => document.querySelector('video')?.playbackRate === 1.25,
  );
  if (publisher === '红果漫剧' && await page.evaluate(() => document.pictureInPictureEnabled)) {
    await page.getByRole('button', { name: '更多播放设置' }).press('Enter');
    await page.getByLabel(/小窗播放/).first().press('Enter');
    await page.waitForFunction(
      () => document.pictureInPictureElement?.tagName === 'VIDEO',
    );
    const time = await page.evaluate(() => document.pictureInPictureElement.currentTime);
    await page.waitForFunction(
      (t) => document.pictureInPictureElement?.currentTime > t + 0.4,
      time,
    );
    await page.evaluate(() => document.exitPictureInPicture());
    console.log('Verified picture-in-picture playback');
  }
}

async function openPausedQualityPicker(page) {
  await page.mouse.move(110, 90);
  await page.getByRole('button', { name: '暂停', exact: true }).last().evaluate(el => el.click());
  await page.waitForFunction(() => document.querySelector('video')?.paused === true);
  await page.getByRole('button', { name: '播放', exact: true }).last().waitFor();
  const before = await page.locator('video').evaluate(v => ({
    width: v.videoWidth,
    height: v.videoHeight,
    time: v.currentTime,
  }));
  const label = `${Math.min(before.width, before.height)}P`;
  await page.getByRole('button', { name: label, exact: true }).evaluate(el => el.click());
  return before;
}

async function checkPreviews(page, catalogs) {
  const sources = JSON.parse(fs.readFileSync(
    path.join(root, 'assets/assets/publishers/flickreels-sources.json'), 'utf8',
  ));
  const excluded = new Set(sources.flatMap(s => [s.catalogId, s.editionId]));
  for (const [publisher, dramas] of catalogs) {
    const candidates = dramas.filter(d =>
      !excluded.has(d.id) && publicPreview(d) && !fullEpisodes(d).some(Boolean));
    assert(candidates.length >= 3, `Too few official previews in ${publisher}`);
    await selectChannel(page, publisher);
    for (let i = 0; i < 3; i++) {
      const [drama] = candidates.splice(randomInt(candidates.length), 1);
      const preview = publicPreview(drama);
      await searchTitles(page, drama.title);
      await page.getByRole('button', { name: drama.title }).first().press('Enter');
      try {
        await page.waitForFunction(({url, listedMs}) => {
          const video = document.querySelector('video');
          if (video?.currentSrc !== url || video.videoWidth <= 0) return false;
          const actual = video.duration * 1000;
          const tolerance = Math.max(1000, Math.min(5000, Math.floor(listedMs / 20)));
          return Number.isFinite(actual) && actual > 0 &&
            video.currentTime >= (actual >= listedMs - tolerance ? 12 : 3);
        }, {url: preview.url, listedMs: preview.listedMs}, {timeout: 60000});
      } catch (error) {
        const state = await page.locator('video').evaluateAll((videos, url) => videos.map(v => ({
          expectedSource: v.currentSrc === url, ready: v.readyState,
          paused: v.paused, muted: v.muted, error: v.error?.code,
          position: v.currentTime, duration: v.duration,
        })), preview.url);
        console.error('Hongguo playback state', drama.title, state);
        throw error;
      }
      const {width, height, duration} = await page.locator('video').evaluate(video => ({
        width: video.videoWidth, height: video.videoHeight, duration: video.duration,
      }));
      console.log('Verified Hongguo video', drama.title, `${width}×${height}`, `${duration}s`);
      if (i === 0) {
        await checkPlaybackControls(page, publisher);
        await openPausedQualityPicker(page);
        await page.getByText(`本集仅提供 ${width}×${height}`, { exact: false }).waitFor();
        await page.keyboard.press('Escape');
      }
      await page.mouse.move(85, 80);
      await page.getByRole('button', { name: '返回', exact: true }).first().evaluate(el => el.click());
      await page.getByRole('tab', { name: '历史纪录' }).waitFor();
    }
  }
}

async function checkOnlineDiscovery(browser, url) {
  const context = await browser.newContext({ locale: 'zh-CN', serviceWorkers: 'block' });
  const page = await context.newPage();
  try {
    const title = "实时榜单分集验证";
    const id = "7810000000000000000";
    const bundled = JSON.parse(
      fs.readFileSync(
        path.join(root, "assets/assets/catalogs/hongguo.json"),
        "utf8",
      ),
    ).dramas[0];
    const titles = [
      {
        id, title, tags: ['家庭'], episode_count: 80, cover: null,
        guest_keys: ['v1_firstkey', 'v1_secondkey'], comic: false,
      },
      {
        id: bundled.id, title: bundled.title, tags: [],
        episode_count: bundled.published_ids.length,
        guest_keys: ['first', 'v1_guesttest4'], comic: false,
      },
    ];
    await context.route(new URL('api/discovery', url).href, route =>
      route.fulfill({ json: { updated: Math.floor(Date.now() / 1000), titles } }));
    const endpoint = new URL('api/search', url);
    const isSearch = target => target.origin === endpoint.origin && target.pathname === endpoint.pathname;
    await context.route(isSearch, route => {
      const query = new URL(route.request().url()).searchParams.get('query');
      const matches = titles.filter(entry => entry.title === query);
      return route.fulfill({
        json: { query, page: 1, total: matches.length, pages: 1, has_more: false, titles: matches },
      });
    });
    await context.route(new URL(`api/series/${id}/cast`, url).href, (route) =>
      route.fulfill({
        json: [
          { id: "7910000000000000000", name: "测试演员", role: "饰 角色" },
        ],
      }),
    );
    async function search(query, previous) {
      await Promise.all([
        page.waitForResponse(response => {
          const target = new URL(response.url());
          return isSearch(target) && target.searchParams.get('query') === query && response.ok();
        }),
        searchTitles(page, query, previous),
      ]);
    }
    await page.goto(url);
    await openCatalog(page);
    await search(title, '');
    const card = page.getByRole("button", { name: new RegExp(title) });
    await card.press("Enter");
    await page.getByText("暂无片源", { exact: true }).waitFor();
    await page.getByRole("button", { name: "剧目简介" }).press("Enter");
    await page.getByText(/测试演员/).waitFor();
    const closeDetails = page.getByRole("button", { name: "关闭", exact: true });
    await closeDetails.press("Enter");
    await closeDetails.waitFor({ state: "hidden" });
    await page.getByRole("button", { name: "剧目简介" }).waitFor();
    assert.equal(await page.getByRole("button", { name: /官网观看/ }).count(), 0);
    assert.equal(context.pages().length, 1);
    await page.keyboard.press("Escape");
    await page.getByRole("dialog").waitFor({ state: "hidden" });
    await search(bundled.title, title);
    const preview = publicPreview(bundled);
    if (preview) {
      const requests = [];
      await context.route(preview.url, route => {
        requests.push(route.request().url());
        return route.abort();
      });
      await page.getByRole('button', { name: bundled.title }).first().press('Enter');
      await page.getByText('在线播放需要浏览器启用 Service Worker', {exact: true}).waitFor();
      assert.deepEqual(requests, []);
      assert.deepEqual(await page.locator('video').evaluateAll(videos => videos.map(v => v.currentSrc).filter(Boolean)), []);
    }
  } catch (error) {
    const visible = await page.locator('body').ariaSnapshot({ timeout: 2000 }).catch(() => null);
    if (visible) console.error('Online catalog state:\n' + visible.slice(0, 6000));
    throw error;
  } finally {
    await context.close();
  }
}

// The fixture is a fast-start MP4. Count the ranges received by the actual
// origin so a worker cache hit cannot be confused with a second download.
async function checkStagedRanges(element, upcoming) {
  // A seek can trigger `waiting` and raise the lookahead reserve to 12s of
  // wall time. Give Chrome enough headroom on this short, high-bitrate clip
  // to observe both stages before playback crosses the next threshold.
  const initial = await element.evaluate(v => {
    v.playbackRate = 0.25;
    return v.currentSrc;
  });
  const state = () => element.evaluate((v, source) => ({
    sameEpisode: v.currentSrc === source,
    position: v.currentTime, duration: v.duration, paused: v.paused, rate: v.playbackRate,
    buffered: Array.from({length: v.buffered.length}, (_, i) => [v.buffered.start(i), v.buffered.end(i)]),
  }), initial);
  const endOffsets = () => upcoming.map(key => {
    let offset = 0;
    for (const range of mediaRanges.get(key)) {
      const match = /^bytes=(\d+)-(\d+)$/.exec(range);
      assert(match, `Expected a bounded prefetch range, got ${range}`);
      assert.equal(Number(match[1]), offset, 'Duplicate or missing media bytes');
      offset = Number(match[2]) + 1;
    }
    return offset;
  });
  const block = 512 * 1024;
  assert(endOffsets().every(end => end <= block), 'Unexpected prefix before the halfway point');
  let previous = [0, 0, 0];
  for (const fraction of [0.51, 0.81]) {
    await element.evaluate((v, value) => { v.currentTime = v.duration * value; }, fraction);
    const deadline = Date.now() + 10000;
    for (;;) {
      const ends = endOffsets();
      if (ends.every((end, i) => end > previous[i]) && ends[0] > ends[1] && ends[1] > ends[2]) {
        const playback = await state();
        assert(playback.sameEpisode, 'Playback advanced before the prefix check completed');
        const position = playback.position / playback.duration;
        assert(position >= fraction - 0.01 && position < (fraction < 0.8 ? 0.8 : 1),
          `Missed the ${fraction} prefetch stage at ${position}`);
        console.log('Staged prefetch', fraction, ends, 'at', playback.position);
        previous = ends;
        break;
      }
      if (Date.now() >= deadline) {
        console.error('Staged range state', await state(), upcoming.map(key => mediaRanges.get(key)));
        assert.fail(`No prefix growth at ${fraction}: ${previous} -> ${ends}`);
      }
      await new Promise(resolve => setTimeout(resolve, 50));
    }
  }
  await element.evaluate(v => { v.playbackRate = 1; });
  return previous[0];
}

async function checkPortraitStage(page) {
  const original = page.viewportSize();
  try {
    for (const [width, height] of [[360, 800], [900, 1280], [1600, 900]]) {
      await page.setViewportSize({width, height});
      await page.waitForFunction(() => {
        const v = document.querySelector('video');
        if (!v?.paused || v.videoWidth * 16 !== v.videoHeight * 9) return false;
        const r = v.getBoundingClientRect();
        const width = Math.min(innerWidth, innerHeight * 9 / 16);
        return Math.abs(r.width - width) < 2 && Math.abs(r.height - width * 16 / 9) < 2 &&
          Math.abs(r.left + r.width / 2 - innerWidth / 2) < 2 &&
          Math.abs(r.top + r.height / 2 - innerHeight / 2) < 2;
      }, null, {timeout: 8000});
    }
    console.log('Verified centered 9:16 playback in phone, tablet and desktop viewports.');
  } finally {
    await page.setViewportSize(original);
  }
}

async function checkPlaybackKeys(page, element, previous, next) {
  const waitForEpisode = source => page.waitForFunction(
    ({ video, source }) => video.isConnected && video.currentSrc === source &&
      !video.paused && video.videoWidth > 0 && video.currentTime > .25,
    {video: element, source},
  );
  await page.keyboard.press('Space');
  await page.waitForFunction(v => v.paused && !v.seeking, element);
  const start = await element.evaluate(v => v.currentTime);
  const {width, height} = page.viewportSize();
  const expectSeek = delta => page.waitForFunction(
      ({v, target}) => v.paused && !v.seeking && Math.abs(v.currentTime - target) < .55,
      {v: element, target: start + delta},
  );
  await page.keyboard.press('ArrowRight');
  await expectSeek(5);
  await page.keyboard.press('ArrowLeft');
  await expectSeek(0);
  await page.mouse.click(width * .85, height * .5);
  await expectSeek(5);
  await page.mouse.click(width * .15, height * .5);
  await expectSeek(0);
  await page.keyboard.press('ArrowRight');
  await page.keyboard.press('ArrowRight');
  await expectSeek(10);
  await page.keyboard.press('Space');
  await waitForEpisode(next);
  await page.keyboard.press('ArrowUp');
  await waitForEpisode(previous);
  await page.keyboard.press('ArrowDown');
  await waitForEpisode(next);
  console.log('Verified pause, five-second seeks by key and pointer, and episode keys.');
}

async function checkEpisodeTransition(browser, url, drama, renditions) {
  const episodes = fullEpisodes(drama);
  const index = episodes.findIndex(Boolean);
  assert(
    index >= 0 && episodes[index + 1],
    `Two consecutive full episodes are needed to verify autoplay for ${drama.title}`,
  );
  const upcoming = process.env.SABLEEN_VERIFY_PREFETCH === 'true'
    ? episodes.slice(index + 1, index + 4)
        .map(e => new URL(playbackSource(e, renditions, url)).pathname)
    : [];
  const context = await browser.newContext({ locale: 'zh-CN' });
  for (const key of upcoming) mediaRanges.set(key, []);
  try {
    const page = await context.newPage();
    await page.goto(url);
    await openCatalog(page);
    await searchTitles(page, drama.title);
    await page
      .getByRole("button", { name: drama.title, exact: false })
      .first()
      .press("Enter");
    await page.waitForFunction(
      () => document.querySelector("video")?.currentTime > 0.25,
    );
    const element = await page.locator("video").elementHandle();
    const original = await element.evaluate((v) => v.currentSrc);
    assert.equal(original, playbackSource(episodes[index], renditions, url));
    const next = playbackSource(episodes[index + 1], renditions, url);
    const prefix = upcoming.length ? await checkStagedRanges(element, upcoming) : 0;
    // Trigger the real ended event and observe the next source playing in the same view.
    await element.evaluate((v) => {
      v.currentTime = v.duration - 0.5;
    });
    await page.waitForFunction(
      ({ element, next }) =>
        element.isConnected &&
        element.currentSrc === next &&
        !element.paused &&
        element.videoWidth > 0 &&
        element.currentTime > 0.25,
      { element, next },
    );
    if (prefix) {
      const ranges = mediaRanges.get(upcoming[0]);
      const tail = `bytes=${prefix}-${episodes[index + 1].bytes - 1}`;
      const deadline = Date.now() + 5000;
      while (!ranges.includes(tail) && Date.now() < deadline) {
        await new Promise(resolve => setTimeout(resolve, 50));
      }
      assert.equal(ranges.filter(r => r?.startsWith('bytes=0-')).length, 1);
      assert.equal(ranges.at(-1), tail, 'Playback did not continue at the cached boundary');
      console.log('Verified three staged prefixes and autoplay after', prefix, 'cached bytes.');
      mediaRanges.clear();
      await checkPlaybackKeys(page, element, original, next);
    }
    const { width, height } = await page.evaluate(() => ({
      width: innerWidth,
      height: innerHeight,
    }));
    await page.mouse.move(width / 2, height * 0.35);
    await page.mouse.down();
    await page.mouse.move(width / 2, height * 0.65, { steps: 8 });
    await page.mouse.up();
    await page.waitForFunction(
      ({ element, original }) =>
        element.isConnected &&
        element.currentSrc === original &&
        !element.paused &&
        element.currentTime > 0.25,
      { element, original },
    );
    await page.mouse.move(width / 2, height * 0.65);
    await page.mouse.down();
    await page.mouse.move(width / 2, height * 0.35, { steps: 8 });
    await page.mouse.up();
    await page.waitForFunction(
      ({ element, next }) =>
        element.isConnected &&
        element.currentSrc === next &&
        !element.paused &&
        element.videoWidth > 0 &&
        element.currentTime > 0.25,
      { element, next },
    );
    await page.mouse.move(80, 75);
    await page.getByRole("button", { name: "选集" }).press("Enter");
    if (index % 15 === 14) {
      const start = index + 2;
      await page
        .getByRole("button", {
          name: `${start}–${Math.min(start + 14, episodes.length)}`,
          exact: true,
        })
        .press("Enter");
      await page
        .getByRole("button", {
          name: `${start - 15}–${start - 1}`,
          exact: true,
        })
        .press("Enter");
    }
    // The accessible name includes the episode's current resume point.
    await page
      .getByRole("dialog")
      .getByRole("button", { name: episodes[index].title })
      .press("Enter");
    await page.waitForFunction(
      ({ element, original }) =>
        element.isConnected &&
        element.currentSrc === original &&
        !element.paused &&
        element.currentTime > 0.25,
      { element, original },
    );
  } finally {
    mediaRanges.clear();
    await context.close();
  }
}

async function workerState(page) {
  return page.evaluate(async () => {
    const workers = navigator.serviceWorker;
    const registration = await workers.getRegistration();
    const state = worker => worker && `${new URL(worker.scriptURL).pathname} (${worker.state})`;
    return {
      controller: state(workers.controller),
      installing: state(registration?.installing),
      waiting: state(registration?.waiting),
      active: state(registration?.active),
      caches: await caches.keys(),
      storage: await navigator.storage.estimate(),
    };
  });
}

async function installPreviousShell(page) {
  // Only the predecessor is synthetic. Upgrade to the exact archived worker,
  // without reserving space for two copies of the fonts, Wasm and catalogs.
  const index = fs.readFileSync(path.join(root, 'index.html'));
  const integrity = 'sha256-' + createHash('sha256').update(index).digest('base64');
  const template = fs.readFileSync(path.join(__dirname, '../offline_worker.js'), 'utf8');
  deployment.set('/sableen-offline.js', template
    .replace('__SABLEEN_ASSETS__', JSON.stringify([['index.html', integrity, index.length]]))
    .replace('__SABLEEN_VERSION__', 'previous'));
  const scope = await page.evaluate(async () => {
    const registration = await navigator.serviceWorker.register(
      new URL('sableen-offline.js', document.baseURI), {updateViaCache: 'none'},
    );
    return registration.scope;
  });
  await page.waitForFunction(() => {
    const worker = navigator.serviceWorker.controller;
    return worker?.scriptURL.endsWith('/sableen-offline.js') && worker.state === 'activated';
  }, undefined, {polling: 200, timeout: 120000});
  const previous = `sableen-shell:${scope}:previous`;
  assert.deepEqual(await page.evaluate(() => caches.keys()), [previous]);
  return previous;
}

async function checkUpdate(page) {
  const releaseEndpoint = 'https://api.github.com/repos/HyperionAura/Sableen/releases/latest';
  const version = JSON.parse(fs.readFileSync(path.join(root, 'version.json'), 'utf8'));
  assert.match(version.offline_worker, /^sableen-offline-[a-f0-9]{64}\.js$/);
  const next = {...version, build_number: String(Number(version.build_number) + 1)};
  if (next.build_number === '100') {
    const code = version.version.split('.').reduce((v, n) => v * 100 + Number(n), 0) + 1;
    next.version = `${Math.floor(code / 10000)}.${Math.floor(code / 100) % 100}.${code % 100}`;
    next.build_number = '1';
  }
  // A failed installing worker disappears from getRegistration() before the
  // app renders its error. Retain Chrome's lifecycle and error details.
  const session = await page.context().newCDPSession(page);
  const transitions = new Map();
  session.on('ServiceWorker.workerVersionUpdated', ({versions}) => {
    for (const {scriptURL, versionId, status} of versions) {
      if (!offlineWorkerPath.test(scriptURL)) continue;
      const states = transitions.get(versionId) ?? [];
      if (states.at(-1) !== status) states.push(status);
      transitions.set(versionId, states);
    }
  });
  session.on('ServiceWorker.workerErrorReported', ({errorMessage}) => {
    console.error('Worker error:', errorMessage);
  });
  try {
    await session.send('ServiceWorker.enable');
    const previous = await installPreviousShell(page);
    // Routing disables Chrome's HTTP cache. Scope it to the manual GitHub
    // check, after the range tests and before the real worker update.
    const advertised = `${next.version}+${next.build_number}`;
    await page.route(releaseEndpoint, route => route.fulfill({
      headers: {'Access-Control-Allow-Origin': '*'},
      json: {tag_name: `v${advertised}`, draft: false, prerelease: false, assets: [], body: 'Web update'},
    }));
    await page.getByRole('tab', {name: /设置/}).press('Enter');
    await page.getByRole('button', {name: /关于软件/}).press('Enter');
    const check = page.getByRole('button', {name: '检查更新', exact: true});
    await check.waitFor(); // The startup check may still be running.
    await Promise.all([
      page.waitForResponse(releaseEndpoint, {timeout: 10000}),
      check.press('Enter'),
    ]);
    await page.getByLabel(`发现新版本 ${advertised}`).waitFor({timeout: 10000});
    await page.unroute(releaseEndpoint);
    const reload = page.getByRole('button', {name: '更新并刷新', exact: true});
    const unavailable = page.getByLabel(/当前站点尚未部署可用更新/);
    const versionUrl = new URL('/version.json', page.url()).href;
    async function requestUpdate(expected) {
      const [response] = await Promise.all([
        page.waitForResponse(versionUrl, {timeout: 10000}),
        reload.evaluate(button => button.click()),
      ]);
      assert.equal(response.status(), 200);
      assert.deepEqual(await response.json(), expected);
    }
    await requestUpdate(version);
    await unavailable.waitFor({timeout: 10000});
    assert.deepEqual(await page.evaluate(() => caches.keys()), [previous]);

    // Keep the predecessor at the fixed URL. The deployment metadata must
    // direct the app to the exact worker shipped in the archive.
    deployment.set('/version.json', JSON.stringify(next));
    const before = await page.evaluate(() => performance.timeOrigin);
    await requestUpdate(next);
    await unavailable.waitFor({state: 'hidden', timeout: 5000});
    // openCatalog removed the old document's semantics placeholder. A failed
    // installation restores the error instead of navigating to a new document.
    const mounted = page.locator('flt-semantics-placeholder');
    await mounted.or(unavailable).first().waitFor({state: 'attached', timeout: 120000});
    assert.equal(await unavailable.count(), 0, 'The app rejected the deployed update');
    assert.notEqual(await page.evaluate(() => performance.timeOrigin), before, 'No new document');
    const state = await workerState(page);
    assert.equal(state.controller, `/${version.offline_worker} (activated)`);
    const shells = state.caches.filter(k => k.startsWith('sableen-shell:'));
    const revision = version.offline_worker.slice('sableen-offline-'.length, -'.js'.length);
    assert.deepEqual(shells, [previous.replace(/previous$/, revision)]);
    console.log('Verified About, deployment checks and offline worker activation');
  } catch (error) {
    console.error('Worker transitions', Object.fromEntries(transitions));
    console.error('Update worker state', await workerState(page).catch(() => null));
    console.error('Update page state', await page.locator('body').ariaSnapshot({timeout: 2000}).catch(() => null));
    throw error;
  } finally {
    deployment.clear();
    await session.detach();
  }
}

async function checkStreamingRanges(browser, appUrl) {
  // One second of mono PCM. Make the origin cacheable so a second play must
  // reach the server through the app's no-store worker.
  const wav = Buffer.alloc(44 + 16000);
  wav.write('RIFF', 0); wav.writeUInt32LE(wav.length - 8, 4);
  wav.write('WAVEfmt ', 8); wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20); wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(8000, 24); wav.writeUInt32LE(16000, 28);
  wav.writeUInt16LE(2, 32); wav.writeUInt16LE(16, 34);
  wav.write('data', 36); wav.writeUInt32LE(wav.length - 44, 40);
  const ranges = [];
  const credentials = [];
  const publisher = http.createServer((req, res) => {
    ranges.push(req.headers.range);
    if (req.headers.cookie || req.headers.authorization) credentials.push(req.url);
    const match = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || '');
    const start = match ? Number(match[1]) : 0;
    const end = match?.[2] ? Math.min(Number(match[2]), wav.length - 1) : wav.length - 1;
    res.writeHead(match ? 206 : 200, {
      'Content-Type': 'audio/wav', 'Content-Length': end - start + 1,
      'Access-Control-Allow-Origin': '*', 'Accept-Ranges': 'bytes',
      'Cache-Control': 'public, max-age=86400',
      ...(match ? {'Content-Range': `bytes ${start}-${end}/${wav.length}`} : {}),
    }).end(wav.subarray(start, end + 1));
  });
  await new Promise(resolve => publisher.listen(0, '127.0.0.1', resolve));
  const context = await browser.newContext({ locale: 'zh-CN' });
  try {
    await context.addCookies([{ name: 'test', value: 'media', url: appUrl }]);
    const page = await context.newPage();
    // Service worker and bootstrap state can change while Chromium throttles
    // rendering. Keep these checks independent of animation frames.
    const waitForMediaBootstrap = () => page.waitForFunction(
      () => typeof window.sableenMediaReady === 'function',
      undefined, { polling: 200 },
    );
    for (let i = 0; i < 2; i++) {
      await page.goto(appUrl);
      await waitForMediaBootstrap();
      assert.equal(await page.evaluate(() => window.sableenMediaReady()), true);
      // Leave the startup player before measuring the local range requests.
      // An unrelated live stream can keep the outgoing worker busy on upgrade.
      await openCatalog(page);
      const before = ranges.length;
      await page.evaluate(async url => {
        const audio = new Audio(url);
        audio.muted = true;
        document.body.appendChild(audio);
        try {
          await audio.play();
        } finally {
          audio.pause();
          audio.removeAttribute('src');
          audio.load();
          audio.remove();
        }
      }, `http://127.0.0.1:${publisher.address().port}/sample.wav`);
      assert(ranges.length > before && ranges.slice(before).every(Boolean), 'Expected fresh byte ranges');
      const previous = ranges.length;
      const length = await page.evaluate(url => new Promise((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        xhr.open('GET', url);
        xhr.responseType = 'arraybuffer';
        xhr.setRequestHeader('Cache-Control', 'no-store');
        xhr.setRequestHeader('Range', 'bytes=0-43');
        xhr.onload = () => resolve(xhr.response.byteLength);
        xhr.onerror = () => reject(new Error('Cross-origin segment request failed'));
        xhr.send();
      }), `http://127.0.0.1:${publisher.address().port}/segment`);
      assert.equal(length, 44);
      assert(ranges.slice(previous).includes('bytes=0-43'), 'Expected a fresh segment request');
      assert.deepEqual(credentials, [], 'Media requests must omit credentials');
      assert.deepEqual(await page.evaluate(() => caches.keys()), []);
    }
    await checkUpdate(page);
    await context.setOffline(true);
    const offline = await page.reload({waitUntil: 'domcontentloaded'});
    assert(offline?.ok() && offline.fromServiceWorker(), 'Offline navigation missed the updated shell');
    await waitForMediaBootstrap();
    assert.equal(await page.evaluate(() => window.sableenMediaReady()), true);
    await openCatalog(page);
    await selectedChannel(page, '猜你喜欢').waitFor();
    console.log('Verified offline startup and catalog after the upgrade');
  } finally {
    await context.close();
    publisher.close();
  }
}

async function test() {
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const browser = await chromium.launch({ channel: "chrome" });
  try {
    const url = `http://127.0.0.1:${server.address().port}/`;
    const previewsOnly = process.env.SABLEEN_VERIFY_PREVIEWS === 'only';
    if (!previewsOnly) {
      await checkStreamingRanges(browser, url);
      await checkOnlineDiscovery(browser, url);
    }
    const catalogs = readCatalogs();
    const charts = catalogs.map(([label, dramas]) => [label, dramas[0]]);
    const renditions = JSON.parse(fs.readFileSync(
      path.join(root, 'assets/assets/renditions/index.json'), 'utf8',
    ));
    const verifyPlayback = !previewsOnly && process.env.SABLEEN_VERIFY_PLAYBACK !== 'false';
    // Finish the isolated autoplay check before allocating another Flutter
    // renderer, Wasm worker pool and video decoder for the main session.
    if (verifyPlayback) {
      await checkEpisodeTransition(browser, url, charts[0][1], renditions);
    }
    const context = await browser.newContext({
      locale: 'zh-CN',
      viewport: { width: 1000, height: 780 },
    });
    const page = await context.newPage();
    const errors = [];
    page.on("pageerror", (error) => errors.push(error.message));
    page.on("requestfailed", (req) =>
      console.error(
        "Request failed",
        new URL(req.url()).hostname,
        req.failure()?.errorText,
      ),
    );
    page.on("response", (res) => {
      if (res.status() < 400) return;
      const target = new URL(res.url());
      if (target.origin === new URL(url).origin) {
        // The static server deliberately exercises the local catalog fallback.
        if (res.status() === 404 && ['/api/discovery', '/api/search'].includes(target.pathname)) return;
        errors.push(`HTTP ${res.status()} ${target.pathname}`);
      } else {
        console.error('HTTP', res.status(), target.hostname);
      }
    });
    await page.goto(`http://127.0.0.1:${server.address().port}`);
    await openCatalog(page);
    if (previewsOnly) {
      await checkPreviews(page, catalogs);
      assert.deepEqual(errors, []);
      return;
    }
    const recommended = selectedChannel(page, '猜你喜欢');
    await recommended.waitFor();
    await selectChannel(page, '红果短剧');
    await selectChannel(page, '红果漫剧');
    await selectChannel(page, '猜你喜欢');
    const cards = charts.map(([, drama]) =>
      page.getByRole("button", { name: drama.title, exact: false }).first(),
    );
    const bookmarks = page.getByRole('button', {name: '收藏剧目', exact: true});
    await bookmarks.nth(1).waitFor();
    const firstRow = await Promise.all([0, 1].map(i => bookmarks.nth(i).boundingBox()));
    assert(
      firstRow.every((box) => box && box.y >= 0 && box.y + box.height < 780),
    );
    assert(
      Math.abs(firstRow[0].y - firstRow[1].y) < 2 &&
        firstRow[0].x < firstRow[1].x,
    );
    await selectColumns(page, "一列");
    await bookmarks.nth(1).waitFor();
    const singleColumn = await Promise.all([0, 1].map(i => bookmarks.nth(i).boundingBox()));
    assert(
      singleColumn.every(Boolean) &&
        Math.abs(singleColumn[0].x - singleColumn[1].x) < 2 &&
        singleColumn[0].y < singleColumn[1].y,
    );
    await selectColumns(page, "两列");
    await searchTitles(page, charts[0][1].title);
    const addFavorite = cards[0].getByRole("button", { name: "收藏剧目", exact: true });
    const removeFavorite = cards[0].getByRole("button", {
      name: "取消收藏",
      exact: true,
    });
    try {
      await addFavorite.press('Enter');
      await removeFavorite.waitFor();
      await page.reload();
      await openCatalog(page);
      await recommended.waitFor();
      await page.getByRole('tab', { name: '收藏', exact: true }).press('Enter');
      await page.getByRole('tab', { name: '收藏', exact: true, selected: true }).waitFor();
      await cards[1].waitFor({ state: 'hidden' });
      await removeFavorite.waitFor();
      await removeFavorite.dispatchEvent('click');
      await cards[0].waitFor({ state: 'hidden' });
      await page.getByRole('status', { name: '没有匹配的收藏', exact: true }).waitFor();
    } catch (error) {
      const visible = await page.locator('body').ariaSnapshot({ timeout: 2000 }).catch(() => null);
      if (visible) console.error('Favorites state:\n' + visible.slice(0, 6000));
      throw error;
    }
    await page.getByRole('tab', { name: '剧场', exact: true }).press('Enter');
    await page.getByRole('tab', { name: '剧场', exact: true, selected: true }).waitFor();
    await recommended.waitFor();
    assert.deepEqual(errors, []);
    if (!verifyPlayback) {
      if (process.env.SABLEEN_VERIFY_PREVIEWS === 'true') {
        await checkPreviews(page, catalogs);
        assert.deepEqual(errors, []);
        return;
      }
      const unavailable = catalogs.flatMap(([, dramas]) => dramas)
        .find(drama => !publicPreview(drama) && !fullEpisodes(drama).some(Boolean));
      if (unavailable) {
        await searchTitles(page, unavailable.title);
        await page.getByRole('button', { name: unavailable.title }).first().press('Enter');
        const picker = page.getByRole("dialog");
        await picker.waitFor();
        if (unavailable.episode_count > 15)
          await picker
            .getByRole("button", { name: "1–15", exact: true })
            .waitFor();
        assert.equal(await picker.getByRole("button", { name: /官网观看/ }).count(), 0);
        assert.equal(context.pages().length, 1);
      }
      console.log(
        "Verified the Web catalog, streaming cache policy, and offline shell. Live publisher playback was skipped.",
      );
      return;
    }
    const titles = charts.map(([label, drama]) => {
      const episode = fullEpisodes(drama).find(Boolean);
      assert(
        episode,
        `No full episode for playback verification of ${drama.title}`,
      );
      return [
        label,
        drama.title,
        episode,
        drama.episode_count,
        drama.published_ids.indexOf(episode.id),
      ];
    });
    const savedSizes = new Map();
    for (const [publisher, title, episode, total, index] of titles) {
      console.log("Testing", publisher, title);
      await selectChannel(page, publisher);
      await searchTitles(page, title);
      await page
        .getByRole("button", { name: title, exact: false })
        .first()
        .press("Enter");
      await page.waitForFunction(
        () => {
          const video = document.querySelector("video");
          return video?.currentTime >= 1 && video.videoWidth > 0;
        },
        null,
        { timeout: 45000 },
      );
      await page.mouse.move(80, 60);
      await page.getByRole("button", { name: "选集" }).press("Enter");
      if (total > 15) {
        const first = Math.floor(index / 15) * 15 + 1;
        await page
          .getByRole("button", {
            name: `${first}–${Math.min(first + 14, total)}`,
            exact: true,
          })
          .waitFor();
      } else {
        await page
          .getByText(`全 ${total} 集`, { exact: false })
          .first()
          .waitFor();
      }
      assert(
        (await page.locator("body").ariaSnapshot()).includes(`全 ${total} 集`),
      );
      await page.keyboard.press("Escape");
      let saved = episode;
      await checkPlaybackControls(page, publisher);
      if (publisher === "红果短剧") {
        await page
          .locator("video")
          .first()
          .evaluate((v) => {
            v.currentTime = v.duration * 0.45;
          });
        await page.waitForFunction(() => {
          const v = document.querySelector("video");
          return v?.currentTime >= v?.duration * 0.5;
        });
        await page.mouse.move(60, 60);
        await page
          .getByRole("button", { name: "返回", exact: true })
          .first()
          .evaluate((el) => el.click());
        await page
          .getByRole("button", { name: title, exact: false })
          .first()
          .press("Enter");
        await page.waitForFunction(
          () => {
            const v = document.querySelector("video");
            return v && !v.paused && !v.seeking && v.currentTime >= v.duration * 0.45;
          },
          null,
          { timeout: 4500 },
        );
      }
      if (episode.encodings?.length > 1) {
        const alternate = episode.encodings.find(
          (f) => f.sha256 !== episode.sha256,
        );
        const before = await openPausedQualityPicker(page);
        await page.getByText(`正在播放 ${before.width}×${before.height}`).waitFor();
        await page
          .getByRole("button", { name: `${alternate.width}×${alternate.height}` })
          .evaluate(el => el.click());
        await page.waitForFunction(
          ({ width, height, time }) => {
            const v = document.querySelector("video");
            return (
              v?.paused &&
              v.videoWidth === width &&
              v.videoHeight === height &&
              Math.abs(v.currentTime - time) < 0.75
            );
          },
          { ...alternate, time: before.time },
        );
        saved = alternate;
        savedSizes.set(title, [alternate.width, alternate.height]);
        if (process.env.SABLEEN_VERIFY_PREFETCH === 'true' && alternate.height > alternate.width) {
          await checkPortraitStage(page);
        }
      }
      await page.mouse.move(70, 70);
      await page
        .getByRole("button", { name: "离线下载" })
        .first()
        .press("Enter");
      await page
        .getByRole("button", { name: `下载 ${episode.title}`, exact: true })
        .press("Enter");
      const downloadedSize = episode.encodings?.find(
        (f) => f.sha256 === saved.sha256,
      );
      const suffix = downloadedSize
        ? ` · ${downloadedSize.width}×${downloadedSize.height}`
        : "";
      await page
        .getByRole("group", {
          name: `${title} · ${episode.title}${suffix} 已保存`,
          exact: true,
        })
        .waitFor();
      const digest = renditions[saved.sha256]?.sha256 ?? saved.sha256;
      assert.equal(
        await page.evaluate(async (hash) => {
          const cache = await caches.open("sableen-episodes-v1");
          const response = await cache.match(
            new URL(`media/${hash}.mp4`, document.baseURI),
          );
          const bytes = await response.arrayBuffer();
          const verified = new Uint8Array(
            await crypto.subtle.digest("SHA-256", bytes),
          );
          return Array.from(verified, (b) =>
            b.toString(16).padStart(2, "0"),
          ).join("");
        }, digest),
        digest,
      );
      await page.keyboard.press("Escape");
      await page.mouse.move(100, 70);
      assert.equal(page.context().pages().length, 1);
      await page
        .getByRole("button", { name: "返回", exact: true })
        .first()
        .evaluate((el) => el.click());
      await page.getByRole("tab", { name: "历史纪录" }).waitFor();
    }
    await page.reload();
    await openCatalog(page);
    await page.getByRole("tab", { name: "历史纪录" }).press("Enter");
    for (const [, title] of titles)
      await page
        .getByRole("button", { name: title, exact: false })
        .first()
        .waitFor();
    disconnected = true;
    await page.context().setOffline(true);
    await page.close();
    const offlinePage = await context.newPage();
    offlinePage.on("pageerror", (error) => errors.push(error.message));
    await offlinePage.goto(`http://127.0.0.1:${server.address().port}`);
    await openCatalog(offlinePage);
    for (const [, title] of titles) {
      await offlinePage.getByRole("button", { name: "下载", exact: true }).press("Enter");
      await offlinePage
        .getByRole("button", { name: title, exact: false })
        .first()
        .press("Enter");
      await offlinePage.waitForFunction(() => {
        const v = document.querySelector("video");
        return (
          v?.currentSrc.startsWith("blob:") &&
          v.videoWidth > 0 &&
          v.currentTime > 0.5
        );
      });
      if (savedSizes.has(title)) {
        assert.deepEqual(
          await offlinePage
            .locator("video")
            .first()
            .evaluate((v) => [v.videoWidth, v.videoHeight]),
          savedSizes.get(title),
        );
      }
      await offlinePage.mouse.move(80, 60);
      await offlinePage
        .getByRole("button", { name: "返回", exact: true })
        .first()
        .evaluate((el) => el.click());
    }
    assert.deepEqual(errors, []);
  } finally {
    await browser.close();
  }
}

test()
  .catch((error) => {
    console.error(error);
    process.exitCode = 1;
  })
  .finally(() => server.close());
