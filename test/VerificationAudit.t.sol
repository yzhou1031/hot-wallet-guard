// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {Subscription} from "../src/Subscription.sol";

/// @notice Local-only verification of subscription accounting edge cases.
contract VerificationAudit is Base {
    function test_originalPayerRetainsEarlierEpochRefund() public {
        Subscription sub = new Subscription(platform, 1 ether, 2000, 2000);
        vm.prank(platform);
        sub.setRegistryAllowed(address(registry), true);
        address firstPayer = makeAddr("firstPayer");
        address laterPayer = makeAddr("laterPayer");
        vm.deal(firstPayer, 10 ether);
        vm.deal(laterPayer, 1 ether);
        vm.warp(block.timestamp + EPOCH);
        uint256 epoch = registry.currentEpoch();
        vm.prank(firstPayer);
        sub.pay{value: 10 ether}(registry, 10);
        vm.prank(laterPayer);
        sub.pay{value: 1 ether}(registry, 1);
        vm.warp((epoch + 1) * EPOCH);
        sub.refundUnearned(registry, epoch);
        assertEq(sub.balance(firstPayer), 0.6 ether, "refund belongs to the epoch's original payer");
        assertEq(sub.balance(laterPayer), 0, "later payment cannot redirect an earlier refund");
    }

    function test_registryClaimsCannotExceedFundedPool() public {
        Subscription sub = new Subscription(platform, 1 ether, 2000, 2000);
        vm.prank(platform);
        sub.setRegistryAllowed(address(registry), true);
        vm.deal(address(this), 5 ether);
        sub.pay{value: 5 ether}(registry, 5);
        uint256 epoch = registry.currentEpoch();
        vm.warp((epoch + 1) * EPOCH);
        // Deliberately inconsistent dependency responses isolate missing accounting bounds.
        vm.mockCall(address(registry), abi.encodeCall(registry.heartbeatCount, (epoch, w1)), abi.encode(10));
        vm.mockCall(address(registry), abi.encodeCall(registry.totalHeartbeats, (epoch)), abi.encode(1));
        vm.prank(w1);
        vm.expectRevert();
        sub.claimOperator(registry, epoch);
        assertEq(sub.operatorPool(address(registry), epoch), 0.6 ether);
        assertEq(sub.balance(w1), 0, "invalid registry accounting must not create credit");
    }
}
