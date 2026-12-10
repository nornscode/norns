const { chromium } = require('playwright');
const ids = require('../../shots-ids.json');
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1200, height: 800 }, deviceScaleFactor: 2 });
  const base = 'http://localhost:4001';
  await page.goto(base + '/?token=nrn_screenshot_admin');
  const shots = [
    ['/', 'agents.png'],
    ['/?subagents=1', 'agents-with-subagents.png'],
    ['/realms', 'realms.png'],
    ['/realms/' + ids.realm, 'realm-graph.png'],
    ['/agents/' + ids.coach, 'agent-graph.png'],
    ['/agents/' + ids.drafter, 'subagent.png'],
  ];
  for (const [path, file] of shots) {
    await page.goto(base + path);
    await page.waitForSelector('[data-phx-main].phx-connected', { timeout: 10000 }).catch(() => {});
    await page.waitForTimeout(800);
    await page.screenshot({ path: 'shots/' + file, fullPage: true });
  }
  // Dark mode for the realm graph.
  await page.emulateMedia({ colorScheme: 'dark' });
  await page.evaluate(() => { try { localStorage.setItem('theme', 'dark'); document.documentElement.classList.add('dark'); } catch (e) {} });
  await page.goto(base + '/realms/' + ids.realm);
  await page.evaluate(() => document.documentElement.classList.add('dark'));
  await page.waitForTimeout(800);
  await page.screenshot({ path: 'shots/realm-graph-dark.png', fullPage: true });
  await browser.close();
})();
