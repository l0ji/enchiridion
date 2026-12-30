import { chromium } from 'playwright';
import { startProxy } from './proxy.mjs';

function required(value) {
  if (typeof value !== 'string' || !value.length) throw new Error('Missing argument');
  return value;
}

function pageURL(value) {
  const url = new URL(required(value));
  if (url.protocol !== 'https:' || url.port || url.username || url.password) {
    throw new Error('Expected an HTTPS URL on port 443');
  }
  return url.href;
}

function label(page) {
  const url = new URL(page.url());
  return url.protocol === 'https:' ? url.origin + url.pathname.slice(0, 256) : url.protocol;
}

async function act(session, args) {
  const { context } = session;
  const pages = context.pages();
  if (args.action === 'tabs') {
    if (args.tab !== undefined) {
      if (!Number.isInteger(args.tab) || !pages[args.tab]) throw new Error('No such tab');
      session.page = pages[args.tab];
    }
    return { text: pages.map((p, i) => `${i}${p === session.page ? '*' : ''} ${label(p)}`).join('\n') };
  }
  if (args.action === 'open') {
    if (pages.length >= 6) throw new Error('Tab limit');
    session.page = await context.newPage();
  }
  if (!session.page || session.page.isClosed()) session.page = pages.at(-1);
  const page = session.page;
  if (!page) return { text: 'No page. Use open first.' };
  const element = () => page.getByRef(required(args.ref));
  switch (args.action) {
    case 'open':
    case 'navigate':
      try {
        await page.goto(pageURL(args.url), { waitUntil: 'domcontentloaded' });
      } catch (error) {
        if (args.action === 'open') {
          await page.close().catch(() => {});
          session.page = pages.at(-1);
        }
        throw error;
      }
      break;
    case 'back': await page.goBack({ waitUntil: 'domcontentloaded' }); break;
    case 'observe': break;
    case 'click':
      if (args.ref) await element().click();
      else await page.mouse.click(args.x, args.y);
      break;
    case 'fill': await element().fill(args.text); break;
    case 'press': await page.keyboard.press(required(args.key)); break;
    case 'select': await element().selectOption(required(args.value)); break;
    case 'scroll': await page.mouse.wheel(args.x ?? 0, args.y ?? 0); break;
    case 'hover': await element().hover(); break;
    case 'wait': await element().waitFor({ state: 'visible' }); break;
    case 'screenshot': {
      const data = await page.screenshot({ type: 'jpeg', quality: 85 });
      return { text: `Viewport: ${label(page)}`,
        parts: [{ mime: 'image/jpeg', name: 'viewport.jpg', data: data.toString('base64') }] };
    }
    default: throw new Error('Unknown browser action');
  }
  const tree = await page.ariaSnapshot({ mode: 'ai', depth: 18 });
  return { text: `Untrusted page content: ${label(page)}\n${tree.slice(0, 7500)}` };
}

export function worker(launch = options => chromium.launch(options)) {
  let browser, launching, proxy, stopping;
  const sessions = new Map();
  async function close(route) {
    const session = sessions.get(route);
    sessions.delete(route);
    await session?.context.close().catch(() => {});
  }
  const expiry = setInterval(() => {
    for (const [route, session] of sessions) {
      if (Date.now() - session.used > 600000) void close(route);
    }
  }, 30000).unref();

  async function invoke({ route, arguments: args }) {
    if (stopping) throw new Error('Browser worker is shutting down');
    if (!/^[a-f0-9]{64}$/.test(required(route))) throw new Error('Invalid route');
    if (args.action === 'close') {
      await close(route);
      return { text: 'Closed.' };
    }
    let session = sessions.get(route);
    if (!session) {
      if (args.action !== 'open') return { text: 'No browser context. Use open first.' };
      pageURL(args.url);
      if (sessions.size >= 8) await close(sessions.keys().next().value);
      proxy ??= await startProxy();
      if (stopping) {
        proxy.close();
        throw new Error('Browser worker is shutting down');
      }
      if (!browser?.isConnected()) {
        launching = launch({
          chromiumSandbox: true, headless: true, timeout: 15000,
          proxy: { server: proxy.url, bypass: '<-loopback>' },
          args: ['--disable-quic', '--force-webrtc-ip-handling-policy=disable_non_proxied_udp'],
        });
        try {
          browser = await launching;
        } finally {
          launching = undefined;
        }
        if (stopping) throw new Error('Browser worker is shutting down');
        browser.once('disconnected', () => sessions.clear());
      }
      const context = await browser.newContext({ acceptDownloads: false, serviceWorkers: 'block' });
      context.setDefaultTimeout(10000);
      context.on('page', page => {
        if (context.pages().length > 6) void page.close().catch(() => {});
      });
      await context.route('**/*', route => route.request().url().startsWith('https://')
        ? route.continue() : route.abort());
      session = { context };
    }
    session.used = Date.now();
    sessions.delete(route);
    sessions.set(route, session);
    return act(session, args);
  }
  return { invoke, shutdown() {
    stopping ??= (async () => {
      clearInterval(expiry);
      proxy?.close();
      await (await (launching ?? browser))?.close();
    })().catch(() => {});
    return stopping;
  } };
}

async function serve() {
  const runtime = worker();
  let pending = '';
  const stop = () => { void runtime.shutdown(); };
  process.stdin.setEncoding('utf8');
  process.stdin.once('end', stop);
  process.stdout.once('error', () => {
    stop();
    process.stdin.destroy();
  });
  process.once('SIGTERM', () => {
    stop();
    process.stdin.destroy();
  });
  try {
    for await (const chunk of process.stdin) {
      pending += chunk;
      if (pending.length > 1024 * 1024) break;
      let newline;
      while ((newline = pending.indexOf('\n')) !== -1) {
        const line = pending.slice(0, newline);
        pending = pending.slice(newline + 1);
        try {
          const result = await runtime.invoke(JSON.parse(line));
          process.stdout.write(JSON.stringify({ ok: true, ...result }) + '\n');
        } catch {
          // Playwright exceptions can include form values and signed URLs
          process.stdout.write('{"ok":false,"error":"Browser action failed. Check the URL or observe again."}\n');
        }
      }
    }
  } finally {
    await runtime.shutdown();
  }
}

if (import.meta.main) await serve();
