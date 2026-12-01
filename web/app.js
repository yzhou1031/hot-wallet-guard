// Hot Wallet Guard status page. Read-only: every value comes from Sepolia RPC reads in the browser.
import {
  createPublicClient, http, fallback, parseAbi, formatUnits, decodeFunctionData, getAddress,
} from 'https://esm.sh/viem@2.21.55';
import { sepolia } from 'https://esm.sh/viem@2.21.55/chains';

const EXPLORER = 'https://sepolia.etherscan.io';
const SYSTEM = '0xfffffffffffffffffffffffffffffffffffffffe'; // EIP-7708 system log emitter
const NATIVE = '0x0000000000000000000000000000000000000000';
const CHUNK = 20000n; // eth_getLogs block range per request
const POLL_MS = 6000;

const params = new URLSearchParams(location.search);
const RPCS = [
  params.get('rpc'),
  'https://ethereum-sepolia-rpc.publicnode.com',
  'https://gateway.tenderly.co/public/sepolia',
].filter(Boolean);

const client = createPublicClient({
  chain: sepolia,
  transport: fallback(RPCS.map((u) => http(u, { timeout: 15_000, retryCount: 1 }))),
  batch: { multicall: { wait: 16 } },
});

// ---------------------------------------------------------------- ABIs
const registryAbi = parseAbi([
  'function status() view returns (uint8)',
  'function freshCount() view returns (uint256)',
  'function minFresh() view returns (uint8)',
  'function heartbeatLifetime() view returns (uint64)',
  'function maxBlockLag() view returns (uint64)',
  'function pauseDuration() view returns (uint64)',
  'function pausedUntil() view returns (uint64)',
  'function pausedBy() view returns (address)',
  'function incidentPaused() view returns (bool)',
  'function getWatchers() view returns (address[])',
  'function getGuardians() view returns (address[])',
  'function currentEpoch() view returns (uint256)',
  'function epochLength() view returns (uint64)',
  'function watchers(address) view returns (bool active, bool armed, uint64 lastHeartbeat, uint64 lastBlock, uint64 lastCounted)',
]);
const moduleAbi = parseAbi([
  'function assets(address) view returns (bool enabled, uint32 window, uint32 maxPayouts, uint128 cap, uint128 threshold)',
  'function usage(address) view returns (uint256 spent, uint256 count)',
  'function payoutDelay() view returns (uint64)',
  'function operator() view returns (address)',
  'function operatorEpoch() view returns (uint64)',
  'function queue(uint256) view returns (address asset, uint64 readyAt, uint64 operatorEpoch, bool done, address to, uint128 amount)',
]);
const timelockAbi = parseAbi([
  'function delay() view returns (uint64)',
  'function readyAt(bytes32) view returns (uint64)',
]);
const safeAbi = parseAbi([
  'function getOwners() view returns (address[])',
  'function getThreshold() view returns (uint256)',
]);
const tokenAbi = parseAbi(['function balanceOf(address) view returns (uint256)']);
const subAbi = parseAbi([
  'function pricePerEpoch() view returns (uint256)',
  'function platformBps() view returns (uint16)',
  'function guardianBps() view returns (uint16)',
  'function operatorBps() view returns (uint16)',
  'function vaults(address) view returns (uint256 paidThroughEpoch, address payer)',
]);
const historyEvents = parseAbi([
  // WatchtowerRegistry
  'event TemporaryPause(address indexed watcher, uint64 until)',
  'event Escalated(address indexed guardian)',
  'event OwnerPaused()',
  'event IncidentResolved()',
  'event WatcherRearmed(address indexed watcher)',
  // PayoutModule
  'event PayoutExecuted(uint256 indexed id, address indexed asset, address indexed to, uint256 amount)',
  'event PayoutQueued(uint256 indexed id, address indexed asset, address indexed to, uint256 amount, uint64 readyAt)',
  'event PayoutCancelled(uint256 indexed id)',
  // ActionTimelock
  'event Scheduled(bytes32 indexed id, address to, uint256 value, bytes data, uint8 operation, uint64 readyAt)',
  'event Cancelled(bytes32 indexed id)',
  'event Vetoed(bytes32 indexed id, address indexed guardian)',
  'event Consumed(bytes32 indexed id)',
]);
const transferEvent = parseAbi(['event Transfer(address indexed from, address indexed to, uint256 value)'])[0];
// Calls that can sit in the timelock, so pending actions can be shown in words.
const adminAbi = parseAbi([
  'function rearm(address watcher)',
  'function resumeFromIncident()',
  'function addWatcher(address watcher)',
  'function removeWatcher(address watcher)',
  'function addGuardian(address guardian)',
  'function removeGuardian(address guardian)',
  'function setPolicy(uint64 heartbeatLifetime, uint64 maxBlockLag, uint64 pauseDuration, uint8 minFresh)',
  'function configureAsset(address asset, uint128 cap, uint128 threshold, uint32 window, uint32 maxPayouts)',
  'function setOperator(address newOperator)',
  'function addDelayExemption(address to)',
  'function setPayoutDelay(uint64 newDelay)',
  'function setDelay(uint64 newDelay)',
  'function setColdWallet(address coldWallet)',
  'function transfer(address to, uint256 amount)',
  'function addOwnerWithThreshold(address owner, uint256 threshold)',
  'function removeOwner(address prevOwner, address owner, uint256 threshold)',
  'function swapOwner(address prevOwner, address oldOwner, address newOwner)',
  'function changeThreshold(uint256 threshold)',
  'function enableModule(address module)',
  'function disableModule(address prevModule, address module)',
  'function setGuard(address guard)',
  'function setModuleGuard(address moduleGuard)',
]);

