// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {Safe} from "@safe/Safe.sol";
import {SafeProxyFactory} from "@safe/proxies/SafeProxyFactory.sol";
import {Enum} from "@safe/libraries/Enum.sol";

import {WatchtowerRegistry} from "../src/WatchtowerRegistry.sol";
import {PayoutModule} from "../src/PayoutModule.sol";
import {ActionTimelock} from "../src/ActionTimelock.sol";
import {OwnerTxGuard} from "../src/OwnerTxGuard.sol";
import {PayoutModuleGuard} from "../src/PayoutModuleGuard.sol";
import {Subscription} from "../src/Subscription.sol";
import {DemoToken} from "../src/demo/DemoToken.sol";

/// @notice Deploys Hot Wallet Guard around a fresh Safe v1.5.0 proxy and configures it (PRD page 9 demo defaults).
///
/// Keys (never hard-coded):
///   DEPLOYER_PRIVATE_KEY     .env       your funded Sepolia wallet; pays gas and seeds the demo
///   OWNER{1,2,3}_PK          .env.demo  throwaway cold-owner keys (2-of-3); they only sign, never pay gas
///   HOT_PK, WATCHER{1,2,3}_PK, GUARDIAN{1,2}_PK   .env.demo  throwaway role keys, funded with gas here
/// Optional: COLD_WALLET, PLATFORM (default: deployer), SAFE_ETH, GAS_TOPUP, SALT_NONCE, DEPLOY_OUT.
///
/// On Sepolia the canonical Safe v1.5.0 singleton and factory are used, and their code hashes are checked
/// against safe-deployments. On any other chain (e.g. a local anvil), the pinned v1.5.0 source is deployed.
contract Deploy is Script {
    // Canonical Safe v1.5.0 (safe-global/safe-deployments, src/assets/v1.5.0)
    address constant SAFE_SINGLETON = 0xFf51A5898e281Db6DfC7855790607438dF2ca44b;
    bytes32 constant SAFE_SINGLETON_CODEHASH =
        0xdda019cbd7c867a533a2a86e5c53434fdc50b13122b5a5ddb4a8df61b31c20f2;
    address constant SAFE_FACTORY = 0x14F2982D601c9458F93bd70B218933A6f8165e7b;
    bytes32 constant SAFE_FACTORY_CODEHASH =
        0x967dae4cda22b0c9ef7f31b010bdc1ceb0af9904b0c3dc060b5302e4c18a4529;
    uint256 constant SEPOLIA = 11155111;

    // Demo policy (PRD page 9). ETH amounts are small so a 0.5 ETH faucet budget covers several runs.
    uint32 constant WINDOW = 60;
    uint32 constant MAX_PAYOUTS = 10;
    uint64 constant PAYOUT_DELAY = 45;
    uint64 constant ADMIN_DELAY = 90;
    uint64 constant MIN_ADMIN_DELAY = 60;
    uint64 constant HEARTBEAT_LIFETIME = 60;
    uint64 constant MAX_LAG = 6;
    uint64 constant PAUSE = 90;
    uint8 constant MIN_FRESH = 2;
    uint64 constant EPOCH = 1 days;
    uint128 constant ETH_CAP = 0.01 ether;
    uint128 constant ETH_THRESHOLD = 0.003 ether;
    uint128 constant TOKEN_CAP = 10_000e18;
    uint128 constant TOKEN_THRESHOLD = 2_000e18;
    uint256 constant TOKEN_SUPPLY_TO_SAFE = 1_000_000e18;
    uint256 constant SUB_PRICE = 0.001 ether;
    uint16 constant PLATFORM_BPS = 2_000;
    uint16 constant GUARDIAN_BPS = 2_000;

    struct Roles {
        uint256 deployerPk;
        address deployer;
        uint256[3] ownerPks;
        address[] owners;
        address hot;
        address[] watchers;
        address[] guardians;
        address cold;
        address platform;
    }

    struct Deployed {
        address singleton;
        address factory;
        Safe safe;
        WatchtowerRegistry registry;
        PayoutModule module;
        ActionTimelock timelock;
        OwnerTxGuard ownerGuard;
        PayoutModuleGuard moduleGuard;
        DemoToken token;
        Subscription subscription;
        uint256 startBlock;
    }

    Roles r;
    Deployed d;

    function run() external {
        _loadRoles();
        d.startBlock = block.number;

        vm.startBroadcast(r.deployerPk);
        _resolveSafeInfra();
        _deploySafe();
        _deploySystem();
        _configureSafe();
        _seed();
        vm.stopBroadcast();

        _check();
        _write();
    }

    // ------------------------------------------------------------------

    function _loadRoles() internal {
        r.deployerPk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        r.deployer = vm.addr(r.deployerPk);
        r.ownerPks = [vm.envUint("OWNER1_PK"), vm.envUint("OWNER2_PK"), vm.envUint("OWNER3_PK")];
        // Sort owner keys by address: Safe needs signatures in ascending signer order.
        for (uint256 i; i < 3; ++i) {
            for (uint256 j = i + 1; j < 3; ++j) {
                if (vm.addr(r.ownerPks[j]) < vm.addr(r.ownerPks[i])) {
                    (r.ownerPks[i], r.ownerPks[j]) = (r.ownerPks[j], r.ownerPks[i]);
                }
            }
        }
        for (uint256 i; i < 3; ++i) {
            r.owners.push(vm.addr(r.ownerPks[i]));
        }
        r.hot = vm.addr(vm.envUint("HOT_PK"));
        r.watchers.push(vm.addr(vm.envUint("WATCHER1_PK")));
        r.watchers.push(vm.addr(vm.envUint("WATCHER2_PK")));
        r.watchers.push(vm.addr(vm.envUint("WATCHER3_PK")));
        r.guardians.push(vm.addr(vm.envUint("GUARDIAN1_PK")));
        r.guardians.push(vm.addr(vm.envUint("GUARDIAN2_PK")));
        r.cold = vm.envOr("COLD_WALLET", r.deployer);
        r.platform = vm.envOr("PLATFORM", r.deployer);

        // Role separation the threat model depends on.
        for (uint256 i; i < 3; ++i) {
            require(r.owners[i] != r.hot && r.owners[i] != r.deployer, "owner must be a separate key");
        }
        require(r.hot != r.deployer, "hot signer must be a separate key");
    }

    function _resolveSafeInfra() internal {
        if (block.chainid == SEPOLIA) {
            require(SAFE_SINGLETON.codehash == SAFE_SINGLETON_CODEHASH, "Safe singleton code hash mismatch");
            require(SAFE_FACTORY.codehash == SAFE_FACTORY_CODEHASH, "Safe factory code hash mismatch");
            d.singleton = SAFE_SINGLETON;
            d.factory = SAFE_FACTORY;
        } else {
            d.singleton = address(new Safe());
            d.factory = address(new SafeProxyFactory());
        }
    }

    function _deploySafe() internal {
        bytes memory init = abi.encodeCall(
            Safe.setup, (r.owners, 2, address(0), "", address(0), address(0), 0, payable(address(0)))
        );
        uint256 salt = vm.envOr("SALT_NONCE", block.timestamp);
        d.safe =
            Safe(payable(address(SafeProxyFactory(d.factory).createProxyWithNonce(d.singleton, init, salt))));
    }

    function _deploySystem() internal {
        address safe = address(d.safe);
        d.registry = new WatchtowerRegistry(
            safe, r.watchers, r.guardians, HEARTBEAT_LIFETIME, MAX_LAG, PAUSE, MIN_FRESH, EPOCH
        );
        d.module = new PayoutModule(safe, address(d.registry), r.hot, PAYOUT_DELAY);
        d.timelock = new ActionTimelock(safe, address(d.registry), ADMIN_DELAY, MIN_ADMIN_DELAY);
        d.ownerGuard =
            new OwnerTxGuard(safe, address(d.module), address(d.registry), address(d.timelock), r.cold);
        d.timelock.initGuard(address(d.ownerGuard));
        d.moduleGuard = new PayoutModuleGuard(safe, address(d.module));
        d.token = new DemoToken();
        d.subscription = new Subscription(r.platform, SUB_PRICE, PLATFORM_BPS, GUARDIAN_BPS);
        if (r.platform == r.deployer) {
            d.subscription.setRegistryAllowed(address(d.registry), true);
        }
    }

    /// @dev Owner-signed setup. The owner guard goes in last; after that, every change follows the guard's rules.
    function _configureSafe() internal {
        _execAsOwners(address(d.safe), abi.encodeCall(d.safe.enableModule, (address(d.module))));
        _execAsOwners(address(d.safe), abi.encodeCall(d.safe.setModuleGuard, (address(d.moduleGuard))));
        _execAsOwners(
            address(d.module),
            abi.encodeCall(
                PayoutModule.configureAsset, (address(0), ETH_CAP, ETH_THRESHOLD, WINDOW, MAX_PAYOUTS)
            )
        );
        _execAsOwners(
            address(d.module),
            abi.encodeCall(
                PayoutModule.configureAsset,
                (address(d.token), TOKEN_CAP, TOKEN_THRESHOLD, WINDOW, MAX_PAYOUTS)
            )
        );
        _execAsOwners(address(d.safe), abi.encodeCall(d.safe.setGuard, (address(d.ownerGuard))));
    }

    function _seed() internal {
        uint256 safeEth = vm.envOr("SAFE_ETH", uint256(0.05 ether));
        uint256 topUp = vm.envOr("GAS_TOPUP", uint256(0.01 ether));
        _send(address(d.safe), safeEth);
        d.token.mint(address(d.safe), TOKEN_SUPPLY_TO_SAFE);
        // Gas for the accounts that send their own transactions in the demo.
        _send(r.hot, topUp);
        for (uint256 i; i < r.watchers.length; ++i) {
            _send(r.watchers[i], topUp);
        }
        _send(r.guardians[0], topUp);
    }

    function _execAsOwners(address to, bytes memory data) internal {
        bytes32 h = d.safe
            .getTransactionHash(
                to, 0, data, Enum.Operation.Call, 0, 0, 0, address(0), payable(address(0)), d.safe.nonce()
            );
        bytes memory sigs;
        for (uint256 i; i < 2; ++i) {
            (uint8 v, bytes32 rr, bytes32 s) = vm.sign(r.ownerPks[i], h);
            sigs = abi.encodePacked(sigs, rr, s, v);
        }
        bool ok = d.safe
            .execTransaction(to, 0, data, Enum.Operation.Call, 0, 0, 0, address(0), payable(address(0)), sigs);
        require(ok, "safe setup tx failed");
    }

    function _send(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "funding failed");
    }

    /// @dev Post-deploy assertions, so a bad deployment fails loudly instead of silently.
    function _check() internal view {
        require(d.safe.isModuleEnabled(address(d.module)), "module not enabled");
        require(
            address(
                uint160(
                    uint256(
                        bytes32(
                            d.safe
                            .getStorageAt(
                                uint256(0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8), 1
                            )
                        )
                    )
                )
            ) == address(d.ownerGuard),
            "owner guard not set"
        );
        require(
            address(
                uint160(
                    uint256(
                        bytes32(
                            d.safe
                            .getStorageAt(
                                uint256(0xb104e0b93118902c651344349b610029d694cfdec91c589c91ebafbcd0289947), 1
                            )
                        )
                    )
                )
            ) == address(d.moduleGuard),
            "module guard not set"
        );
        require(d.safe.getThreshold() == 2, "threshold");
        require(!d.safe.isOwner(r.hot), "hot signer must not be an owner");
        require(d.module.isAssetEnabled(address(0)) && d.module.isAssetEnabled(address(d.token)), "assets");
        require(d.timelock.guard() == address(d.ownerGuard), "timelock guard");
    }

    function _write() internal {
        string memory k = "deployment";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "startBlock", d.startBlock);
        vm.serializeAddress(k, "safeSingleton", d.singleton);
        vm.serializeAddress(k, "safeFactory", d.factory);
        vm.serializeAddress(k, "safe", address(d.safe));
        vm.serializeAddress(k, "registry", address(d.registry));
        vm.serializeAddress(k, "payoutModule", address(d.module));
        vm.serializeAddress(k, "timelock", address(d.timelock));
        vm.serializeAddress(k, "ownerGuard", address(d.ownerGuard));
        vm.serializeAddress(k, "moduleGuard", address(d.moduleGuard));
        vm.serializeAddress(k, "token", address(d.token));
        vm.serializeAddress(k, "subscription", address(d.subscription));
        vm.serializeAddress(k, "owners", r.owners);
        vm.serializeAddress(k, "hotSigner", r.hot);
        vm.serializeAddress(k, "watchers", r.watchers);
        vm.serializeAddress(k, "guardians", r.guardians);
        vm.serializeAddress(k, "coldWallet", r.cold);
        string memory json = vm.serializeAddress(k, "platform", r.platform);
        // DEPLOY_OUT lets fork rehearsals write elsewhere so they never overwrite the real Sepolia record.
        string memory path =
            vm.envOr("DEPLOY_OUT", string.concat("deployments/", vm.toString(block.chainid), ".json"));
        vm.writeJson(json, path);

        console.log("Safe:          ", address(d.safe));
        console.log("PayoutModule:  ", address(d.module));
        console.log("Registry:      ", address(d.registry));
        console.log("Timelock:      ", address(d.timelock));
        console.log("OwnerTxGuard:  ", address(d.ownerGuard));
        console.log("ModuleGuard:   ", address(d.moduleGuard));
        console.log("DemoToken:     ", address(d.token));
        console.log("Subscription:  ", address(d.subscription));
        if (r.platform != r.deployer) {
            console.log("Billing pending: platform must call setRegistryAllowed(registry, true)");
        }
        console.log("Written to", path);
    }
}
