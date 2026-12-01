// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {Subscription} from "../src/Subscription.sol";

/// @notice On-chain value flow: exchange pays, platform / guardians / operators are credited, everyone pulls.
contract SubscriptionTest is Base {
    Subscription sub;
    address exchange = makeAddr("exchangeTreasury");
    uint256 constant PRICE = 1 ether; // per vault per epoch (1 day)

    function setUp() public override {
        super.setUp();
        sub = new Subscription(platform, PRICE, 2_000, 2_000); // 20% platform, 20% guardians, 60% operators
        vm.prank(platform);
        sub.setRegistryAllowed(address(registry), true);
        vm.deal(exchange, 100 ether);
    }

    function _payEpochs(uint256 n) internal {
        vm.prank(exchange);
        sub.pay{value: PRICE * n}(registry, n);
    }

    function test_paymentSplit() public {
        _payEpochs(2);
        assertEq(sub.balance(platform), 0.4 ether);
        assertEq(sub.balance(g1), 0.2 ether);
        assertEq(sub.balance(g2), 0.2 ether);
        uint256 e = registry.currentEpoch();
        assertEq(sub.operatorPool(address(registry), e), 0.6 ether);
        assertEq(sub.operatorPool(address(registry), e + 1), 0.6 ether);
        assertTrue(sub.isPaid(registry));
        assertEq(address(sub).balance, 2 ether);
    }

    function test_wrongAmountRejected() public {
        vm.prank(exchange);
        vm.expectRevert(Subscription.BadPayment.selector);
        sub.pay{value: 1.5 ether}(registry, 1);
    }

    function test_operatorsPaidByCountedHeartbeats() public {
        uint256 e = registry.currentEpoch();
        _payEpochs(1);
        // w1 and w2 keep reporting through the epoch; w3 reports once (setUp) and goes offline.
        for (uint256 i; i < 9; ++i) {
            tick(HEARTBEAT_LIFETIME / 2);
            beat(w1);
            beat(w2);
        }
        uint256 c1 = registry.heartbeatCount(e, w1);
        uint256 c3 = registry.heartbeatCount(e, w3);
        assertEq(c1, 10);
        assertEq(c3, 1);

        vm.prank(w1);
        vm.expectRevert(Subscription.EpochOpen.selector);
        sub.claimOperator(registry, e);

        vm.warp((e + 1) * EPOCH);
        vm.prank(w1);
        sub.claimOperator(registry, e);
        vm.prank(w3);
        sub.claimOperator(registry, e);
        uint256 total = registry.totalHeartbeats(e); // 21
        assertEq(sub.balance(w1), (0.6 ether * 10) / total);
        assertEq(sub.balance(w3), (0.6 ether * 1) / total);
        assertGt(sub.balance(w1), sub.balance(w3) * 9);

        vm.prank(w1);
        vm.expectRevert(Subscription.AlreadyClaimed.selector);
        sub.claimOperator(registry, e);
    }

    function test_heartbeatSpamDoesNotInflatePay() public {
        uint256 e = registry.currentEpoch();
        // Many heartbeats in quick succession count at most once per lifetime / 2.
        for (uint256 i; i < 10; ++i) {
            tick(12);
            beat(w1);
        }
        assertLe(registry.heartbeatCount(e, w1), 1 + (10 * 12) / (HEARTBEAT_LIFETIME / 2));
    }

    function test_unearnedPoolRefundedToPayer() public {
        vm.warp(block.timestamp + EPOCH);
        uint256 e = registry.currentEpoch();
        _payEpochs(1);
        // Nobody reports this epoch.
        vm.warp((e + 1) * EPOCH);
        sub.refundUnearned(registry, e);
        assertEq(sub.balance(exchange), 0.6 ether);
        vm.expectRevert(Subscription.AlreadyClaimed.selector);
        sub.refundUnearned(registry, e);
    }

    function test_refundBlockedIfAnyoneReported() public {
        uint256 e = registry.currentEpoch(); // setUp heartbeats counted in this epoch
        _payEpochs(1);
        vm.warp((e + 1) * EPOCH);
        vm.expectRevert(Subscription.HadReporters.selector);
        sub.refundUnearned(registry, e);
    }

    function test_withdrawPullsEth() public {
        _payEpochs(1);
        uint256 before = g1.balance;
        vm.prank(g1);
        sub.withdraw();
        assertEq(g1.balance - before, 0.1 ether);
        assertEq(sub.balance(g1), 0);
    }

    function test_prepaymentExtendsFromPaidThrough() public {
        _payEpochs(3);
        uint256 e = registry.currentEpoch();
        _payEpochs(2);
        (uint256 paidThrough,) = sub.vaults(address(registry));
        assertEq(paidThrough, e + 5);
    }

    function test_onlyPlatformEnrollsKnownRegistries() public {
        vm.expectRevert(Subscription.NotPlatform.selector);
        sub.setRegistryAllowed(address(registry), false);
        vm.prank(platform);
        vm.expectRevert(Subscription.BadRegistry.selector);
        sub.setRegistryAllowed(alice, true);
        vm.prank(platform);
        sub.setRegistryAllowed(address(registry), false);
        vm.prank(exchange);
        vm.expectRevert(Subscription.RegistryNotAllowed.selector);
        sub.pay{value: PRICE}(registry, 1);
    }

    function test_revocationPreservesFundedSettlement() public {
        uint256 e = registry.currentEpoch();
        _payEpochs(1);
        vm.prank(platform);
        sub.setRegistryAllowed(address(registry), false);
        assertTrue(sub.isPaid(registry));
        vm.warp((e + 1) * EPOCH);
        vm.prank(w1);
        sub.claimOperator(registry, e);
        assertEq(sub.balance(w1), 0.2 ether);
    }

    function test_unfundedEpochCannotBeSettled() public {
        vm.expectRevert(Subscription.NotFunded.selector);
        sub.refundUnearned(registry, 0);
        vm.prank(w1);
        vm.expectRevert(Subscription.NotFunded.selector);
        sub.claimOperator(registry, 0);
    }

    function test_claimsCannotConsumeAnotherEpochReserve() public {
        uint256 e = registry.currentEpoch();
        _payEpochs(2);
        vm.warp((e + 1) * EPOCH);
        vm.mockCall(address(registry), abi.encodeCall(registry.totalHeartbeats, (e)), abi.encode(1));
        vm.mockCall(address(registry), abi.encodeCall(registry.heartbeatCount, (e, w1)), abi.encode(1));
        vm.mockCall(address(registry), abi.encodeCall(registry.heartbeatCount, (e, w2)), abi.encode(1));
        vm.prank(w1);
        sub.claimOperator(registry, e);
        vm.prank(w2);
        vm.expectRevert(Subscription.BadAccounting.selector);
        sub.claimOperator(registry, e);
        assertEq(sub.remainingOperatorPool(address(registry), e), 0);
        assertEq(sub.remainingOperatorPool(address(registry), e + 1), 0.6 ether);
        // A changed dependency response cannot refund a pool already claimed.
        vm.mockCall(address(registry), abi.encodeCall(registry.totalHeartbeats, (e)), abi.encode(0));
        vm.expectRevert(Subscription.BadAccounting.selector);
        sub.refundUnearned(registry, e);
    }

    function test_refundPreventsSubsequentClaims() public {
        vm.warp(block.timestamp + EPOCH);
        uint256 e = registry.currentEpoch();
        _payEpochs(1);
        vm.warp((e + 1) * EPOCH);
        sub.refundUnearned(registry, e);
        vm.mockCall(address(registry), abi.encodeCall(registry.totalHeartbeats, (e)), abi.encode(1));
        vm.mockCall(address(registry), abi.encodeCall(registry.heartbeatCount, (e, w1)), abi.encode(1));
        vm.prank(w1);
        vm.expectRevert(Subscription.AlreadyClaimed.selector);
        sub.claimOperator(registry, e);
        assertEq(sub.remainingOperatorPool(address(registry), e), 0);
    }

    function test_constructorRejectsInvalidBillingConfiguration() public {
        vm.expectRevert(Subscription.BadConfig.selector);
        new Subscription(address(0), PRICE, 2_000, 2_000);
        vm.expectRevert(Subscription.BadConfig.selector);
        new Subscription(platform, 0, 2_000, 2_000);
        vm.expectRevert(Subscription.BadSplit.selector);
        new Subscription(platform, PRICE, type(uint16).max, type(uint16).max);
    }
}