// ---------------------------------------------------------------- state
let D; // deployment addresses
const SNAPSHOT_MAX_AGE_S = 30;
const labels = new Map();
const S = {
  scanned: 0n,
  events: [], // decoded registry / module / timelock events
  outflows: [], // {asset, amount, to, tx, block, logIndex, source}
  blockTs: new Map(), // block number (string) -> timestamp
  snap: null,
  target: null, // block the snapshot was read at
  busy: false,
  receivedAt: null,
};

const $ = (id) => document.getElementById(id);
const now = () => Date.now() / 1000;
const lc = (a) => (a || '').toLowerCase();

// ---------------------------------------------------------------- formatting
function short(a) { return a ? `${a.slice(0, 6)}…${a.slice(-4)}` : '–'; }
function addr(a, { link = true } = {}) {
  const l = labels.get(lc(a));
  const text = l ? `${l} <span class="muted">${short(a)}</span>` : `<span class="mono">${short(a)}</span>`;
  return link ? `<a href="${EXPLORER}/address/${a}" target="_blank" rel="noopener">${text}</a>` : text;
}
function txLink(h) { return `<a class="mono" href="${EXPLORER}/tx/${h}" target="_blank" rel="noopener">${h.slice(0, 10)}…</a>`; }
function blockLink(n) { return `<a class="mono" href="${EXPLORER}/block/${n}" target="_blank" rel="noopener">${Number(n).toLocaleString('en-US')}</a>`; }
function assetName(a) { return lc(a) === NATIVE ? 'ETH' : lc(a) === lc(D.token) ? 'hwgUSD' : short(a); }
function amount(asset, v) {
  const n = Number(formatUnits(BigInt(v), 18));
  if (lc(asset) === NATIVE) return `${trim(n, 6)} ETH`;
  return `${n.toLocaleString('en-US', { maximumFractionDigits: 2 })} hwgUSD`;
}
function trim(n, d) { return Number(n.toFixed(d)).toString(); }
function dur(s) {
  s = Math.max(0, Math.round(Number(s)));
  if (s < 90) return `${s}s`;
  if (s < 3600) return `${Math.floor(s / 60)}m ${String(s % 60).padStart(2, '0')}s`;
  if (s < 86400) return `${Math.floor(s / 3600)}h ${Math.floor((s % 3600) / 60)}m`;
  return `${Math.floor(s / 86400)}d ${Math.floor((s % 86400) / 3600)}h`;
}
// Live elements: <span data-ago="ts"> and <span data-until="ts">, updated every second.
function ago(ts) { return `<span data-ago="${Number(ts)}">${dur(now() - Number(ts))} ago</span>`; }
function until(ts, done = 'now') { return `<span data-until="${Number(ts)}" data-done="${done}">${dur(Number(ts) - now())}</span>`; }
function when(ts) {
  if (!ts) return '<span class="muted">…</span>';
  const d = new Date(Number(ts) * 1000);
  return `<span title="${d.toISOString()}">${d.toLocaleString('en-US', { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit' })}</span>`;
}
function pill(text, kind = '') { return `<span class="pill ${kind}">${text}</span>`; }
function pct(a, b) { return b > 0n ? Math.min(100, Number((BigInt(a) * 10000n) / BigInt(b)) / 100) : 0; }
function meter(p, kind = '') { return `<div class="meter ${kind}"><i style="width:${p}%"></i></div>`; }
function describeCall(to, value, data) {
  if ((data === '0x' || !data) && BigInt(value) > 0n) return `send ${amount(NATIVE, value)} to ${addr(to)}`;
  try {
    const { functionName, args = [] } = decodeFunctionData({ abi: adminAbi, data });
    const a = args.map((x) => (typeof x === 'string' && x.startsWith('0x') && x.length === 42 ? addr(x) : `<span class="mono">${x}</span>`));
    return `<span class="mono">${functionName}</span>(${a.join(', ')}) on ${addr(to)}`;
  } catch {
    return `call <span class="mono">${(data || '0x').slice(0, 10)}</span> on ${addr(to)}`;
  }
}

