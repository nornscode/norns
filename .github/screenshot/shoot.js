// Usage: node shoot.js <prefix>  -> shots/<prefix>-light.png, shots/<prefix>-dark.png
const { chromium } = require('playwright');
const prefix = process.argv[2];
(async () => {
  const browser = await chromium.launch();
  for (const theme of ['light', 'dark']) {
    const page = await browser.newPage({ viewport: { width: 1280, height: 640 }, deviceScaleFactor: 2 });
    await page.goto('http://localhost:4001/?token=nrn_screenshot_admin');
    await page.evaluate(t => localStorage.setItem('theme', t), theme);
    await page.goto('http://localhost:4001/');
    await page.waitForTimeout(1500);
    await page.screenshot({ path: `shots/${prefix}-${theme}.png`, fullPage: true });
    await page.close();
  }
  await browser.close();
})();
