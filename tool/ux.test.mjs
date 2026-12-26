import assert from 'node:assert/strict';
import { after, test } from 'node:test';
import { chromium, devices } from 'playwright';

const baseURL = process.env.TEST_API_URL ?? 'http://127.0.0.1:18086';
const browser = await chromium.launch();
after(() => browser.close());

for (const [device, options] of Object.entries({ desktop: { viewport: { width: 1440, height: 900 } }, phone: devices['Pixel 7'] })) {
  test(`regression: ${device} still offers beta access instead of the released apps`, async () => {
    const page = await browser.newPage({ baseURL, ...options });
    for (const [path, heading] of [['/', 'Der beste Döner'], ['/en', 'The best döner']]) {
      await page.goto(path);
      assert.ok((await page.locator('h1').textContent()).includes(heading));
      assert.equal(await page.locator('form').count(), 0);
      for (const [name, url] of [
        ['App Store', 'https://apps.apple.com/de/app/lieblingsd%C3%B6ner/id6792510350'],
        ['Google Play', 'https://play.google.com/store/apps/details?id=com.robinchoice.doener'],
      ]) {
        const link = page.getByRole('link', { name, exact: true });
        assert.ok(await link.isVisible());
        assert.equal(await link.getAttribute('href'), url);
      }
      assert.equal(await page.locator('.ctas a[href="/app"]').count(), 1);
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    }
    await page.close();
  });
}

test('regression: a saved application link loses the invitation at sign-up', async () => {
  const page = await browser.newPage({ baseURL });
  await page.goto('/?von=EXAMPLE#test');
  await page.waitForURL('**/app?invite=EXAMPLE');
  await page.close();
});

test('regression: text on invitations, rating links and posters has insufficient contrast', async () => {
  const page = await browser.newPage({ baseURL });
  for (const path of ['/i/invalid', '/b/dev-1', '/aushang/dev-1']) {
    await page.goto(path);
    const colors = await page.locator('.button, button, .source').evaluateAll(nodes =>
      nodes.map(node => getComputedStyle(node).color));
    assert.deepEqual(colors, {
      '/i/invalid': ['rgb(23, 23, 26)'],
      '/b/dev-1': ['rgb(23, 23, 26)', 'rgb(102, 102, 102)'],
      '/aushang/dev-1': ['rgb(102, 102, 102)', 'rgb(23, 23, 26)'],
    }[path]);
  }
  await page.close();
});
