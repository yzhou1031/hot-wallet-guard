// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Enum} from "@safe/libraries/Enum.sol";
import {ISafeMinimal} from "./interfaces/ISafeMinimal.sol";
import {WatchtowerRegistry} from "./WatchtowerRegistry.sol";

/// @title PayoutModule
/// @notice The only routine way funds leave the protected Safe. The hot signer (`operator`) can pay out ETH and
///         allowlisted ERC-20s, subject to:
///         - F1 rolling cap: successful gross payouts of an asset over any interval (t - window, t] total at most
///           `cap`, and at most `maxPayouts` payouts fall in that interval. Kept exact with a pruned history.
///         - F2 delay: payouts above `threshold` must be queued and wait `payoutDelay`. Every check is repeated
///           when the payout executes.
///         - F3 exemption: approved exchange-controlled destinations skip only the delay.
///         - Registry state: payouts revert unless the registry reports `Available`.
/// @dev Admin functions are callable only by the Safe. `OwnerTxGuard` lets the tightening ones through immediately
///      and requires a matured, non-vetoed timelock operation for the loosening ones.
contract PayoutModule {
    address public constant NATIVE = address(0);

    struct Asset {
        bool enabled;
        uint32 window; // seconds; fixed once set so pruned history can never be undercounted
        uint32 maxPayouts; // max successful payouts inside any window
        uint128 cap; // max gross outflow inside any window, native units
        uint128 threshold; // payouts above this must be queued unless the destination is exempt
    }

    struct Entry {
        uint64 time;
        uint192 amount;
    }

    struct Ledger {
        uint256 head; // index of the oldest entry still inside the window
        uint256 windowSum; // sum of entries[head..]
        Entry[] entries;
    }

    struct Queued {
        address asset;
        uint64 readyAt;
        uint64 operatorEpoch;
        bool done;
        address to;
        uint128 amount;
    }

    ISafeMinimal public immutable safe;
    WatchtowerRegistry public immutable registry;

    address public operator;
    uint64 public operatorEpoch; // bumping it invalidates every queued request from earlier operators
    uint64 public payoutDelay;
    uint256 public nextId = 1;

    mapping(address => Asset) public assets;
    mapping(address => Ledger) internal ledgers;
    mapping(address => bool) public delayExempt;
    mapping(uint256 => Queued) public queue;

    bool private locked;

    event PayoutExecuted(uint256 indexed id, address indexed asset, address indexed to, uint256 amount);
    event PayoutQueued(
        uint256 indexed id, address indexed asset, address indexed to, uint256 amount, uint64 readyAt
    );
    event PayoutCancelled(uint256 indexed id);
    event AssetConfigured(
        address indexed asset, uint128 cap, uint128 threshold, uint32 window, uint32 maxPayouts
    );
    event AssetDisabled(address indexed asset);
    event OperatorSet(address indexed operator, uint64 epoch);
    event DelayExemptionSet(address indexed to, bool exempt);
    event PayoutDelaySet(uint64 delay);

    error NotSafe();
    error NotOperator();
    error AssetNotEnabled();
    error ZeroAmount();
    error BadRecipient();
    error NeedsQueue();
    error AboveCap();
    error CapExceeded();
    error TooManyPayouts();
    error NotOperational(WatchtowerRegistry.Status status);
    error TransferFailed();
    error NotReady();
    error UnknownOrDone();
    error StaleOperator();
    error NotTightening();
    error WindowFixed();
    error BadConfig();
    error Reentrant();

    modifier onlySafe() {
        if (msg.sender != address(safe)) revert NotSafe();
        _;
    }

    modifier onlyOperator() {
        if (msg.sender != operator || operator == address(0)) revert NotOperator();
        _;
    }

    modifier nonReentrant() {
        if (locked) revert Reentrant();
        locked = true;
        _;
        locked = false;
    }

    constructor(address safe_, address registry_, address operator_, uint64 payoutDelay_) {
        safe = ISafeMinimal(safe_);
        registry = WatchtowerRegistry(registry_);
        operator = operator_;
        payoutDelay = payoutDelay_;
        emit OperatorSet(operator_, 0);
        emit PayoutDelaySet(payoutDelay_);
    }

    // ------------------------------------------------------------------
    // Operator path
    // ------------------------------------------------------------------

    /// @notice Immediate payout: at or below the threshold, or to a delay-exempt destination.
    function payout(address asset, address to, uint256 amount) external onlyOperator nonReentrant {
        Asset storage a = assets[asset];
        if (!a.enabled) revert AssetNotEnabled();
        if (amount > a.threshold && !delayExempt[to]) revert NeedsQueue();
        _execute(0, asset, to, amount);
    }

    /// @notice Queue a payout. It becomes executable after `payoutDelay`.
    function queuePayout(address asset, address to, uint256 amount)
        external
        onlyOperator
        returns (uint256 id)
    {
        Asset storage a = assets[asset];
        if (!a.enabled) revert AssetNotEnabled();
        if (amount == 0) revert ZeroAmount();
        if (amount > a.cap) revert AboveCap();
        if (to == address(0) || to == address(safe)) revert BadRecipient();
        id = nextId++;
        uint64 readyAt = uint64(block.timestamp) + payoutDelay;
        queue[id] = Queued({
            asset: asset,
            readyAt: readyAt,
            operatorEpoch: operatorEpoch,
            done: false,
            to: to,
            amount: uint128(amount)
        });
        emit PayoutQueued(id, asset, to, amount, readyAt);
    }

    /// @notice Execute a matured queued payout. Cap, asset, pause and monitoring are all checked again now.
    function executeQueued(uint256 id) external onlyOperator nonReentrant {
        Queued storage q = queue[id];
        if (q.readyAt == 0 || q.done) revert UnknownOrDone();
        if (q.operatorEpoch != operatorEpoch) revert StaleOperator();
        if (block.timestamp < q.readyAt) revert NotReady();
        if (!assets[q.asset].enabled) revert AssetNotEnabled();
        q.done = true; // rolled back if the payout reverts
        _execute(id, q.asset, q.to, q.amount);
    }

    // ------------------------------------------------------------------
    // Owner path: tightening (immediate through the owner guard)
    // ------------------------------------------------------------------

    function lowerCap(address asset, uint128 newCap) external onlySafe {
        Asset storage a = assets[asset];
        if (newCap > a.cap) revert NotTightening();
        a.cap = newCap;
        emit AssetConfigured(asset, a.cap, a.threshold, a.window, a.maxPayouts);
    }

    function lowerThreshold(address asset, uint128 newThreshold) external onlySafe {
        Asset storage a = assets[asset];
        if (newThreshold > a.threshold) revert NotTightening();
        a.threshold = newThreshold;
        emit AssetConfigured(asset, a.cap, a.threshold, a.window, a.maxPayouts);
    }

    function lowerMaxPayouts(address asset, uint32 newMax) external onlySafe {
        Asset storage a = assets[asset];
        if (newMax > a.maxPayouts) revert NotTightening();
        a.maxPayouts = newMax;
        emit AssetConfigured(asset, a.cap, a.threshold, a.window, a.maxPayouts);
    }

    function raisePayoutDelay(uint64 newDelay) external onlySafe {
        if (newDelay < payoutDelay) revert NotTightening();
        payoutDelay = newDelay;
        emit PayoutDelaySet(newDelay);
    }

    function removeDelayExemption(address to) external onlySafe {
        delayExempt[to] = false;
        emit DelayExemptionSet(to, false);
    }

    function disableAsset(address asset) external onlySafe {
        assets[asset].enabled = false;
        emit AssetDisabled(asset);
    }

    /// @notice Revoke the hot signer. Pending requests from it can no longer execute.
    function revokeOperator() external onlySafe {
        operator = address(0);
        operatorEpoch += 1;
        emit OperatorSet(address(0), operatorEpoch);
    }

    function cancelQueued(uint256 id) external onlySafe {
        Queued storage q = queue[id];
        if (q.readyAt == 0 || q.done) revert UnknownOrDone();
        q.done = true;
        emit PayoutCancelled(id);
    }

    // ------------------------------------------------------------------
    // Owner path: loosening (timelocked through the owner guard)
    // ------------------------------------------------------------------

    /// @notice Enable or reconfigure an asset. The window is fixed once set; the payout history is never reset.
    function configureAsset(address asset, uint128 cap, uint128 threshold, uint32 window, uint32 maxPayouts)
        external
        onlySafe
    {
        if (cap == 0 || window == 0 || maxPayouts == 0 || threshold > cap) revert BadConfig();
        if (cap > type(uint192).max) revert BadConfig();
        Asset storage a = assets[asset];
        if (a.window != 0 && a.window != window) revert WindowFixed();
        a.enabled = true;
        a.window = window;
        a.maxPayouts = maxPayouts;
        a.cap = cap;
        a.threshold = threshold;
        emit AssetConfigured(asset, cap, threshold, window, maxPayouts);
    }

    function setOperator(address newOperator) external onlySafe {
        operator = newOperator;
        operatorEpoch += 1;
        emit OperatorSet(newOperator, operatorEpoch);
    }

    function addDelayExemption(address to) external onlySafe {
        if (to == address(0) || to == address(safe)) revert BadRecipient();
        delayExempt[to] = true;
        emit DelayExemptionSet(to, true);
    }

    function setPayoutDelay(uint64 newDelay) external onlySafe {
        payoutDelay = newDelay;
        emit PayoutDelaySet(newDelay);
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @notice Gross outflow and payout count inside the current window (t - window, t].
    function usage(address asset) public view returns (uint256 spent, uint256 count) {
        Ledger storage L = ledgers[asset];
        uint256 cutoff = _cutoff(assets[asset].window);
        uint256 n = L.entries.length;
        for (uint256 i = L.head; i < n; ++i) {
            Entry storage e = L.entries[i];
            if (e.time > cutoff) {
                spent += e.amount;
                ++count;
            }
        }
    }

    function remaining(address asset) external view returns (uint256) {
        (uint256 spent,) = usage(asset);
        uint256 cap = assets[asset].cap;
        return spent >= cap ? 0 : cap - spent;
    }

    function historyLength(address asset) external view returns (uint256 total, uint256 head) {
        return (ledgers[asset].entries.length, ledgers[asset].head);
    }

    function isAssetEnabled(address asset) external view returns (bool) {
        return assets[asset].enabled;
    }

    // ------------------------------------------------------------------
    // Internal
    // ------------------------------------------------------------------

    function _execute(uint256 id, address asset, address to, uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();
        if (to == address(0) || to == address(safe)) revert BadRecipient();
        WatchtowerRegistry.Status s = registry.status();
        if (s != WatchtowerRegistry.Status.Available) revert NotOperational(s);

        _charge(asset, amount);

        bool ok;
        bytes memory ret;
        if (asset == NATIVE) {
            (ok, ret) = safe.execTransactionFromModuleReturnData(to, amount, "", Enum.Operation.Call);
        } else {
            (ok, ret) = safe.execTransactionFromModuleReturnData(
                asset, 0, abi.encodeWithSelector(0xa9059cbb, to, amount), Enum.Operation.Call
            );
            if (ok && ret.length != 0) ok = ret.length == 32 && abi.decode(ret, (bool));
            if (ok && asset.code.length == 0) ok = false;
        }
        // Reverting here rolls back the budget charge, so failed transfers never consume the cap.
        if (!ok) revert TransferFailed();
        emit PayoutExecuted(id, asset, to, amount);
    }

    /// @dev Prune entries that have left the window, then charge. Live entries never exceed maxPayouts,
    ///      so pruning work per call is bounded.
    function _charge(address asset, uint256 amount) internal {
        Asset storage a = assets[asset];
        Ledger storage L = ledgers[asset];
        uint256 cutoff = _cutoff(a.window);
        uint256 head = L.head;
        uint256 sum = L.windowSum;
        uint256 n = L.entries.length;
        while (head < n && L.entries[head].time <= cutoff) {
            sum -= L.entries[head].amount;
            delete L.entries[head];
            ++head;
        }
        if (n - head >= a.maxPayouts) revert TooManyPayouts();
        if (sum + amount > a.cap) revert CapExceeded();
        L.entries.push(Entry({time: uint64(block.timestamp), amount: uint192(amount)}));
        L.head = head;
        L.windowSum = sum + amount;
    }

    function _cutoff(uint32 window) internal view returns (uint256) {
        return block.timestamp > window ? block.timestamp - window : 0;
    }
}