function tick() {
  for (const el of document.querySelectorAll('[data-ago]')) el.textContent = `${dur(now() - Number(el.dataset.ago))} ago`;
  for (const el of document.querySelectorAll('[data-until]')) {
    const left = Number(el.dataset.until) - now();
    el.textContent = left > 0 ? dur(left) : el.dataset.done;
  }
}

// ---------------------------------------------------------------- chain reads
async function scanLogs(toBlock) {
  while (S.scanned < toBlock) {
    const from = S.scanned + 1n;
    const to = from + CHUNK - 1n < toBlock ? from + CHUNK - 1n : toBlock;
    const [hist, eth, tok] = await Promise.all([
      client.getLogs({ address: [D.registry, D.payoutModule, D.timelock], events: historyEvents, fromBlock: from, toBlock: to }),
      client.getLogs({ address: SYSTEM, event: transferEvent, args: { from: D.safe }, fromBlock: from, toBlock: to }),
      client.getLogs({ address: D.token, event: transferEvent, args: { from: D.safe }, fromBlock: from, toBlock: to }),
    ]);
    for (const l of hist) if (l.eventName) S.events.push(l);
    for (const l of eth) S.outflows.push(outflow(l, NATIVE, 'EIP-7708 system log'));
    for (const l of tok) S.outflows.push(outflow(l, D.token, 'ERC-20 Transfer'));
    for (const l of [...hist, ...eth, ...tok]) if (l.blockTimestamp) S.blockTs.set(String(l.blockNumber), Number(l.blockTimestamp));
    S.scanned = to;
  }
  // Timestamps for any blocks we have logs in but no time for yet.
  const need = [...new Set([...S.events, ...S.outflows].map((l) => String(l.blockNumber ?? l.block)))].filter((b) => !S.blockTs.has(b));
  for (let i = 0; i < need.length; i += 10) {
    const blocks = await Promise.all(need.slice(i, i + 10).map((b) => client.getBlock({ blockNumber: BigInt(b) })));
    for (const b of blocks) S.blockTs.set(String(b.number), Number(b.timestamp));
  }
}

function outflow(l, asset, source) {
  return { asset, amount: l.args.value, to: l.args.to, tx: l.transactionHash, block: l.blockNumber, logIndex: l.logIndex, source };
}
const ts = (l) => S.blockTs.get(String(l.blockNumber ?? l.block));
const chainEvents = (target = S.target) => S.events
  .filter((e) => target == null || e.blockNumber <= target)
  .slice().sort((a, b) => Number(a.blockNumber - b.blockNumber) || (a.logIndex ?? 0) - (b.logIndex ?? 0));
const evs = (name, target = S.target) => chainEvents(target).filter((e) => e.eventName === name);
const visibleOutflows = () => S.outflows.filter((o) => S.target == null || o.block <= S.target);

