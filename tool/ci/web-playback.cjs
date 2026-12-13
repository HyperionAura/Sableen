// Exercise the complete Web player without adding test media to a distribution.
const { execFileSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const seconds = 26;

function render(directory, width, height, frequency) {
  const output = path.join(directory, 'pattern.mp4');
  execFileSync('ffmpeg', [
    '-nostdin', '-v', 'error', '-f', 'lavfi', '-i', `testsrc2=size=${width}x${height}:rate=24`,
    '-f', 'lavfi', '-i', `sine=frequency=${frequency}:sample_rate=44100`,
    '-t', String(seconds), '-pix_fmt', 'yuv420p', '-c:v', 'libx264', '-preset', 'veryfast',
    '-threads', '2', '-crf', '21', '-g', '24', '-c:a', 'aac', '-movflags', '+faststart', output,
  ], { stdio: 'inherit' });
  const bytes = fs.statSync(output).size;
  const sha256 = createHash('sha256').update(fs.readFileSync(output)).digest('hex');
  fs.renameSync(output, path.join(directory, `${sha256}.mp4`));
  return { width, height, url: `https://media.invalid/${sha256}.mp4`, bytes, sha256 };
}

function prepare(root) {
  const assets = path.join(root, 'assets', 'assets');
  const directory = path.join(assets, 'renditions');
  const index = {};
  for (const category of ['hongguo', 'comic']) {
    const file = path.join(assets, 'catalogs', `${category}.json`);
    const catalog = JSON.parse(fs.readFileSync(file, 'utf8'));
    const drama = catalog.dramas[0];
    const portrait = category === 'comic';
    drama.title = portrait ? '竖屏播放测试样片' : '横屏播放测试样片';
    drama.episodes = [];
    // Distinct audio tracks give each upcoming episode its own content URL.
    for (let i = 0; i < (portrait ? 1 : 4); i++) {
      const sizes = i === 0 ? [[854, 480], [640, 360]] : [[854, 480]];
      const files = sizes.map(([w, h]) => portrait
        ? render(directory, h, w, 660)
        : render(directory, w, h, 440 + 110 * i));
      for (const { sha256, bytes } of files) index[sha256] = { sha256, bytes };
      const { url, bytes, sha256 } = files[0];
      drama.episodes.push({
        id: drama.published_ids[i], title: `第${i + 1}集`, url, bytes, sha256,
        durationMs: seconds * 1000, listedMs: seconds * 1000,
        ...(files.length > 1 && { encodings: files }),
      });
    }
    fs.writeFileSync(file, JSON.stringify(catalog));
  }
  fs.writeFileSync(path.join(directory, 'index.json'), JSON.stringify(index));
  execFileSync('sableen-ci', ['stage-web', root], { stdio: 'inherit' });
}

const source = path.resolve(process.argv[2] || 'build/web');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'sableen-web-'));
try {
  const copy = path.join(temporary, 'web');
  fs.cpSync(source, copy, { recursive: true, filter: file => !file.endsWith('.mp4') });
  prepare(copy);
  execFileSync(process.execPath, [path.join(__dirname, 'web.cjs'), copy], {
    env: {
      ...process.env,
      SABLEEN_VERIFY_PLAYBACK: 'true',
      SABLEEN_VERIFY_PREVIEWS: 'false',
      SABLEEN_VERIFY_PREFETCH: 'true',
    },
    stdio: 'inherit',
  });
  console.log('Verified H.264/AAC episode changes, quality, downloads and offline playback.');
} finally {
  fs.rmSync(temporary, { recursive: true, force: true, maxRetries: 3 });
}
