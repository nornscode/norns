// Temporary: connects demo workers and screenshots the workers and gards pages.
const { chromium } = require('playwright');
const WebSocket = require('ws');
const fs = require('fs');

const gards = JSON.parse(fs.readFileSync('/tmp/gards.json', 'utf8'));
const tool = (name) => ({ name, description: name, input_schema: {} });

function worker(payload) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket('ws://localhost:4001/worker/websocket?token=shots-key&vsn=2.0.0');
    ws.on('open', () => ws.send(JSON.stringify(['1', '1', 'worker:lobby', 'phx_join', payload])));
    ws.on('message', (m) => {
      const [, , , event, body] = JSON.parse(m);
      if (event === 'phx_reply') body.status === 'ok' ? resolve(ws) : reject(new Error(JSON.stringify(body)));
    });
    setInterval(() => ws.readyState === 1 && ws.send(JSON.stringify([null, 'hb', 'phoenix', 'heartbeat', {}])), 20000).unref();
  });
}

(async () => {
  await worker({ worker_id: 'fulla-host', tools: [tool('tmux_send'), tool('read_file')], capabilities: ['tools'] });
  await worker({ worker_id: 'bubbo', tools: [tool('sandbox_exec'), tool('sandbox_create')], capabilities: ['tools'], realms: 'all' });
  await worker({ worker_id: 'goodhype-llm', tools: [tool('post_tweet')], capabilities: ['llm', 'tools'], realms: ['goodhype'] });
  await worker({ worker_id: 'fulla-box-worker', tools: [tool('sh')], capabilities: ['tools'], gard: gards.fulla_box[0], claim_token: gards.fulla_box[1] });
  await worker({ worker_id: 'goodhype-box-worker', tools: [tool('sh')], capabilities: ['tools'], gard: gards.gh_box[0], claim_token: gards.gh_box[1] });

  const browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 2 });
  await page.goto('http://localhost:4001/workers?token=shots-key');
  await page.waitForSelector('#worker-bubbo');
  await page.screenshot({ path: 'shots/workers-realms.png', fullPage: true });
  await page.goto('http://localhost:4001/gards');
  await page.waitForSelector('text=goodhype-box');
  await page.screenshot({ path: 'shots/gards-realms.png', fullPage: true });
  await browser.close();
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