async function readSnapshot(blockNumber) {
  const r = (address, abi, functionName, args) => client.readContract({ address, abi, functionName, args, blockNumber });
  const [status, freshCount, minFresh, lifetime, maxLag, pauseDuration, pausedUntil, pausedBy, incident, watchers, guardians,
    epoch, epochLength, ethAsset, tokAsset, ethUse, tokUse, payoutDelay, operator, operatorEpoch, tlDelay, owners, threshold,
    ethBal, tokBal, price, pBps, gBps, oBps, vault] = await Promise.all([
    r(D.registry, registryAbi, 'status'), r(D.registry, registryAbi, 'freshCount'), r(D.registry, registryAbi, 'minFresh'),
    r(D.registry, registryAbi, 'heartbeatLifetime'), r(D.registry, registryAbi, 'maxBlockLag'),
    r(D.registry, registryAbi, 'pauseDuration'), r(D.registry, registryAbi, 'pausedUntil'), r(D.registry, registryAbi, 'pausedBy'),
    r(D.registry, registryAbi, 'incidentPaused'), r(D.registry, registryAbi, 'getWatchers'), r(D.registry, registryAbi, 'getGuardians'),
    r(D.registry, registryAbi, 'currentEpoch'), r(D.registry, registryAbi, 'epochLength'),
    r(D.payoutModule, moduleAbi, 'assets', [NATIVE]), r(D.payoutModule, moduleAbi, 'assets', [D.token]),
    r(D.payoutModule, moduleAbi, 'usage', [NATIVE]), r(D.payoutModule, moduleAbi, 'usage', [D.token]),
    r(D.payoutModule, moduleAbi, 'payoutDelay'), r(D.payoutModule, moduleAbi, 'operator'), r(D.payoutModule, moduleAbi, 'operatorEpoch'),
    r(D.timelock, timelockAbi, 'delay'), r(D.safe, safeAbi, 'getOwners'), r(D.safe, safeAbi, 'getThreshold'),
    client.getBalance({ address: D.safe, blockNumber }), r(D.token, tokenAbi, 'balanceOf', [D.safe]),
    r(D.subscription, subAbi, 'pricePerEpoch'), r(D.subscription, subAbi, 'platformBps'), r(D.subscription, subAbi, 'guardianBps'),
    r(D.subscription, subAbi, 'operatorBps'), r(D.subscription, subAbi, 'vaults', [D.registry]),
  ]);
  const wInfo = await Promise.all(watchers.map((w) => r(D.registry, registryAbi, 'watchers', [w])));
  const qIds = evs('PayoutQueued', blockNumber).map((e) => e.args.id).slice(-25);
  const qInfo = await Promise.all(qIds.map((id) => r(D.payoutModule, moduleAbi, 'queue', [id])));
  const tIds = [...new Set(evs('Scheduled', blockNumber).slice().reverse().map((e) => e.args.id))].slice(0, 25);
  const tInfo = await Promise.all(tIds.map((id) => r(D.timelock, timelockAbi, 'readyAt', [id])));
  const asset = (cfg, use, bal) => ({
    enabled: cfg[0], window: Number(cfg[1]), maxPayouts: Number(cfg[2]), cap: cfg[3], threshold: cfg[4], spent: use[0], count: Number(use[1]), balance: bal,
  });
  return {
    status: Number(status), freshCount: Number(freshCount), minFresh: Number(minFresh), lifetime: Number(lifetime),
    maxLag: Number(maxLag), pauseDuration: Number(pauseDuration), pausedUntil: Number(pausedUntil), pausedBy, incident,
    watchers: watchers.map((a, i) => ({ addr: a, active: wInfo[i][0], armed: wInfo[i][1], lastHeartbeat: Number(wInfo[i][2]), lastBlock: Number(wInfo[i][3]) })),
    guardians, epoch, epochLength: Number(epochLength), payoutDelay: Number(payoutDelay), operator, operatorEpoch, tlDelay: Number(tlDelay),
    owners, threshold: Number(threshold),
    assets: { [NATIVE]: asset(ethAsset, ethUse, ethBal), [lc(D.token)]: asset(tokAsset, tokUse, tokBal) },
    sub: { price, pBps: Number(pBps), gBps: Number(gBps), oBps: Number(oBps), paidThrough: vault[0], payer: vault[1] },
    queue: qIds.map((id, i) => ({ id, asset: qInfo[i][0], readyAt: Number(qInfo[i][1]), opEpoch: qInfo[i][2], done: qInfo[i][3], to: qInfo[i][4], amount: qInfo[i][5] })),
    timelock: tIds.map((id, i) => ({ id, readyAt: Number(tInfo[i]) })),
  };
}

// ---------------------------------------------------------------- render
function isFresh(w, s) { return w.active && w.lastHeartbeat > 0 && now() <= w.lastHeartbeat + s.lifetime; }

function capTripped(s) {
  return Object.entries(s.assets).filter(([, a]) => a.enabled && (a.spent >= a.cap || a.count >= a.maxPayouts)).map(([k]) => k);
}

// When the oldest payout still inside the window ages out (budget starts to refill).
function refillAt(asset, s) {
  const a = s.assets[lc(asset)];
  const inWin = evs('PayoutExecuted').filter((e) => lc(e.args.asset) === lc(asset)).map(ts).filter((t) => t && t > now() - a.window);
  return inWin.length ? Math.min(...inWin) + a.window : null;
}

