import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { chromium } from 'playwright';

const url = new URL('/app', process.env.TEST_API_URL);
assert.equal(url.hostname, '127.0.0.1');
assert.ok(/^\d{6}$/.test(process.env.TEST_REVIEW_CODE));
const browser = await chromium.launch();
const page = await browser.newPage({ locale: 'de-DE', viewport: { width: 1440, height: 900 } });
const press = key => page.keyboard.press(key);
const button = name => page.getByRole('button', { name }).last();
const activate = async name => button(name).evaluate(element => element.click());
const message = text => page.waitForFunction(value => {
  const view = document.querySelector('flutter-view');
  return view?.textContent.includes(value) ||
    [...(view?.querySelectorAll('[aria-label]') ?? [])].some(el => el.ariaLabel.includes(value));
}, text);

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

test('regression: partial and failed searches look like completed empty results', async () => {
  await press('Control+a');
  await page.keyboard.type('admin@pleasance.org');
  await press('Enter');
  await page.getByRole('textbox', { name: 'Code', exact: true }).waitFor();
  await page.keyboard.type(process.env.TEST_REVIEW_CODE);
  await press('Enter');
  await button('Weiter').waitFor();
  if (await page.getByRole('textbox', { name: 'Anzeigename' }).count()) {
    await page.keyboard.type('Testbrot');
    await press('Enter');
  }
  await button('Link teilen').waitFor();
  await activate('Weiter');
  await activate('Karte');
  await activate('Laden suchen');
  await page.locator('input:focus').waitFor();
  await page.keyboard.type('q');
  await message('mindestens zwei Zeichen');
  await page.route('**/places/search?*', route => route.abort());
  await page.keyboard.type('y');
  await message('Online-Suche fehlgeschlagen');
  await page.unroute('**/places/search?*');
  await press('Control+a');
  await page.keyboard.type('Bosporus');
  await page.route('**/dev-4/reviews', route => route.abort());
  await activate('Bosporus');
  await message('Bewertungen konnten nicht geladen');
});

test('regression: Tab skips all rating controls and the first fork allows a rejected score', async () => {
  await activate('Bewerten');
  const sauce = page.locator('input[role="slider"][aria-valuetext^="Soße,"]');
  await sauce.waitFor({ state: 'attached' });
  for (let i = 0; i < 3; i++) await press('Tab');
  await press('Space');
  await page.locator('input[role="slider"][aria-valuetext^="Falafel,"]').waitFor({ state: 'attached' });
  assert.equal(await page.getByRole('checkbox', { name: '🧆 Falafel' }).count(), 0);
  await press('Tab');
  await press('Tab');
  await press('ArrowRight');
  await page.locator('[aria-valuetext="Soße, 1,0 von 5"]').waitFor({ state: 'attached' });
  await press('ArrowUp');
  await page.locator('[aria-valuetext="Soße, 1,5 von 5"]').waitFor({ state: 'attached' });
  const box = await sauce.locator('..').boundingBox();
  await page.mouse.click(box.x + 4, box.y + box.height / 2);
  await page.locator('[aria-valuetext="Soße, 1,0 von 5"]').waitFor({ state: 'attached' });
});

test('regression: settings save buttons have no accessible name', async () => {
  await activate('Schließen');
  await button('Bewerten').waitFor();
  await activate('Schließen');
  await button('Laden suchen').waitFor();
  await activate('Profil');
  await activate('Einstellungen');
  await page.getByRole('textbox', { name: 'Anzeigename' }).waitFor();
  for (const name of ['Anzeigename speichern', 'Backend-URL speichern']) {
    await button(name).waitFor();
  }
});
