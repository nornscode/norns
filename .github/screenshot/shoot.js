const { chromium } = require('playwright');
(async () => {
  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 700 }, deviceScaleFactor: 2 });
  await ctx.addInitScript(() => localStorage.setItem('theme', 'light'));
  const page = await ctx.newPage();
  await page.goto('http://localhost:4001/agents/fulla?token=nrn_screenshot_admin');
  await page.waitForSelector('[data-phx-main].phx-connected', { timeout: 10000 }).catch(() => {});
  await page.waitForTimeout(800);
  await page.click('#rename-agent');
  await page.waitForTimeout(500);
  await page.screenshot({ path: 'shots/agent-rename.png' });
  await browser.close();
})();
