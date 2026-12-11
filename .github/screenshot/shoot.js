const { chromium } = require('playwright');
const ids = require('../../shots/ids.json');
(async () => {
  const browser = await chromium.launch();
  const base = 'http://localhost:4001';
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 2 });
  await ctx.addInitScript(() => localStorage.setItem('theme', 'light'));
  const page = await ctx.newPage();
  const go = async (path) => {
    await page.goto(base + path + (path.includes('?') ? '&' : '?') + 'token=nrn_screenshot_admin');
    await page.waitForSelector('[data-phx-main].phx-connected', { timeout: 10000 }).catch(() => {});
    await page.waitForTimeout(800);
  };
  const shot = (f) => page.screenshot({ path: 'shots/' + f, fullPage: true });

  await go('/');
  await page.click('#toggle-archived');
  await page.waitForTimeout(600);
  await shot('agents-show-archived.png');

  await go('/agents/fulla-old');
  await shot('agent-archived.png');

  await go(`/subagents/${ids.stale}`);
  await shot('subagent-restore.png');
  await browser.close();
})();
