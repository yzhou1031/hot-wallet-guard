// Read-only regressions against the production render functions. These assert
// intended behavior and FAIL while the reported UI bugs remain present.
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const project = path.resolve(__dirname, '../..');
const appFile = path.join(project, 'web/app.js');
const NATIVE = '0x0000000000000000000000000000000000000000';
const TOKEN = '0x1111111111111111111111111111111111111111';

function loadRenderFunctions(nowSeconds) {
  const source = fs.readFileSync(appFile, 'utf8');
  const start = source.indexOf('let D;');
  const end = source.indexOf('main().catch(');
  assert.ok(start >= 0 && end > start, 'Production app source boundaries must exist');
  const elements = new Map();
  class FixedDate extends Date {
    static now() { return nowSeconds * 1000; }
  }
  const context = vm.createContext({
    Date: FixedDate,
    NATIVE,
    EXPLORER: 'https://sepolia.etherscan.io',
    // The fixtures use small, exactly represented amounts. The production
    // formatting dependency is irrelevant to either state regression.
    formatUnits: (value, decimals) => String(Number(value) / 10 ** decimals),
    decodeFunctionData: () => { throw new Error('Fixture uses fallback call label'); },
    document: {
      getElementById(id) {
        if (!elements.has(id)) elements.set(id, {});
        return elements.get(id);
      },
      querySelectorAll: () => [],
    },
  });
  // Imports, client construction and main() are excluded. No RPC, fetch, timer,
  // browser, wallet, or network operation executes. The render function bodies
  // themselves come unchanged from the actual production source.
  vm.runInContext(source.slice(start, end) + `
    globalThis.harness = {
      renderBanner,
      renderTimelock,
      renderOutflows,
      renderPauses,
      setOutflows(outflows) { S.outflows = outflows; },
      initialize(deployment, events, target, receivedAt = now()) {
        D = deployment;
        S.events = events;
        S.target = target;
        S.receivedAt = receivedAt;
      },
    };
  `, context, { filename: appFile });
  return { app: context.harness, elements };
}

function plainText(html) {
  return html.replace(/<[^>]*>/g, '').replace(/\s+/g, ' ').trim();
}

function snapshot(lastHeartbeat = 190) {
  const a = {enabled: true, window:60, maxPayouts:10, cap:10n, threshold:3n, spent:0n, count:0, balance:10n};
  return {status:0, minFresh:2, lifetime:60,
    watchers:[{active:true,lastHeartbeat},{active:true,lastHeartbeat}],
    assets:{[NATIVE]:a,[TOKEN]:a}};
}

test('fresh observed snapshot remains open and incident pause has priority', () => {
  const {app,elements} = loadRenderFunctions(200);
  app.initialize({token:TOKEN}, [], 500n);
  app.renderBanner(snapshot());
  assert.equal(elements.get('state-title').textContent, 'Payouts open');
  app.renderBanner({...snapshot(100),status:3});
  assert.equal(elements.get('state-title').textContent, 'Incident pause');
});

test('old snapshots cannot report current availability even with estimated fresh monitors', () => {
  const {app,elements} = loadRenderFunctions(200);
  app.initialize({token:TOKEN}, [], 500n, 100);
  app.renderBanner(snapshot());
  assert.equal(elements.get('state-title').textContent, 'Status needs a fresh chain read');
});

test('same-block timelock cycles follow log order and ignore future events', () => {
  const {app,elements} = loadRenderFunctions(200);
  const id = '0x' + '4'.repeat(64);
  const scheduled = (readyAt, logIndex) => ({eventName:'Scheduled',blockNumber:20n,logIndex,
    transactionHash:'0x'+'a'.repeat(64),args:{id,to:TOKEN,value:0n,data:'0x1234',readyAt}});
  app.initialize({token:TOKEN}, [scheduled(300,3),
    {eventName:'Vetoed',blockNumber:20n,logIndex:2,args:{id,guardian:TOKEN}},
    {eventName:'Consumed',blockNumber:22n,logIndex:0,args:{id}},scheduled(100,1)],21n);
  app.renderTimelock({timelock:[{id,readyAt:300}],tlDelay:90});
  const rows=[...elements.get('timelock').innerHTML.matchAll(/<li>([\s\S]*?)<\/li>/g)].map(x=>plainText(x[1]));
  assert.match(rows[0],/in review/);
  assert.match(rows[1],/vetoed/);
  assert.doesNotMatch(rows.join(' '),/executed/);
});

