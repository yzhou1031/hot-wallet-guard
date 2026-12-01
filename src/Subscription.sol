// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {WatchtowerRegistry} from "./WatchtowerRegistry.sol";

/// @title Subscription
/// @notice The exchange pays ETH per protected vault per epoch. Each payment is split three ways:
///         - platform:   credited immediately;
///         - guardians:  an on-call retainer, split equally among the vault's guardians at payment time;
///         - operators:  a per-epoch pool, paid after the epoch closes in proportion to the heartbeats each
///                       watchtower got counted for in the registry. A watchtower that stops reporting earns
///                       nothing; if nobody reported in an epoch, that pool goes back to the payer.
///         All payouts are pull-based: credited to `balance`, then withdrawn by the recipient.
/// @dev One Subscription contract serves many vaults. Each vault is identified by its WatchtowerRegistry.
contract Subscription {
    uint16 public constant BPS = 10_000;

    address public immutable platform;
    uint256 public immutable pricePerEpoch;
    uint16 public immutable platformBps;
    uint16 public immutable guardianBps;
    uint16 public immutable operatorBps;
    uint256 public constant MAX_EPOCHS_PER_PAYMENT = 104;

    struct Vault {
        uint256 paidThroughEpoch; // exclusive: epochs [.., paidThroughEpoch) are paid
        address payer; // latest payer, informational; refunds use epochPayer
    }

    mapping(address => Vault) public vaults; // registry => vault
    mapping(address => mapping(uint256 => uint256)) public operatorPool; // registry => epoch => wei
    mapping(address => mapping(uint256 => mapping(address => bool))) public claimed; // registry => epoch => who
    mapping(address => mapping(uint256 => bool)) public refunded;
    mapping(address => uint256) public balance;
    mapping(address => bool) public registryAllowed;
    mapping(address => mapping(uint256 => address)) public epochPayer;
    mapping(address => mapping(uint256 => uint256)) public remainingOperatorPool;

    event RegistryAllowed(address indexed registry, bool allowed);

    event Paid(
        address indexed registry, address indexed payer, uint256 fromEpoch, uint256 epochs, uint256 amount
    );
    event OperatorClaimed(
        address indexed registry, uint256 indexed epoch, address indexed operator, uint256 amount
    );
    event PoolRefunded(address indexed registry, uint256 indexed epoch, uint256 amount);
    event Withdrawn(address indexed who, uint256 amount);

    error BadSplit();
    error BadPayment();
    error EpochOpen();
    error AlreadyClaimed();
    error NothingEarned();
    error HadReporters();
    error NoGuardians();
    error TransferFailed();
    error NotPlatform();
    error RegistryNotAllowed();
    error BadRegistry();
    error NotFunded();
    error BadAccounting();
    error BadConfig();

    constructor(address platform_, uint256 pricePerEpoch_, uint16 platformBps_, uint16 guardianBps_) {
        if (platform_ == address(0) || pricePerEpoch_ == 0) revert BadConfig();
        if (uint256(platformBps_) + guardianBps_ > BPS) revert BadSplit();
        platform = platform_;
        pricePerEpoch = pricePerEpoch_;
        platformBps = platformBps_;
        guardianBps = guardianBps_;
        operatorBps = BPS - platformBps_ - guardianBps_;
    }

    /// @notice The platform vets direct registry deployments before accepting payments.
    /// Revocation prevents new payments; already funded epochs remain settleable.
    function setRegistryAllowed(address registry, bool allowed) external {
        if (msg.sender != platform) revert NotPlatform();
        if (allowed) {
            if (registry.code.length == 0) revert BadRegistry();
            try WatchtowerRegistry(registry).epochLength() returns (uint64 length) {
                if (length == 0) revert BadRegistry();
            } catch {
                revert BadRegistry();
            }
        }
        registryAllowed[registry] = allowed;
        emit RegistryAllowed(registry, allowed);
    }

    /// @notice Prepay `epochs` epochs of protection for the vault watched by `registry`.
    function pay(WatchtowerRegistry registry, uint256 epochs) external payable {
        if (!registryAllowed[address(registry)]) revert RegistryNotAllowed();
        if (epochs == 0 || epochs > MAX_EPOCHS_PER_PAYMENT) revert BadPayment();
        if (msg.value != pricePerEpoch * epochs) revert BadPayment();
        address[] memory guardians = registry.getGuardians();
        if (guardians.length == 0) revert NoGuardians();

        address r = address(registry);
        Vault storage v = vaults[r];
        uint256 current = registry.currentEpoch();
        uint256 start = v.paidThroughEpoch > current ? v.paidThroughEpoch : current;
        v.paidThroughEpoch = start + epochs;
        v.payer = msg.sender;

        uint256 guardianCut = (msg.value * guardianBps) / BPS;
        uint256 operatorPerEpoch = (pricePerEpoch * operatorBps) / BPS;
        uint256 operatorCut = operatorPerEpoch * epochs;

        for (uint256 e = start; e < start + epochs; ++e) {
            epochPayer[r][e] = msg.sender;
            operatorPool[r][e] = operatorPerEpoch;
            remainingOperatorPool[r][e] = operatorPerEpoch;
        }

        uint256 perGuardian = guardianCut / guardians.length;
        for (uint256 i; i < guardians.length; ++i) {
            balance[guardians[i]] += perGuardian;
        }
        // Platform gets its platformBps share plus rounding dust from the other two splits.
        balance[platform] += msg.value - operatorCut - perGuardian * guardians.length;

        emit Paid(r, msg.sender, start, epochs, msg.value);
    }

    /// @notice A watchtower claims its share of a closed epoch's operator pool, by counted heartbeats.
    function claimOperator(WatchtowerRegistry registry, uint256 epoch) external {
        address r = address(registry);
        if (epochPayer[r][epoch] == address(0)) revert NotFunded();
        if (refunded[r][epoch] || claimed[r][epoch][msg.sender]) revert AlreadyClaimed();
        if (epoch >= registry.currentEpoch()) revert EpochOpen();
        uint256 mine = registry.heartbeatCount(epoch, msg.sender);
        uint256 total = registry.totalHeartbeats(epoch);
        if (mine == 0 || total == 0) revert NothingEarned();
        if (mine > total) revert BadAccounting();
        uint256 amount = (operatorPool[r][epoch] * mine) / total;
        if (amount == 0) revert NothingEarned();
        if (amount > remainingOperatorPool[r][epoch]) revert BadAccounting();
        claimed[r][epoch][msg.sender] = true;
        remainingOperatorPool[r][epoch] -= amount;
        balance[msg.sender] += amount;
        emit OperatorClaimed(r, epoch, msg.sender, amount);
    }

    /// @notice If no watchtower reported during a paid epoch, its operator pool goes back to the payer.
    function refundUnearned(WatchtowerRegistry registry, uint256 epoch) external {
        address r = address(registry);
        if (epochPayer[r][epoch] == address(0)) revert NotFunded();
        if (epoch >= registry.currentEpoch()) revert EpochOpen();
        if (registry.totalHeartbeats(epoch) != 0) revert HadReporters();
        if (refunded[r][epoch]) revert AlreadyClaimed();
        if (remainingOperatorPool[r][epoch] != operatorPool[r][epoch]) revert BadAccounting();
        refunded[r][epoch] = true;
        uint256 amount = remainingOperatorPool[r][epoch];
        remainingOperatorPool[r][epoch] = 0;
        balance[epochPayer[r][epoch]] += amount;
        emit PoolRefunded(r, epoch, amount);
    }

    function withdraw() external {
        uint256 amount = balance[msg.sender];
        balance[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();
        emit Withdrawn(msg.sender, amount);
    }

    function isPaid(WatchtowerRegistry registry) external view returns (bool) {
        uint256 through = vaults[address(registry)].paidThroughEpoch;
        return through != 0 && through > registry.currentEpoch();
    }
}
