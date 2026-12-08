// Temporary: screenshots the costs pages for the PR.
const { chromium } = require('playwright');
const fs = require('fs');
(async () => {
  const id = fs.readFileSync('/tmp/researcher_id', 'utf8').trim();
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 2 });
  const base = 'http://localhost:4001';
  await page.goto(`${base}/costs?token=shots-key`);
  await page.waitForSelector('#costs-trend');
  await page.screenshot({ path: 'shots/costs-overview.png', fullPage: true });
  await page.goto(`${base}/costs/${id}`);
  await page.waitForSelector('#agent-trend');
  await page.screenshot({ path: 'shots/costs-agent.png', fullPage: true });
  await browser.close();
})();
