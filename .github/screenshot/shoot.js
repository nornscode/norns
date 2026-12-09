const { chromium } = require('playwright');
const fs = require('fs');
(async () => {
  const [agent, run] = fs.readFileSync('seed_ids', 'utf8').trim().split(' ');
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1100, height: 520 }, deviceScaleFactor: 2 });
  await page.goto('http://localhost:4001/runs?token=nrn_screenshot_admin');
  for (const [path, file] of [[`/runs/${run}?status=completed`, 'run-from-runs.png'], [`/agents/${agent}/runs/${run}`, 'run-from-agent.png']]) {
    await page.goto('http://localhost:4001' + path);
    await page.waitForTimeout(1500);
    await page.screenshot({ path: 'shots/' + file });
  }
  await browser.close();
})();
