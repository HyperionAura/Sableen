import { webview } from '@kit.ArkWeb';
import { resourceManager } from '@kit.LocalizationKit';

// Never resolve the app origin over the network. The same origin persists across
// upgrades, keeping the player library in the app's private Web storage.
export const origin = 'https://sableen.invalid/';

const types: Record<string, string> = {
  'html': 'text/html', 'js': 'text/javascript', 'wasm': 'application/wasm',
  'json': 'application/json', 'ttf': 'font/ttf', 'otf': 'font/otf', 'webp': 'image/webp',
  'png': 'image/png', 'svg': 'image/svg+xml', 'css': 'text/css'
};

async function serve(resources: resourceManager.ResourceManager, url: string,
  handler: webview.WebResourceHandler): Promise<void> {
  let path = url.substring(origin.length).split(/[?#]/)[0] || 'index.html';
  let bytes: Uint8Array | undefined;
  try {
    path = decodeURIComponent(path);
    const safe = path.split('/').every((part: string) =>
      part.length > 0 && part !== '.' && part !== '..' && !part.includes('\\') && !part.includes('\0'));
    if (safe) {
      bytes = await resources.getRawFileContent('web/' + path);
    }
  } catch {
    // Invalid escapes and missing resources both return a local 404.
  }
  try {
    const response = new webview.WebSchemeHandlerResponse();
    // setUrl would redirect ArkWeb back to this same intercepted request.
    response.setStatus(bytes ? 200 : 404);
    response.setStatusText(bytes ? 'OK' : 'Not Found');
    response.setMimeType(types[path.substring(path.lastIndexOf('.') + 1)] ?? 'application/octet-stream');
    response.setHeaderByName('Cache-Control', 'no-store', true);
    response.setHeaderByName('Cross-Origin-Opener-Policy', 'same-origin', true);
    response.setHeaderByName('Cross-Origin-Embedder-Policy', 'credentialless', true);
    response.setHeaderByName('X-Content-Type-Options', 'nosniff', true);
    response.setHeaderByName('Content-Length', `${bytes?.byteLength ?? 0}`, true);
    handler.didReceiveResponse(response);
    if (bytes) {
      handler.didReceiveResponseBody(bytes.buffer);
    }
    handler.didFinish();
  } catch {
    // ArkWeb invalidates the handler when navigation cancels an in-flight read.
  }
}

export function bindAssets(controller: webview.WebviewController, resources: resourceManager.ResourceManager): void {
  const scheme = new webview.WebSchemeHandler();
  scheme.onRequestStart((request, handler) => {
    const url = request.getRequestUrl();
    if (!url.startsWith(origin)) {
      return false;
    }
    serve(resources, url, handler);
    return true;
  });
  try {
    controller.setWebSchemeHandler('https', scheme);
    webview.WebviewController.setServiceWorkerWebSchemeHandler('https', scheme);
  } catch {
    throw new Error('ArkWeb could not bind the bundled application');
  }
}
