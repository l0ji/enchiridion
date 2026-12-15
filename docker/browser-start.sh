#!/bin/sh
set -eu
rm -f /run/browser/worker.sock
node --input-type=module <<'JS'
import { chromium } from 'playwright';
const browser = await chromium.launch({ chromiumSandbox: true, timeout: 15000 });
try {
  const page = await browser.newPage();
  await page.setContent('<title>ready</title>');
  if (await page.title() !== 'ready') throw new Error('Chromium startup failed');
} finally {
  await browser.close();
}
JS
exec socat UNIX-LISTEN:/run/browser/worker.sock,fork,mode=0600 EXEC:'node worker.mjs'
