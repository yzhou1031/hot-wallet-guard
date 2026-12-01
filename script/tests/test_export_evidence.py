import importlib.util
import json
from pathlib import Path


def exporter():
    path = Path(__file__).parents[1] / 'export_evidence.py'
    spec = importlib.util.spec_from_file_location('export_evidence', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_export_discards_free_text_and_calculates_latency_from_first_outflow(tmp_path):
    secret = 'https://provider.invalid/private-key?token=do-not-export'
    rows = [dict(type='start', rpc=secret, t=99, watcher=1),
            dict(type='outflow', t=113, watcher=1, asset='ETH', amount=3, block=10, block_ts=100,
                 tx='0x'+'1'*64, log_index=0, reason=secret),
            dict(type='outflow', t=114, watcher=1, asset='ETH', amount=3, block=11, block_ts=112,
                 tx='0x'+'2'*64, log_index=0),
            dict(type='detect', t=150, watcher=1, asset='ETH', trigger_block=11, threshold=5),
            dict(type='pause_sent', t=160, watcher=1, block=12, status=1, gasUsed=42,
                 inclusion_after_s=12, blocks_after_trigger=1),
            dict(type='error', t=161, watcher=1, error=secret)]
    path = tmp_path / 'watcher1.jsonl'
    path.write_text('\n'.join(json.dumps(r) for r in rows))
    result = exporter().export_evidence([path])
    assert secret not in json.dumps(result)
    assert len(result['records']) == 4
    assert result['trials'][0]['observation_after_first_s'] == 50
    assert result['trials'][0]['inclusion_after_first_s'] == 24
    assert result['trials'][0]['blocks_after_first'] == 2
    assert result['comparative_coverage_measured'] is False


def test_unmatched_pause_does_not_invent_a_latency(tmp_path):
    path = tmp_path / 'watcher1.jsonl'
    path.write_text(json.dumps(dict(type='pause_sent', t=200, watcher=1, block=9, status=1)))
    assert exporter().export_evidence([path])['trials'] == []
