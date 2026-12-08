const { chromium } = require('playwright');
const base = 'http://localhost:4001';
(async () => {
  const browser = await chromium.launch();
  const shoot = async (opts, theme, steps) => {
    const ctx = await browser.newContext(opts);
    await ctx.addInitScript(t => localStorage.setItem('theme', t), theme);
    const page = await ctx.newPage();
    for (const [path, file, open] of steps) {
      await page.goto(base + path + '?token=nrn_screenshot_admin');
      await page.waitForTimeout(1500);
      if (open) { await page.click('button[aria-label="open menu"]'); await page.waitForTimeout(400); }
      await page.screenshot({ path: 'shots/' + file });
    }
    await ctx.close();
  };
  const desktop = { viewport: { width: 1280, height: 800 }, deviceScaleFactor: 2 };
  const phone = { viewport: { width: 390, height: 780 }, deviceScaleFactor: 2 };
  await shoot(desktop, 'dark', [['/', 'agents-dark.png'], ['/realms', 'realms-dark.png']]);
  await shoot(desktop, 'light', [['/runs', 'runs-light.png']]);
  await shoot(phone, 'dark', [['/', 'mobile-closed.png'], ['/', 'mobile-open.png', true]]);
  await browser.close();
})();
