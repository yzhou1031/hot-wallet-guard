"""Owner operations regressions using public synthetic keys and offline RPC doubles."""
from types import SimpleNamespace
import pytest
from ops.__main__ import Ops

class View:
    def __init__(self, value): self.value = value
    def call(self, *args, **kwargs): return self.value

def test_read_only_ops_requires_no_signing_key(tmp_path):
    # __init__ currently exits before any read when neither relayer key is supplied.
    # Validate this by stubbing all ABI and Web3 construction, without real keys/RPC.
    import ops.__main__ as module
    from unittest.mock import patch
    contract = SimpleNamespace(abi=[])
    fake_w3 = SimpleNamespace(eth=SimpleNamespace(contract=lambda *a, **kw: contract))
    deployment = {key: "0x0000000000000000000000000000000000000001"
                  for key in ("safe", "registry", "payoutModule", "timelock", "ownerGuard", "token")}
    with patch.object(module, "Web3") as web3, patch.object(module, "abi", return_value=[]):
        web3.return_value = fake_w3
        web3.to_checksum_address.side_effect = lambda s: s
        Ops("http://fake", deployment, {})

def test_owner_keys_rejects_duplicate_signers_before_threshold():
    # Public synthetic key 1; does not read or expose any project credentials.
    key = "0x" + "0" * 63 + "1"
    from eth_account import Account
    address = Account.from_key(key).address
    second_owner = Account.from_key("0x" + "0" * 63 + "2").address
    op = Ops.__new__(Ops)
    op.safe = SimpleNamespace(functions=SimpleNamespace(
        getOwners=lambda: View([address, second_owner]), getThreshold=lambda: View(2)))
    op.env = {"OWNER1_PK": key, "OWNER2_PK": key}
    with pytest.raises(SystemExit):
        op.owner_keys()

def test_control_safe_signatures_recover_sorted_owner_quorum():
    from eth_account import Account
    keys = ["0x" + "0" * 63 + str(i) for i in (1, 2, 3)]
    owners = [Account.from_key(k).address for k in keys]
    h = bytes.fromhex("ab" * 32)
    captured = []
    functions = SimpleNamespace(
        getOwners=lambda: View(owners), getThreshold=lambda: View(2),
        nonce=lambda: View(7), getTransactionHash=lambda *args: View(h),
        execTransaction=lambda *args: args)
    op = Ops.__new__(Ops)
    op.safe = SimpleNamespace(functions=functions)
    op.env = {f"OWNER{i}_PK": key for i, key in enumerate(keys, 1)}
    op.read = lambda fn: fn.call()
    op.send = lambda fn, label: captured.append(fn)
    op.safe_tx(owners[2], 0, b"\x12\x34", "synthetic")
    assert len(captured) == 1
    payload = captured[0]
    assert payload[3:9] == (0, 0, 0, 0, "0x" + "0" * 40, "0x" + "0" * 40)
    sigs = payload[-1]
    assert len(sigs) == 130
    recovered = [Account._recover_hash(h, signature=sigs[i:i + 65]) for i in (0, 65)]
    assert recovered == sorted(owners[:2], key=lambda address: int(address, 16))

def test_control_simulation_rejection_never_broadcasts():
    from unittest.mock import Mock
    from web3.exceptions import ContractLogicError
    op = Ops.__new__(Ops)
    op.relayer = SimpleNamespace(address="0x" + "0" * 39 + "1")
    broadcast = Mock()
    op.w3 = SimpleNamespace(eth=SimpleNamespace(send_raw_transaction=broadcast))
    fn = SimpleNamespace(call=Mock(side_effect=ContractLogicError("synthetic rejection")))
    with pytest.raises(SystemExit, match="Nothing sent"):
        op.send(fn, "synthetic")
    broadcast.assert_not_called()

def test_control_protected_resumes_scheduled_exact_call():
    destination = "0x" + "0" * 39 + "1"
    payload = b"\x12\x34"
    op = Ops.__new__(Ops)
    op.timelock = SimpleNamespace(functions=SimpleNamespace(readyAt=lambda oid: View(200)))
    op.op_id = lambda to, value, data: bytes.fromhex("ab" * 32)
    op.read = lambda fn: fn.call()
    waited, sent = [], []
    op.wait_until = lambda t: waited.append(t)
    op.safe_tx = lambda to, value, data, label: sent.append((to, value, data, label))
    op.protected(destination, 123, payload, "synthetic")
    assert waited == [200]
    assert sent == [(destination, 123, payload, "execute")]
