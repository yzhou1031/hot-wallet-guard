// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {WatchtowerRegistry} from "./WatchtowerRegistry.sol";

/// @title ActionTimelock
/// @notice Exact-action timelock for protected Safe owner transactions (F4).
///         1. The cold owner quorum schedules the exact (to, value, data, operation) through the Safe.
///         2. Guardians may veto it while the review window is open.
///         3. Once it matures, the owners submit that exact transaction. `OwnerTxGuard` consumes the approval
///            in the same transaction, so each approval executes at most once.
contract ActionTimelock {
    address public immutable safe;
    WatchtowerRegistry public immutable registry;
    uint64 public immutable minDelay;
    address public immutable deployer;

    address public guard; // set once, by the deployer
    uint64 public delay;

    mapping(bytes32 => uint64) public readyAt;

    event Scheduled(
        bytes32 indexed id, address to, uint256 value, bytes data, uint8 operation, uint64 readyAt
    );
    event Cancelled(bytes32 indexed id);
    event Vetoed(bytes32 indexed id, address indexed guardian);
    event Consumed(bytes32 indexed id);
    event DelaySet(uint64 delay);
    event GuardSet(address guard);

    error NotSafe();
    error NotGuard();
    error NotGuardian();
    error NotDeployer();
    error AlreadyScheduled();
    error NotScheduled();
    error NotMature();
    error ReviewClosed();
    error BadDelay();
    error GuardAlreadySet();

    modifier onlySafe() {
        if (msg.sender != safe) revert NotSafe();
        _;
    }

    constructor(address safe_, address registry_, uint64 delay_, uint64 minDelay_) {
        if (delay_ < minDelay_) revert BadDelay();
        safe = safe_;
        registry = WatchtowerRegistry(registry_);
        delay = delay_;
        minDelay = minDelay_;
        deployer = msg.sender;
        emit DelaySet(delay_);
    }

    function initGuard(address guard_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (guard != address(0)) revert GuardAlreadySet();
        guard = guard_;
        emit GuardSet(guard_);
    }

    function opId(address to, uint256 value, bytes memory data, uint8 operation)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(to, value, keccak256(data), operation));
    }

    /// @notice Owners propose an exact protected action. Not timelocked itself.
    function schedule(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        onlySafe
        returns (bytes32 id)
    {
        id = opId(to, value, data, operation);
        if (readyAt[id] != 0) revert AlreadyScheduled();
        uint64 t = uint64(block.timestamp) + delay;
        readyAt[id] = t;
        emit Scheduled(id, to, value, data, operation, t);
    }

    /// @notice Owners withdraw a proposal. Tightening, so immediate.
    function cancel(bytes32 id) external onlySafe {
        if (readyAt[id] == 0) revert NotScheduled();
        delete readyAt[id];
        emit Cancelled(id);
    }

    /// @notice Any guardian can veto a proposal while its review window is open.
    function veto(bytes32 id) external {
        if (!registry.isGuardian(msg.sender)) revert NotGuardian();
        uint64 t = readyAt[id];
        if (t == 0) revert NotScheduled();
        if (block.timestamp >= t) revert ReviewClosed();
        delete readyAt[id];
        emit Vetoed(id, msg.sender);
    }

    /// @notice Called by the owner guard while it checks the matching Safe transaction.
    function consume(bytes32 id) external {
        if (msg.sender != guard) revert NotGuard();
        uint64 t = readyAt[id];
        if (t == 0) revert NotScheduled();
        if (block.timestamp < t) revert NotMature();
        delete readyAt[id];
        emit Consumed(id);
    }

    /// @notice Protected (timelocked) change of the delay itself.
    function setDelay(uint64 newDelay) external onlySafe {
        if (newDelay < minDelay) revert BadDelay();
        delay = newDelay;
        emit DelaySet(newDelay);
    }

    function isReady(bytes32 id) external view returns (bool) {
        uint64 t = readyAt[id];
        return t != 0 && block.timestamp >= t;
    }
}