function renderBanner(s) {
  const fresh = s.watchers.filter((w) => isFresh(w, s)).length;
  let cls; let title; let reason; let key;
  if (s.status === 3) {
    key = '3'; cls = 'b-incident'; title = 'Incident pause';
    const last = chainEvents().reverse().find((e) => e.eventName === 'Escalated' || e.eventName === 'OwnerPaused');
    const who = last?.eventName === 'Escalated' ? `Guardian ${addr(last.args.guardian)} escalated a watchtower pause` : 'The cold owners paused payouts';
    reason = `${who}. Payouts stay blocked until the owners approve <span class="mono">resumeFromIncident</span> through the timelock, and monitoring is fresh again.`;
  } else if (s.status === 2) {
    key = '2'; cls = 'b-pause'; title = 'Paused by a watchtower';
    reason = `${addr(s.pausedBy)} saw abnormal outflow and paused payouts. The pause ends in ${until(s.pausedUntil, 'a moment')} unless a guardian escalates it to an incident. That watchtower cannot pause again until the owners rearm it.`;
  } else if (s.status === 1) {
    key = '1'; cls = 'b-lock'; title = 'Locked: monitoring is stale';
    const latest = Math.max(0, ...s.watchers.map((w) => w.lastHeartbeat));
    reason = `${fresh === 0 ? 'No watchtower has' : `Only ${fresh} of ${s.watchers.length} watchtowers have`} a fresh heartbeat; ${s.minFresh} are required. Every payout is refused until enough watchtowers report again, so losing the monitors fails closed.${latest ? ` Last heartbeat ${ago(latest)}.` : ''}`;
  } else if (fresh < s.minFresh) {
    key = 'estimate'; cls = 'b-lock'; title = 'Monitoring freshness may have expired';
    reason = `The browser estimates ${fresh} fresh watchtowers; ${s.minFresh} are required. Last observed on-chain state: available at block ${blockLink(S.target)}. Waiting for a fresh chain read to confirm the current payout state.`;
  } else if (S.receivedAt == null || now() - S.receivedAt > SNAPSHOT_MAX_AGE_S) {
    key = 'unknown'; cls = 'b-loading'; title = 'Status needs a fresh chain read';
    reason = `Last observed on-chain state: available at block ${blockLink(S.target)}. The snapshot is too old to report current payout availability.`;
  } else {
    const tripped = capTripped(s);
    if (tripped.length) {
      key = 'cap'; cls = 'b-cap'; title = `Open, but the ${tripped.map(assetName).join(' and ')} budget is used up`;
      reason = tripped.map((k) => {
        const a = s.assets[k];
        const r = refillAt(k, s);
        const why = a.count >= a.maxPayouts ? `${a.count} of ${a.maxPayouts} payouts` : `${amount(k, a.spent)} of ${amount(k, a.cap)}`;
        return `${why} used in the last ${a.window}s. More ${assetName(k)} payouts revert with <span class="mono">CapExceeded</span>${r ? ` until ${until(r, 'now')} from now` : ''}.`;
      }).join(' ');
    } else {
      key = '0'; cls = 'b-ok'; title = 'Payouts open';
      reason = `${fresh} of ${s.watchers.length} watchtowers are estimated fresh. Payouts are constrained by each asset's rolling cap and require fresh monitoring.`;
    }
  }
  $('banner').className = `banner ${cls}`;
  $('state-title').textContent = title;
  $('state-reason').innerHTML = reason;
  const eth = s.assets[NATIVE]; const tok = s.assets[lc(D.token)];
  $('state-facts').innerHTML = [
    `Safe holds <b>${amount(NATIVE, eth.balance)}</b> · <b>${amount(D.token, tok.balance)}</b>`,
    `Fresh watchtowers (estimated) <b>${fresh}/${s.watchers.length}</b> (need ${s.minFresh})`,
    `Window budget left <b>${amount(NATIVE, eth.cap > eth.spent ? eth.cap - eth.spent : 0n)}</b>`,
    `Read at block <b>${Number(S.target).toLocaleString('en-US')}</b>`,
    `Snapshot received ${S.receivedAt == null ? 'at an unknown time' : ago(S.receivedAt)}`,
  ].map((x) => `<span>${x}</span>`).join('');
  for (const el of document.querySelectorAll('.lg')) el.classList.toggle('on', el.dataset.s === key);
}

