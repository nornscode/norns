const { chromium } = require('playwright');
const ids = require('../../shots/ids.json');
(async () => {
  const browser = await chromium.launch();
  const base = 'http://localhost:4001';
  const shots = [
    [`/realms/${ids.realm}`, 'realm-live.png', 'light'],
    [`/realms/${ids.realm}`, 'realm-live-dark.png', 'dark'],
    [`/agents/${ids.reminder}/runs/${ids.remind_run}`, 'run-story.png', 'light'],
    [`/agents/${ids.reminder}/runs/${ids.remind_run}`, 'run-story-dark.png', 'dark'],
  ];
  for (const [path, file, theme] of shots) {
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 2 });
    await ctx.addInitScript((t) => localStorage.setItem('theme', t), theme);
    const page = await ctx.newPage();
    await page.goto(base + path + '?token=nrn_screenshot_admin');
    await page.waitForSelector('[data-phx-main].phx-connected', { timeout: 10000 }).catch(() => {});
    await page.waitForTimeout(1200);
    await page.screenshot({ path: 'shots/' + file, fullPage: true });
    await ctx.close();
  }
  await browser.close();
})();
