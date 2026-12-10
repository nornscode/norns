const { chromium } = require('playwright');
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1100, height: 700 }, deviceScaleFactor: 2 });
  await page.goto('http://localhost:4001/?token=nrn_screenshot_admin');
  for (const theme of ['light', 'dark']) {
    await page.evaluate(t => { localStorage.setItem('theme', t); localStorage.removeItem('navAdmin'); }, theme);
    for (const [path, name] of [['/', 'agents'], ['/realms', 'realms'], ['/costs', 'costs']]) {
      await page.goto('http://localhost:4001' + path);
      await page.waitForTimeout(1500);
      await page.screenshot({ path: `shots/${name}-${theme}.png` });
    }
  }
  await browser.close();
})();