function renderWatchers(s) {
  const rows = s.watchers.map((w) => {
    const age = now() - w.lastHeartbeat;
    const fresh = isFresh(w, s);
    const left = w.lastHeartbeat ? Math.max(0, 100 - (age / s.lifetime) * 100) : 0;
    const lag = Number(S.target) - w.lastBlock;
    const hb = w.lastHeartbeat
      ? `${fresh ? pill('fresh', 'ok') : pill('stale', 'lock')} ${ago(w.lastHeartbeat)}${meter(left, fresh ? '' : 'bad')}`
      : pill('never reported');
    const right = !w.active ? pill('removed') : w.armed ? pill('armed', 'ok') : pill('used · needs owner rearm', 'warn');
    return `<tr><td>${addr(w.addr)}</td><td>${hb}</td><td>${w.lastBlock ? blockLink(w.lastBlock) : '–'}<span class="sm">${w.lastBlock ? `${lag.toLocaleString('en-US')} blocks behind` : ''}</span></td><td>${right}</td></tr>`;
  });
  $('watchers').innerHTML = rows.join('') || '<tr><td colspan="4" class="muted">No watchtowers registered.</td></tr>';
  const fresh = s.watchers.filter((w) => isFresh(w, s)).length;
  $('wt-summary').textContent = `${fresh} of ${s.watchers.length} fresh · ${s.watchers.filter((w) => w.armed).length} armed`;
  $('hb-life').textContent = `${s.lifetime} seconds`;
  $('min-fresh').textContent = String(s.minFresh);
}

function renderBudgets(s) {
  $('win-label').textContent = `per ${s.assets[NATIVE].window}s rolling window`;
  $('budgets').innerHTML = Object.entries(s.assets).map(([k, a]) => {
    if (!a.enabled) return `<div class="asset"><div class="asset-h"><b>${assetName(k)}</b>${pill('disabled')}</div></div>`;
    const p = pct(a.spent, a.cap);
    const full = a.spent >= a.cap || a.count >= a.maxPayouts;
    const r = refillAt(k, s);
    return `<div class="asset">
      <div class="asset-h"><b>${assetName(k)}</b>${full ? pill('cap reached', 'warn') : pill(`${trim(100 - p, 1)}% left`, 'ok')}</div>
      <div class="big">${amount(k, a.spent)} <small>of ${amount(k, a.cap)} used</small></div>
      ${meter(p, full ? 'bad' : p >= 60 ? 'warn' : '')}
      <div class="row">
        <span>Payouts <b>${a.count}/${a.maxPayouts}</b></span>
        <span>Queue above <b>${amount(k, a.threshold)}</b></span>
        ${r ? `<span>Refills in <b>${until(r, 'now')}</b></span>` : ''}
      </div>
    </div>`;
  }).join('');
}

function renderQueue(s) {
  const executed = new Set(evs('PayoutExecuted').map((e) => String(e.args.id)));
  const cancelled = new Set(evs('PayoutCancelled').map((e) => String(e.args.id)));
  const items = s.queue.map((q) => {
    let st; let order;
    if (q.done && executed.has(String(q.id))) { st = pill('executed', 'ok'); order = 2; }
    else if (q.done || cancelled.has(String(q.id))) { st = pill('cancelled'); order = 2; }
    else if (q.opEpoch !== s.operatorEpoch) { st = pill('void · signer revoked', 'bad'); order = 1; }
    else if (q.readyAt > now()) { st = pill(`ready in ${until(q.readyAt, '0s')}`, 'warn'); order = 0; }
    else { st = pill('ready to execute', 'lock'); order = 0; }
    return { order, id: q.id, html: `<li><div class="l1"><span>#${q.id} · <b>${amount(q.asset, q.amount)}</b> → ${addr(q.to)}</span>${st}</div><div class="l2">Matures ${when(q.readyAt)}</div></li>` };
  }).sort((a, b) => a.order - b.order || Number(b.id - a.id));
  const pending = items.filter((i) => i.order < 2).length;
  $('q-count').textContent = `${pending} pending`;
  $('queue').innerHTML = items.length ? `<ul class="list">${items.slice(0, 6).map((i) => i.html).join('')}</ul>` : '<p class="empty">No large payouts have been queued.</p>';
  $('payout-delay').textContent = `${s.payoutDelay} seconds`;
}

