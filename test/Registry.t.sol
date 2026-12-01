// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {PayoutModule} from "../src/PayoutModule.sol";
import {WatchtowerRegistry} from "../src/WatchtowerRegistry.sol";

/// @notice Scene 2 (watchtower pause), scene 3 (monitors offline), F6 and F7.
contract RegistryTest is Base {
    function _expectNotOperational(WatchtowerRegistry.Status s) internal {
        vm.expectRevert(abi.encodeWithSelector(PayoutModule.NotOperational.selector, s));
    }

    // ---------------------------------------------------------------- heartbeats

    function test_heartbeatRejectsWrongHash() public {
        tick(24);
        vm.prank(w1);
        vm.expectRevert(WatchtowerRegistry.BadCheckpoint.selector);
        registry.heartbeat(uint64(block.number - 1), keccak256("fork"));
    }

    function test_heartbeatRejectsStaleCheckpoint() public {
        tick(120); // 10 blocks
        uint64 old = uint64(block.number - (MAX_LAG + 1));
        vm.setBlockhash(old, keccak256("old"));
        vm.prank(w1);
        vm.expectRevert(WatchtowerRegistry.BadCheckpoint.selector);
        registry.heartbeat(old, keccak256("old"));
    }

    function test_heartbeatRequiresProgress() public {
        vm.prank(w1);
        vm.expectRevert(WatchtowerRegistry.NoProgress.selector);
        registry.heartbeat(uint64(block.number - 1), blockhash(block.number - 1));
    }

    function test_nonWatcherCannotHeartbeat() public {
        tick(12);
        vm.prank(attacker);
        vm.expectRevert(WatchtowerRegistry.NotWatcher.selector);
        registry.heartbeat(uint64(block.number - 1), blockhash(block.number - 1));
    }

    // ---------------------------------------------------------------- Scene 3: monitors offline

    function test_scene3_oneStaleWatcherTolerated() public {
        tick(HEARTBEAT_LIFETIME + 1);
        beat(w1);
        beat(w2); // w3 offline
        assertEq(registry.freshCount(), 2);
        pay(NATIVE, alice, 1 ether);
    }

    function test_scene3_twoOfflineLocksPayoutsWithoutAnyTransaction() public {
        tick(HEARTBEAT_LIFETIME + 1);
        beat(w1); // w2 and w3 offline
        assertEq(uint8(registry.status()), uint8(WatchtowerRegistry.Status.MonitoringLocked));
        vm.prank(hot);
        _expectNotOperational(WatchtowerRegistry.Status.MonitoringLocked);
        module.payout(NATIVE, alice, 1 ether);

        // Restoring quorum restores payouts.
        beat(w2);
        pay(NATIVE, alice, 1 ether);
    }

    function test_scene3_allOfflineLocks() public {
        tick(HEARTBEAT_LIFETIME + 1);
        assertEq(registry.freshCount(), 0);
        vm.prank(hot);
        _expectNotOperational(WatchtowerRegistry.Status.MonitoringLocked);
        module.payout(NATIVE, alice, 1 ether);
    }

    function test_scene3_recoveryDoesNotClearSeparatePause() public {
        vm.prank(w3);
        registry.pause();
        tick(HEARTBEAT_LIFETIME + 1);
        beat(w1);
        beat(w2);
        // Heartbeats are back, but the explicit pause still holds.
        vm.prank(hot);
        _expectNotOperational(WatchtowerRegistry.Status.TemporarilyPaused);
        module.payout(NATIVE, alice, 1 ether);
    }

    // ---------------------------------------------------------------- Scene 2 / F6: explicit pause

    function test_scene2_anyOneWatcherCanPause() public {
        pay(NATIVE, attacker, 2 ether);
        vm.prank(w2);
        registry.pause();
        vm.prank(hot);
        _expectNotOperational(WatchtowerRegistry.Status.TemporarilyPaused);
        module.payout(NATIVE, attacker, 1 ether);
    }

    function test_pauseExpiresButStillNeedsFreshMonitoring() public {
        vm.prank(w1);
        registry.pause();
        tick(PAUSE); // pause over, but heartbeats now stale
        assertEq(uint8(registry.status()), uint8(WatchtowerRegistry.Status.MonitoringLocked));
        beatAll();
        pay(NATIVE, alice, 1 ether);
    }

    function test_watcherPausesOncePerArmedCycle() public {
        vm.prank(w1);
        registry.pause();
        tickAndBeat(PAUSE);
        vm.prank(w1);
        vm.expectRevert(WatchtowerRegistry.NotArmed.selector);
        registry.pause();

        // Rearm is a timelocked owner action.
        timelocked(address(registry), 0, abi.encodeCall(registry.rearm, (w1)));
        vm.prank(w1);
        registry.pause();
    }

    function test_secondWatcherCannotStackPauses() public {
        vm.prank(w1);
        registry.pause();
        vm.prank(w2);
        vm.expectRevert(WatchtowerRegistry.PauseActive.selector);
        registry.pause();
    }

    function test_threeWatchersBoundTotalInterruption() public {
        // Each watcher has one pause; total unilateral interruption is bounded by 3 * PAUSE.
        address[3] memory ws = [w1, w2, w3];
        for (uint256 i; i < 3; ++i) {
            vm.prank(ws[i]);
            registry.pause();
            tickAndBeat(PAUSE);
        }
        assertEq(uint8(registry.status()), uint8(WatchtowerRegistry.Status.Available));
        for (uint256 i; i < 3; ++i) {
            vm.prank(ws[i]);
            vm.expectRevert(WatchtowerRegistry.NotArmed.selector);
            registry.pause();
        }
    }

    function test_guardianEscalatesToIncident() public {
        vm.prank(w1);
        registry.pause();
        vm.prank(g1);
        registry.escalate();
        tickAndBeat(PAUSE * 2);
        assertEq(uint8(registry.status()), uint8(WatchtowerRegistry.Status.IncidentPaused));
        vm.prank(hot);
        _expectNotOperational(WatchtowerRegistry.Status.IncidentPaused);
        module.payout(NATIVE, alice, 1 ether);
    }

    function test_guardianCannotEscalateWithoutPause() public {
        vm.prank(g1);
        vm.expectRevert(WatchtowerRegistry.NoTemporaryPause.selector);
        registry.escalate();
    }

    function test_incidentRecoveryFlow() public {
        // Incident: pause, escalate, revoke the compromised signer, then a delayed recovery.
        vm.prank(w1);
        registry.pause();
        vm.prank(g1);
        registry.escalate();
        execSafe(address(module), 0, abi.encodeCall(module.revokeOperator, ())); // immediate
        address newHot = makeAddr("newHot");
        timelocked(address(module), 0, abi.encodeCall(module.setOperator, (newHot)));
        timelocked(address(registry), 0, abi.encodeCall(registry.resumeFromIncident, ()));
        vm.prank(newHot);
        module.payout(NATIVE, alice, 1 ether);
        assertEq(alice.balance, 1 ether);
    }

    function test_ownerCanPauseImmediately() public {
        execSafe(address(registry), 0, abi.encodeCall(registry.ownerPause, ()));
        assertEq(uint8(registry.status()), uint8(WatchtowerRegistry.Status.IncidentPaused));
    }
}
