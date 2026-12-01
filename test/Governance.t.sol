// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {Enum} from "@safe/libraries/Enum.sol";
import {PayoutModule} from "../src/PayoutModule.sol";
import {ActionTimelock} from "../src/ActionTimelock.sol";
import {OwnerTxGuard} from "../src/OwnerTxGuard.sol";
import {PayoutModuleGuard} from "../src/PayoutModuleGuard.sol";

/// @notice Scene 4 (rule removal), F4 and F5.
contract GovernanceTest is Base {
    // ---------------------------------------------------------------- hot-key bypass attempts

    function test_scene4_hotKeyCannotCallSafeConfig() public {
        vm.startPrank(hot);
        vm.expectRevert(bytes("GS031")); // authorized: only the Safe itself
        safe.setGuard(address(0));
        vm.expectRevert(bytes("GS031"));
        safe.enableModule(hot);
        vm.expectRevert(bytes("GS104")); // not a module
        safe.execTransactionFromModule(hot, 1 ether, "", Enum.Operation.Call);
        vm.stopPrank();
    }

    function test_scene4_hotKeyCannotCallModuleAdmin() public {
        vm.startPrank(hot);
        vm.expectRevert(PayoutModule.NotSafe.selector);
        module.configureAsset(NATIVE, type(uint128).max, type(uint128).max, uint32(WINDOW), 1000);
        vm.expectRevert(PayoutModule.NotSafe.selector);
        module.addDelayExemption(hot);
        vm.stopPrank();
    }

    function test_scene4_singleOwnerCannotAct() public {
        bytes memory data = abi.encodeCall(safe.setGuard, (address(0)));
        bytes memory oneSig = signSafeTx(address(safe), 0, data, 1);
        vm.expectRevert(); // GS020/GS026: not enough signatures
        safe.execTransaction(
            address(safe), 0, data, Enum.Operation.Call, 0, 0, 0, address(0), payable(address(0)), oneSig
        );
    }

    // ---------------------------------------------------------------- owner quorum without timelock

    function test_scene4_quorumCannotRemoveGuardDirectly() public {
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(address(safe), 0, abi.encodeCall(safe.setGuard, (address(0))));
    }

    function test_scene4_quorumCannotRemoveModuleGuardDirectly() public {
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(address(safe), 0, abi.encodeCall(safe.setModuleGuard, (address(0))));
    }

    function test_scene4_quorumCannotAddOwnerOrModuleDirectly() public {
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(address(safe), 0, abi.encodeCall(safe.addOwnerWithThreshold, (attacker, 1)));
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(address(safe), 0, abi.encodeCall(safe.enableModule, (attacker)));
    }

    function test_scene4_quorumCannotPayArbitrarily() public {
        expectSafeRevert(abi.encodeWithSelector(OwnerTxGuard.ActionNotAllowed.selector, attacker, bytes4(0)));
        execSafe(attacker, 1 ether, "");
        bytes memory t = abi.encodeCall(token.transfer, (attacker, 1e18));
        expectSafeRevert(
            abi.encodeWithSelector(
                OwnerTxGuard.ActionNotAllowed.selector, address(token), token.transfer.selector
            )
        );
        execSafe(address(token), 0, t);
        bytes memory a = abi.encodeCall(token.approve, (attacker, type(uint256).max));
        expectSafeRevert(
            abi.encodeWithSelector(
                OwnerTxGuard.ActionNotAllowed.selector, address(token), token.approve.selector
            )
        );
        execSafe(address(token), 0, a);
    }

    function test_scene4_arbitraryPayoutRejectedEvenIfScheduled() public {
        // Scheduling never makes an unclassified action executable.
        scheduleAction(attacker, 1 ether, "");
        tickAndBeat(ADMIN_DELAY);
        expectSafeRevert(abi.encodeWithSelector(OwnerTxGuard.ActionNotAllowed.selector, attacker, bytes4(0)));
        execSafe(attacker, 1 ether, "");
    }

    function test_scene4_delegatecallBlocked() public {
        bytes memory data = "";
        bytes32 h = safe.getTransactionHash(
            address(token),
            0,
            data,
            Enum.Operation.DelegateCall,
            0,
            0,
            0,
            address(0),
            payable(address(0)),
            safe.nonce()
        );
        bytes memory sigs;
        // sign with the two lowest-address owners
        uint256[3] memory keys = ownerKeys;
        for (uint256 i; i < 3; ++i) {
            for (uint256 j = i + 1; j < 3; ++j) {
                if (vm.addr(keys[j]) < vm.addr(keys[i])) (keys[i], keys[j]) = (keys[j], keys[i]);
            }
        }
        for (uint256 i; i < 2; ++i) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(keys[i], h);
            sigs = abi.encodePacked(sigs, r, s, v);
        }
        vm.expectRevert(OwnerTxGuard.DelegateCallBlocked.selector);
        safe.execTransaction(
            address(token),
            0,
            data,
            Enum.Operation.DelegateCall,
            0,
            0,
            0,
            address(0),
            payable(address(0)),
            sigs
        );
    }

    // ---------------------------------------------------------------- exact timelocked change

    function test_scene4_protectedChangeNotEarly() public {
        bytes memory data =
            abi.encodeCall(module.configureAsset, (NATIVE, 100 ether, 50 ether, uint32(WINDOW), 50));
        scheduleAction(address(module), 0, data);
        tickAndBeat(ADMIN_DELAY - 1);
        expectSafeRevert(ActionTimelock.NotMature.selector);
        execSafe(address(module), 0, data);
    }

    function test_scene4_matureChangeSucceedsExactlyOnce() public {
        bytes memory data =
            abi.encodeCall(module.configureAsset, (NATIVE, 100 ether, 50 ether, uint32(WINDOW), 50));
        scheduleAction(address(module), 0, data);
        tickAndBeat(ADMIN_DELAY);
        execSafe(address(module), 0, data);
        (,,, uint128 cap,) = module.assets(NATIVE);
        assertEq(cap, 100 ether);

        // Replay of the same approval fails.
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(address(module), 0, data);
    }

    function test_scene4_approvalBoundToExactAction() public {
        bytes memory approved =
            abi.encodeCall(module.configureAsset, (NATIVE, 20 ether, 2 ether, uint32(WINDOW), 10));
        bytes memory swapped =
            abi.encodeCall(module.configureAsset, (NATIVE, 999 ether, 2 ether, uint32(WINDOW), 10));
        scheduleAction(address(module), 0, approved);
        tickAndBeat(ADMIN_DELAY);
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(address(module), 0, swapped);
    }

    function test_scene4_guardianVetoBlocksChange() public {
        bytes memory data = abi.encodeCall(safe.setGuard, (address(0)));
        bytes32 id = scheduleAction(address(safe), 0, data);
        vm.prank(g2);
        timelock.veto(id);
        tickAndBeat(ADMIN_DELAY);
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(address(safe), 0, data);
        assertTrue(address(uint160(uint256(vm.load(address(safe), _guardSlot())))) == address(ownerGuard));
    }

    function test_vetoOnlyByGuardianDuringReview() public {
        bytes32 id = scheduleAction(address(module), 0, abi.encodeCall(module.setOperator, (attacker)));
        vm.prank(attacker);
        vm.expectRevert(ActionTimelock.NotGuardian.selector);
        timelock.veto(id);
        tickAndBeat(ADMIN_DELAY);
        vm.prank(g1);
        vm.expectRevert(ActionTimelock.ReviewClosed.selector);
        timelock.veto(id);
    }

    function test_onlyGuardCanConsume() public {
        bytes32 id = scheduleAction(address(module), 0, abi.encodeCall(module.setOperator, (attacker)));
        tickAndBeat(ADMIN_DELAY);
        vm.prank(attacker);
        vm.expectRevert(ActionTimelock.NotGuard.selector);
        timelock.consume(id);
    }

    function test_guardReplacementIsTimelocked() public {
        bytes memory data = abi.encodeCall(safe.setGuard, (address(0)));
        timelocked(address(safe), 0, data);
        // With the guard removed, owners are no longer restricted (proves the path works end to end).
        execSafe(alice, 1 ether, "");
        assertEq(alice.balance, 1 ether);
    }

    // ---------------------------------------------------------------- cold sweep

    function test_coldSweepNeedsTimelock() public {
        expectSafeRevert(ActionTimelock.NotScheduled.selector);
        execSafe(cold, 100 ether, "");

        timelocked(cold, 100 ether, "");
        assertEq(cold.balance, 100 ether);

        bytes memory t = abi.encodeCall(token.transfer, (cold, 500_000e18));
        timelocked(address(token), 0, t);
        assertEq(token.balanceOf(cold), 500_000e18);
    }

    function test_coldSweepDoesNotUsePayoutBudget() public {
        timelocked(cold, 100 ether, "");
        assertEq(module.remaining(NATIVE), ETH_CAP);
    }

    function test_refundGasParamsBlocked() public {
        bytes memory data = abi.encodeCall(module.lowerCap, (NATIVE, 1 ether));
        bytes32 h = safe.getTransactionHash(
            address(module),
            0,
            data,
            Enum.Operation.Call,
            0,
            0,
            1,
            address(0),
            payable(attacker),
            safe.nonce()
        );
        uint256[3] memory keys = ownerKeys;
        for (uint256 i; i < 3; ++i) {
            for (uint256 j = i + 1; j < 3; ++j) {
                if (vm.addr(keys[j]) < vm.addr(keys[i])) (keys[i], keys[j]) = (keys[j], keys[i]);
            }
        }
        bytes memory sigs;
        for (uint256 i; i < 2; ++i) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(keys[i], h);
            sigs = abi.encodePacked(sigs, r, s, v);
        }
        vm.expectRevert(OwnerTxGuard.RefundsBlocked.selector);
        safe.execTransaction(
            address(module), 0, data, Enum.Operation.Call, 0, 0, 1, address(0), payable(attacker), sigs
        );
    }

    // ---------------------------------------------------------------- module guard

    function test_moduleGuardRejectsOtherModulesAndShapes() public {
        vm.startPrank(address(safe));
        vm.expectRevert(abi.encodeWithSelector(PayoutModuleGuard.UnknownModule.selector, attacker));
        moduleGuard.checkModuleTransaction(alice, 1 ether, "", Enum.Operation.Call, attacker);

        vm.expectRevert(PayoutModuleGuard.DelegateCallBlocked.selector);
        moduleGuard.checkModuleTransaction(alice, 0, "", Enum.Operation.DelegateCall, address(module));

        bytes memory approve = abi.encodeCall(token.approve, (attacker, 1));
        vm.expectRevert(PayoutModuleGuard.CallShapeNotAllowed.selector);
        moduleGuard.checkModuleTransaction(address(token), 0, approve, Enum.Operation.Call, address(module));

        bytes memory selfCall = abi.encodeCall(safe.setGuard, (address(0)));
        vm.expectRevert(PayoutModuleGuard.CallShapeNotAllowed.selector);
        moduleGuard.checkModuleTransaction(address(safe), 0, selfCall, Enum.Operation.Call, address(module));
        vm.stopPrank();
    }

    function _guardSlot() internal pure returns (bytes32) {
        return 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8;
    }
}