function renderPauses(s) {
  const names = ['TemporaryPause', 'Escalated', 'OwnerPaused', 'IncidentResolved', 'WatcherRearmed'];
  const list = chainEvents().filter((e) => names.includes(e.eventName)).reverse().slice(0, 8);
  if (!list.length) { $('pauses').innerHTML = '<p class="empty">No pauses yet.</p>'; return; }
  const sorted = visibleOutflows().sort((a, b) => Number(a.block - b.block) || a.logIndex - b.logIndex);
  $('pauses').innerHTML = `<ul class="list">${list.map((e) => {
    const t = ts(e);
    let title; let detail = '';
    if (e.eventName === 'TemporaryPause') {
      title = `${pill('watchtower pause', 'warn')} ${addr(e.args.watcher)} paused payouts until ${when(Number(e.args.until))}`;
      // N3: from the first outflow of the burst that preceded the pause to the pause block.
      const before = sorted.filter((o) => o.block <= e.blockNumber);
      const last = before[before.length - 1];
      if (last && t && ts(last) && t - ts(last) <= 2 * s.assets[NATIVE].window) {
        const win = s.assets[lc(last.asset)]?.window || 60;
        const burst = before.filter((o) => o.asset === last.asset && ts(o) && ts(o) > ts(last) - win);
        const first = burst[0];
        const total = burst.reduce((x, o) => x + BigInt(o.amount), 0n);
        detail = `Burst: ${burst.length} outflows, ${amount(last.asset, total)}, first in block ${blockLink(first.block)}. Paused <b>${Number(e.blockNumber - first.block)} blocks / ${t - ts(first)}s</b> later.`;
      }
    } else if (e.eventName === 'Escalated') title = `${pill('incident', 'bad')} Guardian ${addr(e.args.guardian)} escalated the pause`;
    else if (e.eventName === 'OwnerPaused') title = `${pill('incident', 'bad')} Cold owners paused payouts`;
    else if (e.eventName === 'IncidentResolved') title = `${pill('resolved', 'ok')} Owners resumed payouts after review`;
    else title = `${pill('rearmed', 'ok')} ${addr(e.args.watcher)} can pause again`;
    return `<li><div class="l1"><span>${title}</span><span class="muted">${t ? ago(t) : ''}</span></div><div class="l2">${detail ? `${detail} ` : ''}Block ${blockLink(e.blockNumber)} · ${txLink(e.transactionHash)}</div></li>`;
  }).join('')}</ul>`;
}

function renderOutflows() {
  const viaModule = new Set(evs('PayoutExecuted').map((e) => e.transactionHash));
  const rows = visibleOutflows().sort((a, b) => Number(b.block - a.block) || b.logIndex - a.logIndex).slice(0, 15).map((o) => {
    const t = ts(o);
    const path = viaModule.has(o.transactionHash ?? o.tx) ? pill('payout module', 'ok') : pill('owner transaction');
    return `<tr><td>${t ? ago(t) : '…'}<span class="sm">block ${Number(o.block).toLocaleString('en-US')}</span></td><td class="num">${amount(o.asset, o.amount)}</td><td>${addr(o.to)}</td><td><span class="sm" style="color:inherit">${o.source}</span></td><td>${path}</td><td>${txLink(o.tx)}</td></tr>`;
  });
  $('outflows').innerHTML = rows.join('') || '<tr><td colspan="6" class="muted">No outflows from the Safe yet.</td></tr>';
}

function renderTimelock(s) {
  const cycles = [];
  const current = new Map();
  for (const e of chainEvents()) {
    if (e.eventName === 'Scheduled') {
      const cycle = {event: e, status: null};
      cycles.push(cycle);
      current.set(e.args.id, cycle);
    } else if (current.has(e.args?.id)) {
      const cycle = current.get(e.args.id);
      if (e.eventName === 'Consumed') cycle.status = pill('executed', 'ok');
      if (e.eventName === 'Cancelled') cycle.status = pill('cancelled');
      if (e.eventName === 'Vetoed') cycle.status = pill(`vetoed by ${labels.get(lc(e.args.guardian)) || 'guardian'}`, 'bad');
    }
  }
  const ready = new Map(s.timelock.map((t) => [t.id, t.readyAt]));
  const items = cycles.reverse().slice(0, 6).map((cycle) => {
    const e = cycle.event;
    let st = cycle.status;
    if (!st) {
      const r = ready.get(e.args.id);
      st = !r ? pill('not active in this snapshot')
        : r > now() ? pill(`in review · ${until(r, 'matured')}`, 'warn') : pill('matured · owners may execute', 'lock');
    }
    return `<li><div class="l1"><span>${describeCall(e.args.to, e.args.value, e.args.data)}</span>${st}</div><div class="l2">Scheduled ${ts(e) ? ago(ts(e)) : ''} · ${txLink(e.transactionHash)}</div></li>`;
  });
  $('tl-delay').textContent = `${s.tlDelay}s review`;
  $('timelock').innerHTML = items.length ? `<ul class="list">${items.join('')}</ul>` : '<p class="empty">Nothing scheduled.</p>';
}

function kv(rows) { return rows.map(([k, v]) => `<dt>${k}</dt><dd>${v}</dd>`).join(''); }

