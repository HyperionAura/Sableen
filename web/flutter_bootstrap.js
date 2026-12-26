{{flutter_js}}
{{flutter_build_config}}

async function prepareMediaRequests() {
  const workers = navigator.serviceWorker;
  if (!workers) return false;
  const scope = new URL('.', document.baseURI);
  const stream = new URL('sableen-stream.js', scope).href;
  const controlsMedia = () => {
    const script = workers.controller?.scriptURL;
    if (script === stream) return true;
    if (!script) return false;
    const filename = new URL(script).pathname.split('/').at(-1);
    return /^sableen-offline(?:-[a-f0-9]{64})?\.js$/.test(filename) &&
      script === new URL(filename, scope).href;
  };
  if (!controlsMedia()) {
    const registration = await workers.getRegistration(document.baseURI);
    if (registration?.scope !== scope.href) await workers.register(stream);
    if (!controlsMedia()) {
      await new Promise(resolve => {
        const finish = () => {
          workers.removeEventListener('controllerchange', changed);
          clearTimeout(timer);
          resolve();
        };
        const changed = () => { if (controlsMedia()) finish(); };
        const timer = setTimeout(finish, 3000);
        workers.addEventListener('controllerchange', changed);
        changed();
      });
    }
  }
  if (!controlsMedia()) return false;
  const controller = workers.controller;
  return new Promise(resolve => {
    const channel = new MessageChannel();
    const finish = ready => {
      clearTimeout(deadline);
      channel.port1.close();
      resolve(ready && workers.controller === controller);
    };
    const deadline = setTimeout(() => finish(false), 1000);
    channel.port1.onmessage = event => finish(event.data === 'no-store');
    controller.postMessage('sableen-media-policy', [channel.port2]);
  });
}

let mediaPreparation;
window.sableenMediaReady = () => mediaPreparation ??= prepareMediaRequests()
  .catch(() => false)
  .finally(() => { mediaPreparation = undefined; });
void window.sableenMediaReady();
_flutter.loader.load();
