const { chromium } = require('playwright');
const ids = require('../../shots/ids.json');
(async () => {
  const browser = await chromium.launch();
  const base = 'http://localhost:4001';
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 2 });
  await ctx.addInitScript(() => localStorage.setItem('theme', 'light'));
  const page = await ctx.newPage();
  page.on('dialog', d => { console.log('confirm:', d.message()); d.accept(); });
  const go = async (path) => {
    await page.goto(base + path + (path.includes('?') ? '&' : '?') + 'token=nrn_screenshot_admin');
    await page.waitForSelector('[data-phx-main].phx-connected', { timeout: 10000 }).catch(() => {});
    await page.waitForTimeout(800);
  };
  const shot = (f) => page.screenshot({ path: 'shots/' + f, fullPage: true });

  await go('/');
  await shot('agents-before.png');
  await page.click(`button[phx-click=delete_agent][phx-value-id="${ids.old}"]`);
  await page.waitForTimeout(800);
  await shot('agents-after.png');

  await go(`/subagents/${ids.fulla}`);
  await shot('subagent-archive-button.png');
  await page.click('#archive-subagent');
  await page.waitForTimeout(800);
  await shot('subagent-archived.png');
  await browser.close();
})();
