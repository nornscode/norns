const { chromium } = require('playwright');
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1100, height: 900 }, deviceScaleFactor: 2 });
  for (const [path, file] of [['/realms', 'realms.png'], ['/', 'agents.png']]) {
    await page.goto('http://localhost:4001' + path + '?token=nrn_screenshot_admin');
    await page.waitForTimeout(1500);
    await page.screenshot({ path: 'shots/' + file, fullPage: true });
  }
  // Mint a key so the shown-once token banner is in a shot too.
  await page.goto('http://localhost:4001/realms');
  await page.waitForSelector('[data-phx-main].phx-connected', { timeout: 10000 }).catch(() => {});
  await page.fill('form[phx-submit=create_key] input[name=name]', 'outreach-dev');
  await page.check('input[name=access][value=some]');
  await page.check('input[name="realm_ids[]"] >> nth=2');
  await page.click('form[phx-submit=create_key] button[type=submit]');
  await page.waitForSelector('#new-token', { timeout: 10000 });
  await page.screenshot({ path: 'shots/realms-new-key.png', fullPage: true });
  await browser.close();
})();
