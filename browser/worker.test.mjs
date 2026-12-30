import { test } from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { chromium } from 'playwright';
import { destination } from './proxy.mjs';
import { worker } from './worker.mjs';

test('only pinned public HTTPS destinations are allowed', async () => {
  for (const address of ['127.0.0.1', '10.0.0.1', '169.254.169.254', '100.64.0.1', '240.0.0.1', '255.255.255.255', '::1']) {
    await assert.rejects(destination('example.org:443', async () => ({ address })));
  }
  await assert.rejects(destination('example.org:80'));
  assert.equal(await destination('example.org:443', async () => ({ address: '1.1.1.1' })), '1.1.1.1');
});

test('interactions, screenshot and isolated contexts', async t => {
  const runtime = worker(async options => {
    const browser = await chromium.launch({ ...options, executablePath: process.env.TEST_CHROMIUM });
    browser.on('context', context => context.on('page', page => {
      void page.route('https://fixture.invalid/**', route => route.fulfill({
        contentType: 'text/html',
        body: `<input aria-label="Name"><button onclick="this.innerText=document.querySelector('input').value">Save</button>`,
      }));
    }));
    return browser;
  });
  t.after(() => runtime.shutdown());
  const call = (action, args = {}, id = 'a') => runtime.invoke({
    route: id.repeat(64), arguments: { action, ...args },
  });
  await assert.rejects(call('open', { url: 'file:///etc/hosts' }));
  const url = 'https://fixture.invalid/';
  const { text } = await call('open', { url });
  const ref = role => text.match(new RegExp(`${role}.*?ref=(\\w+)`))[1];
  await call('fill', { ref: ref('textbox'), text: 'done' });
  await call('click', { ref: ref('button') });
  assert.match((await call('observe')).text, /button "done"/);
  const { parts } = await call('screenshot');
  assert.equal(Buffer.from(parts[0].data, 'base64').readUInt16BE(), 0xffd8);
  assert.match((await call('observe', {}, 'b')).text, /Use open/);
  await call('close');
  assert.match((await call('observe')).text, /Use open/);
});

test('the least recently used browser context is evicted', async t => {
  const browser = new EventEmitter();
  browser.isConnected = () => true;
  browser.close = async () => {};
  let closed = 0;
  browser.newContext = async () => {
    const context = new EventEmitter();
    const pages = [];
    context.pages = () => pages;
    context.close = async () => { closed += 1; };
    context.setDefaultTimeout = () => {};
    context.route = async () => {};
    context.newPage = async () => {
      const page = { goto: async () => {}, isClosed: () => false,
        ariaSnapshot: async () => 'page', url: () => 'https://example.org/' };
      pages.push(page);
      return page;
    };
    return context;
  };
  const runtime = worker(async () => browser);
  t.after(() => runtime.shutdown());
  const call = (route, action) => runtime.invoke({
    route: route.toString(16).repeat(64), arguments: { action, url: 'https://example.org/' },
  });
  for (let id = 0; id < 8; id += 1) await call(id, 'open');
  await call(0, 'observe');
  await call(8, 'open');
  assert.equal(closed, 1);
  assert.match((await call(0, 'observe')).text, /page/);
  assert.match((await call(1, 'observe')).text, /No browser context/);
});
