// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title WatchtowerRegistry
/// @notice Tracks watchtower heartbeats, temporary and incident pauses, and guardians for one Safe vault.
/// @dev Payouts are allowed only while `status() == Available`:
///      - Available:          at least `minFresh` fresh watchers and no active pause.
///      - MonitoringLocked:   fewer than `minFresh` fresh watchers (fails closed, no transaction needed).
///      - TemporarilyPaused:  one watcher paused; expires after `pauseDuration` unless a guardian escalates.
///      - IncidentPaused:     a guardian escalated, or the owners paused. Only a timelocked owner action resumes.
///      Every `onlySafe` function is reached through the Safe owner path. `OwnerTxGuard` decides which of them
///      are immediate (tightening) and which need a matured timelock operation (loosening).
contract WatchtowerRegistry {
    enum Status {
        Available,
        MonitoringLocked,
        TemporarilyPaused,
        IncidentPaused
    }

    struct Watcher {
        bool active;
        bool armed; // may submit one temporary pause; cleared on use, restored by a timelocked `rearm`
        uint64 lastHeartbeat; // timestamp of last accepted heartbeat
        uint64 lastBlock; // last checkpoint block number reported
        uint64 lastCounted; // timestamp of the last heartbeat that counted toward pay
    }

    uint256 public constant MAX_WATCHERS = 16;
    uint256 public constant MAX_GUARDIANS = 16;

    address public immutable safe;
    uint64 public immutable epochLength; // billing epoch used by Subscription

    // Policy (changes are timelocked through the owner guard)
    uint64 public heartbeatLifetime; // seconds a heartbeat stays fresh
    uint64 public maxBlockLag; // checkpoint must be within this many blocks of the current block
    uint64 public pauseDuration; // length of a single watcher's temporary pause
    uint8 public minFresh; // fresh watchers required for payouts

    // Pause state
    uint64 public pausedUntil;
    address public pausedBy;
    bool public incidentPaused;

    address[] internal watcherList;
    mapping(address => Watcher) public watchers;
    address[] internal guardianList;
    mapping(address => bool) public isGuardian;

    // Pay accounting: heartbeats counted per epoch, at most one per heartbeatLifetime / 2
    mapping(uint256 => mapping(address => uint256)) public heartbeatCount;
    mapping(uint256 => uint256) public totalHeartbeats;

    event Heartbeat(address indexed watcher, uint64 checkpointBlock, bytes32 checkpointHash, bool counted);
    event TemporaryPause(address indexed watcher, uint64 until);
    event Escalated(address indexed guardian);
    event OwnerPaused();
    event IncidentResolved();
    event WatcherRearmed(address indexed watcher);
    event WatcherAdded(address indexed watcher);
    event WatcherRemoved(address indexed watcher);
    event GuardianAdded(address indexed guardian);
    event GuardianRemoved(address indexed guardian);
    event PolicyUpdated(uint64 heartbeatLifetime, uint64 maxBlockLag, uint64 pauseDuration, uint8 minFresh);

    error NotSafe();
    error NotWatcher();
    error NotGuardian();
    error NotArmed();
    error PauseActive();
    error NoTemporaryPause();
    error BadCheckpoint();
    error NoProgress();
    error BadPolicy();
    error Exists();
    error Missing();
    error TooMany();

    modifier onlySafe() {
        if (msg.sender != safe) revert NotSafe();
        _;
    }

    constructor(
        address safe_,
        address[] memory watchers_,
        address[] memory guardians_,
        uint64 heartbeatLifetime_,
        uint64 maxBlockLag_,
        uint64 pauseDuration_,
        uint8 minFresh_,
        uint64 epochLength_
    ) {
        safe = safe_;
        epochLength = epochLength_;
        for (uint256 i; i < watchers_.length; ++i) {
            _addWatcher(watchers_[i]);
        }
        for (uint256 i; i < guardians_.length; ++i) {
            _addGuardian(guardians_[i]);
        }
        _setPolicy(heartbeatLifetime_, maxBlockLag_, pauseDuration_, minFresh_);
    }

    // ------------------------------------------------------------------
    // Watchtower actions
    // ------------------------------------------------------------------

    /// @notice Report progress. The checkpoint must be a recent canonical block that is newer than the last one.
    function heartbeat(uint64 checkpointBlock, bytes32 checkpointHash) external {
        Watcher storage w = watchers[msg.sender];
        if (!w.active) revert NotWatcher();
        if (checkpointBlock >= block.number || block.number - checkpointBlock > maxBlockLag) {
            revert BadCheckpoint();
        }
        if (checkpointHash == bytes32(0) || blockhash(checkpointBlock) != checkpointHash) {
            revert BadCheckpoint();
        }
        if (checkpointBlock <= w.lastBlock) revert NoProgress();

        w.lastBlock = checkpointBlock;
        w.lastHeartbeat = uint64(block.timestamp);

        bool counted = block.timestamp >= uint256(w.lastCounted) + heartbeatLifetime / 2;
        if (counted) {
            w.lastCounted = uint64(block.timestamp);
            uint256 e = currentEpoch();
            heartbeatCount[e][msg.sender] += 1;
            totalHeartbeats[e] += 1;
        }
        emit Heartbeat(msg.sender, checkpointBlock, checkpointHash, counted);
    }

    /// @notice Any armed watcher may start one bounded temporary pause while no explicit pause is active.
    function pause() external {
        Watcher storage w = watchers[msg.sender];
        if (!w.active) revert NotWatcher();
        if (!w.armed) revert NotArmed();
        if (incidentPaused || block.timestamp < pausedUntil) revert PauseActive();
        w.armed = false;
        pausedBy = msg.sender;
        pausedUntil = uint64(block.timestamp) + pauseDuration;
        emit TemporaryPause(msg.sender, pausedUntil);
    }

    // ------------------------------------------------------------------
    // Guardian actions
    // ------------------------------------------------------------------

    /// @notice Turn an active temporary pause into an incident pause that only delayed owner recovery clears.
    function escalate() external {
        if (!isGuardian[msg.sender]) revert NotGuardian();
        if (block.timestamp >= pausedUntil) revert NoTemporaryPause();
        incidentPaused = true;
        emit Escalated(msg.sender);
    }

    // ------------------------------------------------------------------
    // Owner actions (through the Safe; the owner guard classifies them)
    // ------------------------------------------------------------------

    /// @notice Tightening: owners can freeze payouts at any time.
    function ownerPause() external onlySafe {
        incidentPaused = true;
        emit OwnerPaused();
    }

    /// @notice Loosening (timelocked): clear an incident or temporary pause. Fresh monitoring is still required.
    function resumeFromIncident() external onlySafe {
        incidentPaused = false;
        pausedUntil = 0;
        pausedBy = address(0);
        emit IncidentResolved();
    }

    /// @notice Loosening (timelocked): restore a watcher's single pause.
    function rearm(address watcher) external onlySafe {
        Watcher storage w = watchers[watcher];
        if (!w.active) revert Missing();
        w.armed = true;
        emit WatcherRearmed(watcher);
    }

    function addWatcher(address watcher) external onlySafe {
        _addWatcher(watcher);
    }

    function removeWatcher(address watcher) external onlySafe {
        if (!watchers[watcher].active) revert Missing();
        if (watcherList.length - 1 < minFresh) revert BadPolicy();
        delete watchers[watcher];
        _removeFrom(watcherList, watcher);
        emit WatcherRemoved(watcher);
    }

    function addGuardian(address guardian) external onlySafe {
        _addGuardian(guardian);
    }

    function removeGuardian(address guardian) external onlySafe {
        if (!isGuardian[guardian]) revert Missing();
        isGuardian[guardian] = false;
        _removeFrom(guardianList, guardian);
        emit GuardianRemoved(guardian);
    }

    function setPolicy(uint64 heartbeatLifetime_, uint64 maxBlockLag_, uint64 pauseDuration_, uint8 minFresh_)
        external
        onlySafe
    {
        _setPolicy(heartbeatLifetime_, maxBlockLag_, pauseDuration_, minFresh_);
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function status() public view returns (Status) {
        if (incidentPaused) return Status.IncidentPaused;
        if (block.timestamp < pausedUntil) return Status.TemporarilyPaused;
        if (freshCount() < minFresh) return Status.MonitoringLocked;
        return Status.Available;
    }

    function isOperational() external view returns (bool) {
        return status() == Status.Available;
    }

    function isFresh(address watcher) public view returns (bool) {
        Watcher storage w = watchers[watcher];
        return
            w.active && w.lastHeartbeat != 0
                && block.timestamp <= uint256(w.lastHeartbeat) + heartbeatLifetime;
    }

    function freshCount() public view returns (uint256 n) {
        for (uint256 i; i < watcherList.length; ++i) {
            if (isFresh(watcherList[i])) ++n;
        }
    }

    function currentEpoch() public view returns (uint256) {
        return block.timestamp / epochLength;
    }

    function getWatchers() external view returns (address[] memory) {
        return watcherList;
    }

    function getGuardians() external view returns (address[] memory) {
        return guardianList;
    }

    function guardianCount() external view returns (uint256) {
        return guardianList.length;
    }

    // ------------------------------------------------------------------
    // Internal
    // ------------------------------------------------------------------

    function _addWatcher(address watcher) internal {
        if (watcher == address(0)) revert BadPolicy();
        if (watchers[watcher].active) revert Exists();
        if (watcherList.length >= MAX_WATCHERS) revert TooMany();
        watchers[watcher] =
            Watcher({active: true, armed: true, lastHeartbeat: 0, lastBlock: 0, lastCounted: 0});
        watcherList.push(watcher);
        emit WatcherAdded(watcher);
    }

    function _addGuardian(address guardian) internal {
        if (guardian == address(0)) revert BadPolicy();
        if (isGuardian[guardian]) revert Exists();
        if (guardianList.length >= MAX_GUARDIANS) revert TooMany();
        isGuardian[guardian] = true;
        guardianList.push(guardian);
        emit GuardianAdded(guardian);
    }

    function _setPolicy(uint64 lifetime, uint64 lag, uint64 pauseLen, uint8 minFresh_) internal {
        if (lifetime == 0 || lag == 0 || lag > 256 || pauseLen == 0) revert BadPolicy();
        if (minFresh_ == 0 || minFresh_ > watcherList.length) revert BadPolicy();
        heartbeatLifetime = lifetime;
        maxBlockLag = lag;
        pauseDuration = pauseLen;
        minFresh = minFresh_;
        emit PolicyUpdated(lifetime, lag, pauseLen, minFresh_);
    }

    function _removeFrom(address[] storage list, address a) internal {
        uint256 n = list.length;
        for (uint256 i; i < n; ++i) {
            if (list[i] == a) {
                list[i] = list[n - 1];
                list.pop();
                return;
            }
        }
    }
}
