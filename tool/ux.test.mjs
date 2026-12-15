import assert from 'node:assert/strict';
import { after, test } from 'node:test';
import { chromium, devices } from 'playwright';

const baseURL = process.env.TEST_API_URL ?? 'http://127.0.0.1:18086';
const browser = await chromium.launch();
after(() => browser.close());

for (const [device, options] of Object.entries({ desktop: { viewport: { width: 1440, height: 900 } }, phone: devices['Pixel 7'] })) {
  test(`regression: ${device} access request implies the app is not in stores yet`, async () => {
    const page = await browser.newPage({ baseURL, ...options });
    for (const [path, heading] of [['/', 'So bekommst du Zugang'], ['/en', 'How to get access']]) {
      await page.goto(path);
      assert.equal(await page.locator('#test h2').innerText(), heading);
    }
    await page.close();
  });
}