function renderPolicy(s) {
  $('policy').innerHTML = kv([
    ['Cold owners', `${s.threshold} of ${s.owners.length}`],
    ['Hot payout signer', addr(s.operator)],
    ['Guardians', String(s.guardians.length)],
    ['Heartbeat lifetime', `${s.lifetime}s`],
    ['Fresh watchtowers needed', String(s.minFresh)],
    ['Max checkpoint lag', `${s.maxLag} blocks`],
    ['Watchtower pause length', `${s.pauseDuration}s`],
    ['Large-payout delay', `${s.payoutDelay}s`],
    ['Admin timelock', `${s.tlDelay}s`],
  ]);
  const paid = s.sub.paidThrough > s.epoch;
  $('subscription').innerHTML = kv([
    ['Price', `${amount(NATIVE, s.sub.price)} / epoch`],
    ['Epoch length', dur(s.epochLength)],
    ['Split', `${s.sub.pBps / 100}% platform · ${s.sub.gBps / 100}% guardians · ${s.sub.oBps / 100}% watchtowers`],
    ['Watchtower pay', 'per counted heartbeat'],
    ['This vault', paid ? pill(`paid through epoch ${s.sub.paidThrough - 1n}`, 'ok') : pill('not paid this epoch', 'warn')],
  ]);
}

function renderContracts() {
  $('contracts').innerHTML = kv([
    ['Safe (hot wallet)', addr(D.safe)],
    ['PayoutModule', addr(D.payoutModule)],
    ['WatchtowerRegistry', addr(D.registry)],
    ['ActionTimelock', addr(D.timelock)],
    ['OwnerTxGuard', addr(D.ownerGuard)],
    ['PayoutModuleGuard', addr(D.moduleGuard)],
    ['Subscription', addr(D.subscription)],
    ['hwgUSD (demo token)', addr(D.token)],
  ]);
}

// ---------------------------------------------------------------- loop
async function refresh() {
  if (S.busy) return;
  S.busy = true;
  try {
    const latest = await client.getBlockNumber({ cacheTime: 0 });
    const target = latest - 1n; // one behind head: load-balanced RPCs can lag by a block
    await scanLogs(target);
    const snap = await readSnapshot(target);
    S.snap = snap;
    S.target = target;
    S.receivedAt = now();
    $('conn').textContent = 'live';
    $('conn').className = 'conn live';
    $('head').innerHTML = `block ${blockLink(target)}`;
    $('err').hidden = true;
    render();
  } catch (e) {
    console.error(e);
    $('conn').textContent = 'RPC unreachable, retrying';
    $('conn').className = 'conn down';
    $('err').hidden = false;
    $('err').textContent = `Last error: ${e.shortMessage || e.message}`;
  } finally {
    S.busy = false;
  }
}

function render() {
  const s = S.snap;
  if (!s) return;
  renderBanner(s);
  renderWatchers(s);
  renderBudgets(s);
  renderQueue(s);
  renderPauses(s);
  renderOutflows();
  renderTimelock(s);
  renderPolicy(s);
}

async function main() {
  D = await fetch('deployment.json', { cache: 'no-store' }).then((r) => r.json());
  D.watchers.forEach((a, i) => labels.set(lc(a), `Watchtower ${i + 1}`));
  D.guardians.forEach((a, i) => labels.set(lc(a), `Guardian ${i + 1}`));
  D.owners.forEach((a, i) => labels.set(lc(a), `Owner ${i + 1}`));
  labels.set(lc(D.hotSigner), 'Hot signer');
  labels.set(lc(D.coldWallet), 'Cold wallet');
  labels.set(lc(D.safe), 'Safe');
  for (const k of ['payoutModule', 'registry', 'timelock', 'ownerGuard', 'moduleGuard', 'subscription']) {
    labels.set(lc(D[k]), { payoutModule: 'PayoutModule', registry: 'Registry', timelock: 'Timelock', ownerGuard: 'OwnerTxGuard', moduleGuard: 'ModuleGuard', subscription: 'Subscription' }[k]);
  }
  labels.set(lc(D.token), 'hwgUSD');
  getAddress(D.safe); // sanity check the file
  S.scanned = BigInt(D.startBlock) - 1n;
  renderContracts();
  await refresh();
  setInterval(refresh, POLL_MS);
  setInterval(() => { tick(); }, 1000);
  setInterval(render, 5000); // freshness can lapse between blocks
}

main().catch((e) => {
  console.error(e);
  $('state-title').textContent = 'Could not load the deployment';
  $('state-reason').textContent = e.message;
});
