import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { chromium } from 'playwright';

const url = new URL('/app', process.env.TEST_API_URL);
assert.equal(url.hostname, '127.0.0.1');
const browser = await chromium.launch();
const page = await browser.newPage({ locale: 'de-DE', viewport: { width: 1440, height: 900 } });
const press = key => page.keyboard.press(key);
const button = name => page.getByRole('button', { name }).last();
const activate = async name => button(name).evaluate(element => element.click());

before(async () => {
  await page.goto(url.href);
  await page.locator('flt-semantics-placeholder').evaluate(element => element.click());
  for (const name of ['Weiter', 'Weiter', 'Los geht']) {
    await activate(name);
    await page.waitForTimeout(500);
  }
  await page.getByRole('textbox', { name: 'E-Mail' }).waitFor();
});
after(() => browser.close());

test('regression: invalid email loses focus before correction', async () => {
  await press('Tab');
  await page.keyboard.type('falsch');
  await press('Enter');
  await page.getByText('Bitte gib eine gültige E-Mail ein.').waitFor();
  await page.locator('input:focus').waitFor();
  assert.equal(await page.locator('input:focus').inputValue(), 'falsch');
});
