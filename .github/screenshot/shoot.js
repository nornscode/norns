const { chromium } = require('playwright');
const fs = require('fs');
(async () => {
  const [agent, run] = fs.readFileSync('seed_ids', 'utf8').trim().split(' ');
  const base = 'http://localhost:4001';
  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1100, height: 520 }, deviceScaleFactor: 2 });
  let loads = 0;
  page.on('load', () => loads++);
  await page.goto(base + '/runs?token=nrn_screenshot_admin');
  await page.goto(base + '/');
  await page.waitForSelector('.phx-connected');
  await page.evaluate(() => { window.__sameDocument = true; });
  loads = 0;
  const log = [{ step: 'start /', title: await page.title() }];
  const steps = [
    ['click agent in list', `a[href="/agents/${agent}"]`, 'agent.png'],
    ['click run on agent page', `a[href="/agents/${agent}/runs/${run}"]`, 'run.png'],
    ['sidebar: runs', '#sidebar-nav a[href="/runs"]', 'runs.png'],
    ['sidebar: costs', '#sidebar-nav a[href="/costs"]', null],
    ['sidebar: workers', '#sidebar-nav a[href="/workers"]', null],
  ];
  for (const [step, sel, file] of steps) {
    await page.click(sel);
    await page.waitForTimeout(1200);
    const same = await page.evaluate(() => window.__sameDocument === true);
    log.push({ step, url: page.url().replace(base, ''), title: await page.title(), sameDocument: same, fullLoads: loads });
    if (file) await page.screenshot({ path: 'shots/' + file });
  }
  fs.writeFileSync('shots/navigation.json', JSON.stringify(log, null, 2));
  console.log(JSON.stringify(log, null, 2));
  // A tab strip built from the titles the pages actually set.
  const tabs = log.map(l => `<div class="tab">${l.title.replace(/</g, '&lt;')}</div>`).join('');
  const tp = await browser.newPage({ viewport: { width: 1100, height: 60 }, deviceScaleFactor: 2 });
  await tp.setContent(`<style>body{margin:0;background:#dee1e6;font:13px system-ui;display:flex;gap:2px;padding:10px 8px 0}
    .tab{background:#f1f3f4;border-radius:8px 8px 0 0;padding:10px 14px;max-width:180px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:#333}
    .tab:nth-child(3){background:#fff}</style>${tabs}`);
  await tp.screenshot({ path: 'shots/tab-titles.png' });
  await browser.close();
})();