test('zero current readyAt never revives an old deadline', () => {
  const {app,elements}=loadRenderFunctions(200);
  const id='0x'+'4'.repeat(64);
  app.initialize({token:TOKEN},[{eventName:'Scheduled',blockNumber:20n,
    transactionHash:'0x'+'a'.repeat(64),args:{id,to:TOKEN,value:0n,data:'0x1234',readyAt:100}}],21n);
  app.renderTimelock({timelock:[{id,readyAt:0}],tlDelay:90});
  assert.doesNotMatch(plainText(elements.get('timelock').innerHTML),/owners may execute/);
});

test('history lists exclude logs ahead of the last successful snapshot', () => {
  const {app,elements}=loadRenderFunctions(200);
  app.initialize({token:TOKEN},[{eventName:'OwnerPaused',blockNumber:22n,
    transactionHash:'0x'+'a'.repeat(64),args:{}}],21n);
  app.setOutflows([{block:22n,logIndex:0,asset:NATIVE,amount:1n,to:TOKEN,
    tx:'0x'+'b'.repeat(64),source:'EIP-7708 system log'}]);
  app.renderPauses(snapshot());
  app.renderOutflows();
  assert.match(elements.get('pauses').innerHTML,/No pauses yet/);
  assert.match(elements.get('outflows').innerHTML,/No outflows/);
});

test('stale-banner: current freshness expiry must not leave a green open banner', () => {
  const { app, elements } = loadRenderFunctions(200);
  const policy = {
    enabled: true,
    window: 60,
    maxPayouts: 10,
    cap: 10000000000000000n,
    threshold: 3000000000000000n,
    spent: 0n,
    count: 0,
    balance: 10000000000000000n,
  };
  app.initialize({ token: TOKEN }, [], 500n);
  app.renderBanner({
    // Last successful chain snapshot was available. Its two heartbeat records
    // have since expired according to the same clock used by isFresh(). The
    // app's five-second render loop explicitly intends to handle this case.
    status: 0,
    lifetime: 60,
    minFresh: 2,
    watchers: [
      { addr: '0x2222222222222222222222222222222222222222', active: true, lastHeartbeat: 100 },
      { addr: '0x3333333333333333333333333333333333333333', active: true, lastHeartbeat: 100 },
    ],
    assets: { [NATIVE]: policy, [TOKEN]: policy },
  });
  const title = elements.get('state-title').textContent;
  const facts = plainText(elements.get('state-facts').innerHTML);
  assert.match(facts, /Fresh watchtowers.*0\/2/,
    'Fixture must have expired freshness in production rendering');
  assert.match(title, /freshness may have expired/i,
    `An open banner contradicts the current freshness shown by this UI. Actual: ${title}; ${facts}`);
});

test('rescheduled-timelock: latest proposal must show its new review state', () => {
  const { app, elements } = loadRenderFunctions(200);
  const id = '0x' + '4'.repeat(64);
  const scheduled = (readyAt, blockNumber) => ({
    eventName: 'Scheduled',
    blockNumber,
    transactionHash: '0x' + 'a'.repeat(64),
    args: { id, to: TOKEN, value: 0n, data: '0x1234', readyAt },
  });
  app.initialize({ token: TOKEN }, [
    scheduled(100, 10n),
    {
      eventName: 'Vetoed',
      blockNumber: 11n,
      args: { id, guardian: '0x5555555555555555555555555555555555555555' },
    },
    scheduled(300, 20n),
  ], 21n);
  app.renderTimelock({ timelock: [{ id, readyAt: 300 }], tlDelay: 90 });
  const html = elements.get('timelock').innerHTML;
  const latestRow = html.match(/<li>([\s\S]*?)<\/li>/)?.[1];
  assert.ok(latestRow, 'Latest scheduled row must render');
  assert.match(plainText(latestRow), /in review/,
    `Current on-chain readyAt=300, now=200; the latest proposal is active. Actual latest row: ${plainText(latestRow)}`);
});
