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

test('regression: switching languages drops the invitation from the access request', async () => {
  const page = await browser.newPage({ baseURL });
  await page.goto('/?von=EXAMPLE&unused=1#test');
  for (const language of ['English', 'Deutsch']) {
    await page.getByRole('link', { name: language }).click();
    assert.equal(new URL(page.url()).search, '?von=EXAMPLE');
    assert.equal(new URL(page.url()).hash, '#test');
  }
  await page.close();
});
