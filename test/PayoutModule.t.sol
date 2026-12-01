// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {PayoutModule} from "../src/PayoutModule.sol";
import {RejectingReceiver} from "./mocks/Mocks.sol";
import {Enum} from "@safe/libraries/Enum.sol";

/// @notice Scene 1 (compromised signer) and F1-F3.
contract PayoutModuleTest is Base {
    // ---------------------------------------------------------------- basics

    function test_routineEthAndTokenPayouts() public {
        pay(NATIVE, alice, 1 ether);
        pay(address(token), alice, 1_000e18);
        assertEq(alice.balance, 1 ether);
        assertEq(token.balanceOf(alice), 1_000e18);
        assertEq(module.remaining(NATIVE), 9 ether);
        assertEq(module.remaining(address(token)), 9_000e18);
    }

    function test_onlyHotSignerCanPay() public {
        vm.prank(attacker);
        vm.expectRevert(PayoutModule.NotOperator.selector);
        module.payout(NATIVE, attacker, 1 ether);
    }

    function test_hotSignerCannotUseSafeDirectly() public {
        // The hot signer is neither an owner nor a module.
        vm.prank(hot);
        vm.expectRevert(bytes("GS104"));
        safe.execTransactionFromModule(hot, 1 ether, "", Enum.Operation.Call);
        assertFalse(safe.isOwner(hot));
    }

    // ---------------------------------------------------------------- Scene 1: rolling cap

    function test_scene1_capStopsDrainWithinWindow() public {
        // 5 x 2 ETH = the 10 ETH cap
        for (uint256 i; i < 5; ++i) {
            pay(NATIVE, attacker, 2 ether);
        }
        vm.prank(hot);
        vm.expectRevert(PayoutModule.CapExceeded.selector);
        module.payout(NATIVE, attacker, 1 wei);
        assertEq(attacker.balance, 10 ether);
    }

    function test_scene1_splitAcrossWindowBoundary() public {
        // Spend the full cap at the end of one "nominal" window...
        tickAndBeat(50);
        for (uint256 i; i < 5; ++i) {
            pay(NATIVE, attacker, 2 ether);
        }
        // ...then try again just after a fixed-window boundary would have reset. Rolling window: still blocked.
        tickAndBeat(11);
        vm.prank(hot);
        vm.expectRevert(PayoutModule.CapExceeded.selector);
        module.payout(NATIVE, attacker, 2 ether);
        // At exactly window seconds after the burst, the old payouts age out of (t - W, t].
        tickAndBeat(49);
        pay(NATIVE, attacker, 2 ether);
        assertEq(attacker.balance, 12 ether);
    }

    function test_scene1_maxPayoutsPerWindow() public {
        for (uint256 i; i < MAX_PAYOUTS; ++i) {
            pay(NATIVE, attacker, 0.1 ether);
        }
        vm.prank(hot);
        vm.expectRevert(PayoutModule.TooManyPayouts.selector);
        module.payout(NATIVE, attacker, 0.1 ether);
    }

    function test_scene1_failedTransferDoesNotConsumeBudget() public {
        RejectingReceiver r = new RejectingReceiver();
        vm.prank(hot);
        vm.expectRevert(PayoutModule.TransferFailed.selector);
        module.payout(NATIVE, address(r), 2 ether);
        assertEq(module.remaining(NATIVE), ETH_CAP);

        token.setReturnFalse(true);
        vm.prank(hot);
        vm.expectRevert(PayoutModule.TransferFailed.selector);
        module.payout(address(token), alice, 1e18);
        assertEq(module.remaining(address(token)), TOKEN_CAP);
    }

    function test_scene1_depositsDoNotResetBudget() public {
        for (uint256 i; i < 5; ++i) {
            pay(NATIVE, attacker, 2 ether);
        }
        vm.deal(address(this), 50 ether);
        (bool ok,) = address(safe).call{value: 50 ether}(""); // cold-wallet refill
        assertTrue(ok);
        assertEq(module.remaining(NATIVE), 0);
        vm.prank(hot);
        vm.expectRevert(PayoutModule.CapExceeded.selector);
        module.payout(NATIVE, attacker, 1 ether);
    }

    function test_scene1_capIsPerAssetAndShared() public {
        // Different recipients share one budget per asset.
        pay(NATIVE, alice, 2 ether);
        pay(NATIVE, attacker, 2 ether);
        pay(NATIVE, makeAddr("bob"), 2 ether);
        assertEq(module.remaining(NATIVE), 4 ether);
        // The token budget is separate.
        assertEq(module.remaining(address(token)), TOKEN_CAP);
    }

    function test_scene1_capLoweredMidWindowKeepsHistory() public {
        pay(NATIVE, attacker, 2 ether);
        pay(NATIVE, attacker, 2 ether);
        execSafe(address(module), 0, abi.encodeCall(module.lowerCap, (NATIVE, 5 ether)));
        vm.prank(hot);
        vm.expectRevert(PayoutModule.CapExceeded.selector);
        module.payout(NATIVE, attacker, 2 ether);
        pay(NATIVE, attacker, 1 ether);
    }

    // ---------------------------------------------------------------- F2: delayed payouts

    function test_largePayoutMustQueue() public {
        vm.prank(hot);
        vm.expectRevert(PayoutModule.NeedsQueue.selector);
        module.payout(NATIVE, alice, 3 ether);
    }

    function test_queuedPayoutLifecycle() public {
        vm.prank(hot);
        uint256 id = module.queuePayout(NATIVE, alice, 5 ether);

        vm.prank(hot);
        vm.expectRevert(PayoutModule.NotReady.selector);
        module.executeQueued(id);

        tickAndBeat(PAYOUT_DELAY);
        vm.prank(hot);
        module.executeQueued(id);
        assertEq(alice.balance, 5 ether);

        vm.prank(hot);
        vm.expectRevert(PayoutModule.UnknownOrDone.selector);
        module.executeQueued(id); // consumed once
    }

    function test_queueAboveCapIneligible() public {
        vm.prank(hot);
        vm.expectRevert(PayoutModule.AboveCap.selector);
        module.queuePayout(NATIVE, alice, ETH_CAP + 1);
    }

    function test_queuedPayoutRechecksCapAtExecution() public {
        vm.prank(hot);
        uint256 id = module.queuePayout(NATIVE, attacker, 6 ether);
        tickAndBeat(PAYOUT_DELAY);
        // 6 spent, 4 left
        for (uint256 i; i < 3; ++i) {
            pay(NATIVE, attacker, 2 ether);
        }
        vm.prank(hot);
        vm.expectRevert(PayoutModule.CapExceeded.selector);
        module.executeQueued(id);
    }

    function test_queuedPayoutRechecksPauseAtExecution() public {
        vm.prank(hot);
        uint256 id = module.queuePayout(NATIVE, attacker, 5 ether);
        tickAndBeat(PAYOUT_DELAY);
        vm.prank(w1);
        registry.pause();
        vm.prank(hot);
        vm.expectRevert(); // NotOperational(TemporarilyPaused)
        module.executeQueued(id);
    }

    function test_revokedOperatorInvalidatesQueue() public {
        vm.prank(hot);
        uint256 id = module.queuePayout(NATIVE, attacker, 5 ether);
        execSafe(address(module), 0, abi.encodeCall(module.revokeOperator, ()));
        tickAndBeat(PAYOUT_DELAY);
        vm.prank(hot);
        vm.expectRevert(PayoutModule.NotOperator.selector);
        module.executeQueued(id);

        // Even a newly approved signer cannot execute the old request.
        address newHot = makeAddr("newHot");
        timelocked(address(module), 0, abi.encodeCall(module.setOperator, (newHot)));
        vm.prank(newHot);
        vm.expectRevert(PayoutModule.StaleOperator.selector);
        module.executeQueued(id);
    }

    function test_ownersCanCancelQueued() public {
        vm.prank(hot);
        uint256 id = module.queuePayout(NATIVE, attacker, 5 ether);
        execSafe(address(module), 0, abi.encodeCall(module.cancelQueued, (id)));
        tickAndBeat(PAYOUT_DELAY);
        vm.prank(hot);
        vm.expectRevert(PayoutModule.UnknownOrDone.selector);
        module.executeQueued(id);
    }

    // ---------------------------------------------------------------- F3: delay exemption

    function test_exemptDestinationSkipsDelayButNotCap() public {
        address exchangeWallet = makeAddr("exchangeWallet");
        timelocked(address(module), 0, abi.encodeCall(module.addDelayExemption, (exchangeWallet)));
        pay(NATIVE, exchangeWallet, 8 ether); // above threshold, no queue
        vm.prank(hot);
        vm.expectRevert(PayoutModule.CapExceeded.selector);
        module.payout(NATIVE, exchangeWallet, 3 ether);
    }

    // ---------------------------------------------------------------- tightening direction checks

    function test_tighteningCallsCannotLoosen() public {
        bytes memory raise = abi.encodeCall(module.lowerCap, (NATIVE, ETH_CAP + 1));
        expectSafeRevert(PayoutModule.NotTightening.selector);
        execSafe(address(module), 0, raise);

        expectSafeRevert(PayoutModule.NotTightening.selector);
        execSafe(address(module), 0, abi.encodeCall(module.raisePayoutDelay, (PAYOUT_DELAY - 1)));
    }

    function test_windowCannotChangeOnceSet() public {
        bytes memory data =
            abi.encodeCall(module.configureAsset, (NATIVE, ETH_CAP, ETH_THRESHOLD, 120, MAX_PAYOUTS));
        scheduleAction(address(module), 0, data);
        tickAndBeat(ADMIN_DELAY);
        expectSafeRevert(PayoutModule.WindowFixed.selector);
        execSafe(address(module), 0, data);
    }
}
