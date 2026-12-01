// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {Safe} from "@safe/Safe.sol";
import {SafeProxyFactory} from "@safe/proxies/SafeProxyFactory.sol";
import {Enum} from "@safe/libraries/Enum.sol";

import {WatchtowerRegistry} from "../src/WatchtowerRegistry.sol";
import {PayoutModule} from "../src/PayoutModule.sol";
import {ActionTimelock} from "../src/ActionTimelock.sol";
import {OwnerTxGuard} from "../src/OwnerTxGuard.sol";
import {PayoutModuleGuard} from "../src/PayoutModuleGuard.sol";
import {Subscription} from "../src/Subscription.sol";
import {MockERC20} from "./mocks/Mocks.sol";

/// @notice Deploys the full system around a real Safe v1.5.0 proxy, using the demo defaults from the PRD:
///         60 s window, 45 s payout delay, 90 s admin delay, 60 s heartbeat lifetime, 6-block lag,
///         90 s temporary pause, 2-of-3 fresh watchers.
abstract contract Base is Test {
    address constant NATIVE = address(0);

    uint64 constant WINDOW = 60;
    uint64 constant PAYOUT_DELAY = 45;
    uint64 constant ADMIN_DELAY = 90;
    uint64 constant HEARTBEAT_LIFETIME = 60;
    uint64 constant MAX_LAG = 6;
    uint64 constant PAUSE = 90;
    uint8 constant MIN_FRESH = 2;
    uint64 constant EPOCH = 1 days;

    uint128 constant ETH_CAP = 10 ether;
    uint128 constant ETH_THRESHOLD = 2 ether;
    uint128 constant TOKEN_CAP = 10_000e18;
    uint128 constant TOKEN_THRESHOLD = 2_000e18;
    uint32 constant MAX_PAYOUTS = 10;

    uint256[3] ownerKeys = [uint256(0xA11CE), uint256(0xB0B), uint256(0xC0FFEE)];
    address[] owners;

    address hot = makeAddr("hotSigner");
    address w1 = makeAddr("watcher1");
    address w2 = makeAddr("watcher2");
    address w3 = makeAddr("watcher3");
    address g1 = makeAddr("guardian1");
    address g2 = makeAddr("guardian2");
    address cold = makeAddr("coldWallet");
    address platform = makeAddr("platform");
    address alice = makeAddr("aliceCustomer");
    address attacker = makeAddr("attacker");

    Safe safe;
    WatchtowerRegistry registry;
    PayoutModule module;
    ActionTimelock timelock;
    OwnerTxGuard ownerGuard;
    PayoutModuleGuard moduleGuard;
    MockERC20 token;

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        vm.roll(1_000);

        for (uint256 i; i < 3; ++i) {
            owners.push(vm.addr(ownerKeys[i]));
        }

        Safe singleton = new Safe();
        SafeProxyFactory factory = new SafeProxyFactory();
        bytes memory init = abi.encodeCall(
            Safe.setup, (owners, 2, address(0), "", address(0), address(0), 0, payable(address(0)))
        );
        safe = Safe(payable(address(factory.createProxyWithNonce(address(singleton), init, 1))));

        address[] memory ws = new address[](3);
        (ws[0], ws[1], ws[2]) = (w1, w2, w3);
        address[] memory gs = new address[](2);
        (gs[0], gs[1]) = (g1, g2);

        registry = new WatchtowerRegistry(
            address(safe), ws, gs, HEARTBEAT_LIFETIME, MAX_LAG, PAUSE, MIN_FRESH, EPOCH
        );
        module = new PayoutModule(address(safe), address(registry), hot, PAYOUT_DELAY);
        timelock = new ActionTimelock(address(safe), address(registry), ADMIN_DELAY, 60);
        ownerGuard =
            new OwnerTxGuard(address(safe), address(module), address(registry), address(timelock), cold);
        timelock.initGuard(address(ownerGuard));
        moduleGuard = new PayoutModuleGuard(address(safe), address(module));
        token = new MockERC20();

        // Configure before the owner guard goes in (the deploy script does the same, in this order).
        execSafe(address(safe), 0, abi.encodeCall(safe.enableModule, (address(module))));
        execSafe(address(safe), 0, abi.encodeCall(safe.setModuleGuard, (address(moduleGuard))));
        execSafe(
            address(module),
            0,
            abi.encodeCall(
                module.configureAsset, (NATIVE, ETH_CAP, ETH_THRESHOLD, uint32(WINDOW), MAX_PAYOUTS)
            )
        );
        execSafe(
            address(module),
            0,
            abi.encodeCall(
                module.configureAsset,
                (address(token), TOKEN_CAP, TOKEN_THRESHOLD, uint32(WINDOW), MAX_PAYOUTS)
            )
        );
        execSafe(address(safe), 0, abi.encodeCall(safe.setGuard, (address(ownerGuard))));

        vm.deal(address(safe), 1_000 ether);
        token.mint(address(safe), 1_000_000e18);

        beatAll();
    }

    // ------------------------------------------------------------------
    // Chain helpers
    // ------------------------------------------------------------------

    /// @dev Advance time and blocks (12 s per block) and give the previous block a hash for heartbeats.
    function tick(uint256 dt) internal {
        uint256 blocks = dt / 12 == 0 ? 1 : dt / 12;
        vm.warp(block.timestamp + dt);
        vm.roll(block.number + blocks);
        vm.setBlockhash(block.number - 1, keccak256(abi.encode("block", block.number - 1)));
    }

    function beat(address watcher) internal {
        if (blockhash(block.number - 1) == bytes32(0)) {
            vm.setBlockhash(block.number - 1, keccak256(abi.encode("block", block.number - 1)));
        }
        vm.prank(watcher);
        registry.heartbeat(uint64(block.number - 1), blockhash(block.number - 1));
    }

    function beatAll() internal {
        beat(w1);
        beat(w2);
        beat(w3);
    }

    /// @dev Advance and keep all three watchers fresh (each heartbeat needs a newer checkpoint).
    function tickAndBeat(uint256 dt) internal {
        tick(dt);
        beatAll();
    }

    // ------------------------------------------------------------------
    // Safe owner-path helpers
    // ------------------------------------------------------------------

    function signSafeTx(address to, uint256 value, bytes memory data, uint256 nSigners)
        internal
        view
        returns (bytes memory sigs)
    {
        bytes32 h = safe.getTransactionHash(
            to, value, data, Enum.Operation.Call, 0, 0, 0, address(0), payable(address(0)), safe.nonce()
        );
        // Signatures must be sorted by signer address.
        uint256[3] memory keys = ownerKeys;
        for (uint256 i; i < 3; ++i) {
            for (uint256 j = i + 1; j < 3; ++j) {
                if (vm.addr(keys[j]) < vm.addr(keys[i])) (keys[i], keys[j]) = (keys[j], keys[i]);
            }
        }
        for (uint256 i; i < nSigners; ++i) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(keys[i], h);
            sigs = abi.encodePacked(sigs, r, s, v);
        }
    }

    // Expected-revert plumbing: signing reads Safe state, so vm.expectRevert must be armed after signing.
    uint8 internal pendingMode; // 0 none, 1 selector, 2 full data, 3 any
    bytes4 internal pendingSel;
    bytes internal pendingData;

    function expectSafeRevert(bytes4 sel) internal {
        (pendingMode, pendingSel) = (1, sel);
    }

    function expectSafeRevert(bytes memory data) internal {
        (pendingMode, pendingData) = (2, data);
    }

    function expectSafeRevertAny() internal {
        pendingMode = 3;
    }

    /// @dev Execute an owner transaction signed by 2 of 3 cold owners.
    function execSafe(address to, uint256 value, bytes memory data) internal {
        bytes memory sigs = signSafeTx(to, value, data, 2);
        uint8 mode = pendingMode;
        pendingMode = 0;
        if (mode == 1) vm.expectRevert(pendingSel);
        else if (mode == 2) vm.expectRevert(pendingData);
        else if (mode == 3) vm.expectRevert();
        safe.execTransaction(
            to, value, data, Enum.Operation.Call, 0, 0, 0, address(0), payable(address(0)), sigs
        );
    }

    /// @dev Schedule an exact action through the timelock (immediate owner action).
    function scheduleAction(address to, uint256 value, bytes memory data) internal returns (bytes32 id) {
        execSafe(address(timelock), 0, abi.encodeCall(timelock.schedule, (to, value, data, uint8(0))));
        id = timelock.opId(to, value, data, 0);
    }

    /// @dev Schedule, wait out the admin delay (keeping watchers fresh), then execute.
    function timelocked(address to, uint256 value, bytes memory data) internal {
        scheduleAction(to, value, data);
        tickAndBeat(ADMIN_DELAY);
        execSafe(to, value, data);
    }

    // ------------------------------------------------------------------
    // Hot-signer helpers
    // ------------------------------------------------------------------

    function pay(address asset, address to, uint256 amount) internal {
        vm.prank(hot);
        module.payout(asset, to, amount);
    }
}
