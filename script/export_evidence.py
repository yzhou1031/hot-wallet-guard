"""Export allowlisted public measurements, never raw RPC/error text or role keys."""
import argparse
from collections import Counter
from datetime import datetime, timezone
import json
import math
from pathlib import Path
import re

KINDS = {'outflow', 'detect', 'pause_sent', 'pause_lost_race', 'pause_reverted', 'heartbeat'}
NUMBERS = {'t', 'watcher', 'amount', 'block', 'block_ts', 'log_index', 'observed_after_s',
           'window_total', 'threshold', 'trigger_block', 'first_block', 'first_ts',
           'detect_after_s', 'status', 'gasUsed', 'inclusion_after_s', 'blocks_after_trigger',
           'blocks_after_first', 'checkpoint'}


def sanitize(row):
    if row.get('type') not in KINDS:
        return None
    clean = {'type': row['type']}
    for key in NUMBERS:
        value = row.get(key)
        if type(value) in (int, float) and math.isfinite(value):
            clean[key] = value
    for key in ('tx', 'trigger_tx'):
        if re.fullmatch(r'0x[0-9a-fA-F]{64}', str(row.get(key, ''))):
            clean[key] = row[key]
    for key in ('to', 'paused_by'):
        if re.fullmatch(r'0x[0-9a-fA-F]{40}', str(row.get(key, ''))):
            clean[key] = row[key]
    if row.get('asset') == 'ETH' or re.fullmatch(r'0x[0-9a-fA-F]{40}', str(row.get('asset', ''))):
        clean['asset'] = row['asset']
    if row.get('source') in ('EIP-7708', 'ERC-20'):
        clean['source'] = row['source']
    return clean


def export_evidence(paths, window_s=60):
    records = []
    for path in paths:
        for line in Path(path).read_text(encoding='utf-8-sig').splitlines():
            row = sanitize(json.loads(line))
            if row:
                records.append(row)
    records.sort(key=lambda r: r.get('t', 0))
    trials = []
    for detected in (r for r in records if r['type'] == 'detect'):
        watcher, trigger = detected.get('watcher'), detected.get('trigger_block')
        candidates = [r for r in records if r['type'] == 'outflow' and r.get('watcher') == watcher
                      and r.get('asset') == detected.get('asset') and r.get('block') == trigger]
        if not candidates:
            continue
        trigger_ts = max(r['block_ts'] for r in candidates)
        outflows = {(r.get('tx'), r.get('log_index')): r for r in records
                    if r['type'] == 'outflow' and r.get('watcher') == watcher
                    and r.get('asset') == detected.get('asset')
                    and trigger_ts - window_s < r.get('block_ts', 0) <= trigger_ts
                    and r.get('block', 0) <= trigger}
        first = min(outflows.values(), key=lambda r: (r['block_ts'], r['log_index']))
        trial = {'watcher': watcher, 'trigger_block': trigger, 'first_block': first['block'],
                 'first_ts': first['block_ts'], 'asset': detected.get('asset'),
                 'observation_after_first_s': round(detected['t'] - first['block_ts'], 3)}
        # A response is linked by its explicitly recorded trigger block, or by
        # the historical block-distance field. Never pair unrelated incidents.
        pauses = [r for r in records if r['type'] in ('pause_sent', 'pause_lost_race')
                  and r.get('watcher') == watcher and r.get('t', 0) >= detected['t']
                  and r.get('trigger_block', r.get('block', 0) - r.get('blocks_after_trigger', -1)) == trigger]
        if pauses:
            response = pauses[0]
            if 'inclusion_after_s' in response:
                # Old bot logs measured from the threshold-crossing outflow.
                offset = 0 if 'first_block' in response else trigger_ts - first['block_ts']
                trial['inclusion_after_first_s'] = response['inclusion_after_s'] + offset
            trial.update({'blocks_after_first': response['block'] - first['block'],
                          'pause_status': response.get('status'), 'pause_tx': response.get('tx')})
        trials.append(trial)
    gas = Counter((r.get('status'), r['gasUsed']) for r in records
                  if r['type'] == 'heartbeat' and 'gasUsed' in r)
    return {'schema_version': 1, 'exported_at_utc': datetime.now(timezone.utc).isoformat(),
            'kind': 'historical_watchtower_log_export', 'window_s': window_s,
            'comparative_coverage_measured': False,
            'limitations': ['Historical process observations, not a new chain experiment.',
                            'No trace denominator, baseline gas comparison or false-pause workload.',
                            'Heartbeat counted/uncounted status is not present in legacy process logs.'],
            'records': records, 'trials': trials,
            'heartbeat_gas_cases': [{'status': status, 'gas_used': gas_used, 'count': count}
                                    for (status, gas_used), count in sorted(gas.items())]}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('logs', nargs='+', type=Path)
    parser.add_argument('--out', required=True, type=Path)
    args = parser.parse_args()
    result = export_evidence(args.logs)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2) + '\n', encoding='utf-8')
    print(f"Exported {len(result['records'])} public records and {len(result['trials'])} watcher observations")
