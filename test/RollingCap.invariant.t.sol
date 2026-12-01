// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./Base.t.sol";
import {console} from "forge-std/console.sol";

/// @notice Loss invariant (N1): for every successful payout at time t, successful gross payouts in (t - W, t]
///         total at most the cap, and there are at most maxPayouts of them.
contract RollingCapInvariant is Base {
    Handler handler;

    function setUp() public override {
        super.setUp();
        handler = new Handler(this);
        targetContract(address(handler));
        bytes4[] memory sels = new bytes4[](5);
        sels[4] = Handler.burst.selector;
        sels[0] = Handler.payNow.selector;
        sels[1] = Handler.queue.selector;
        sels[2] = Handler.execute.selector;
        sels[3] = Handler.wait.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sels}));
    }

    // Exposed for the handler (Base helpers are internal).
    function h_pay(address to, uint256 amount) external returns (bool ok) {
        vm.prank(hot);
        try module.payout(NATIVE, to, amount) {
            ok = true;
        } catch {}
    }

    function h_queue(address to, uint256 amount) external returns (uint256 id) {
        vm.prank(hot);
        try module.queuePayout(NATIVE, to, amount) returns (uint256 i) {
            id = i;
        } catch {}
    }

    function h_execute(uint256 id) external returns (bool ok, uint256 amount) {
        (,,,,, uint128 a) = module.queue(id);
        vm.prank(hot);
        try module.executeQueued(id) {
            ok = true;
            amount = a;
        } catch {}
    }

    function h_wait(uint256 dt) external {
        tickAndBeat(dt);
    }

    function invariant_rollingCapNeverExceeded() public view {
        uint256 n = handler.count();
        for (uint256 i; i < n; ++i) {
            (uint256 ti,) = handler.paid(i);
            uint256 sum;
            uint256 cnt;
            for (uint256 j; j < n; ++j) {
                (uint256 tj, uint256 aj) = handler.paid(j);
                if (tj + WINDOW > ti && tj <= ti) {
                    sum += aj;
                    ++cnt;
                }
            }
            assertLe(sum, ETH_CAP, "cap exceeded in a rolling window");
            assertLe(cnt, MAX_PAYOUTS, "too many payouts in a rolling window");
        }
    }

    /// @dev Non-vacuity check: shows the fuzzer actually reaches the cap, not just small payouts.
    function afterInvariant() external view {
        uint256 n = handler.count();
        uint256 maxSum;
        for (uint256 i; i < n; ++i) {
            (uint256 ti,) = handler.paid(i);
            uint256 sum;
            for (uint256 j; j < n; ++j) {
                (uint256 tj, uint256 aj) = handler.paid(j);
                if (tj + WINDOW > ti && tj <= ti) sum += aj;
            }
            if (sum > maxSum) maxSum = sum;
        }
        console.log("successful payouts:", n);
        console.log("max window sum (wei):", maxSum);
    }

    function invariant_moduleAccountingMatchesLog() public view {
        // The module's own view of the current window agrees with the independent log.
        (uint256 spent,) = module.usage(NATIVE);
        uint256 n = handler.count();
        uint256 sum;
        for (uint256 j; j < n; ++j) {
            (uint256 tj, uint256 aj) = handler.paid(j);
            if (tj + WINDOW > block.timestamp) sum += aj;
        }
        assertEq(spent, sum);
    }
}

contract Handler {
    struct Paid {
        uint256 time;
        uint256 amount;
    }

    RollingCapInvariant immutable t;
    Paid[] public paid;
    uint256[] internal ids;

    constructor(RollingCapInvariant t_) {
        t = t_;
    }

    function count() external view returns (uint256) {
        return paid.length;
    }

    function payNow(uint256 amount, uint8 who) external {
        amount = 1 + (amount % 2.5 ether); // straddles the 2 ETH threshold
        address to = address(uint160(0x1000 + (who % 4)));
        if (t.h_pay(to, amount)) paid.push(Paid(block.timestamp, amount));
    }

    function queue(uint256 amount, uint8 who) external {
        amount = 4 ether + (amount % 6 ether);
        address to = address(uint160(0x1000 + (who % 4)));
        uint256 id = t.h_queue(to, amount);
        if (id != 0) ids.push(id);
    }

    function execute(uint256 idx) external {
        if (ids.length == 0) return;
        uint256 id = ids[idx % ids.length];
        (bool ok, uint256 amount) = t.h_execute(id);
        if (ok) paid.push(Paid(block.timestamp, amount));
    }

    /// @dev Attacker burst: several threshold-sized payouts back to back, plus a top-up for the remainder.
    function burst(uint8 n, uint256 topUp) external {
        n = 1 + (n % 7);
        for (uint256 i; i < n; ++i) {
            if (t.h_pay(address(0xBAD), 2 ether)) paid.push(Paid(block.timestamp, 2 ether));
        }
        uint256 extra = 1 + (topUp % 2 ether);
        if (t.h_pay(address(0xBAD), extra)) paid.push(Paid(block.timestamp, extra));
    }

    function wait(uint256 dt) external {
        t.h_wait(1 + (dt % 40));
    }
}
