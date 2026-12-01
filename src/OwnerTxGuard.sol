// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Enum} from "@safe/libraries/Enum.sol";
import {BaseTransactionGuard} from "@safe/base/GuardManager.sol";
import {PayoutModule} from "./PayoutModule.sol";
import {WatchtowerRegistry} from "./WatchtowerRegistry.sol";
import {ActionTimelock} from "./ActionTimelock.sol";

/// @title OwnerTxGuard
/// @notice Safe transaction guard for the cold owner path (F4, F5). Every owner transaction is classified as:
///         - Immediate:  tightening calls (lower a cap, revoke the hot signer, owner pause, ...) and proposing or
///                       cancelling a timelock operation.
///         - Protected:  loosening calls, Safe configuration (owners, modules, guards, fallback handler) and sweeps
///                       to the registered cold wallet. Each needs a matured, non-vetoed timelock approval for the
///                       exact (to, value, data, operation), consumed here.
///         - Rejected:   everything else: arbitrary payouts, token approvals, delegatecall, gas refunds.
contract OwnerTxGuard is BaseTransactionGuard {
    address public immutable safe;
    PayoutModule public immutable module;
    WatchtowerRegistry public immutable registry;
    ActionTimelock public immutable timelock;

    address public coldWallet;

    bytes4 internal constant TRANSFER = 0xa9059cbb; // transfer(address,uint256)

    event ColdWalletSet(address coldWallet);
    event ProtectedActionExecuted(bytes32 indexed id, address to, bytes4 selector);

    error NotSafe();
    error DelegateCallBlocked();
    error RefundsBlocked();
    error ActionNotAllowed(address to, bytes4 selector);
    error BadColdWallet();

    enum Class {
        Rejected,
        Immediate,
        Protected
    }

    constructor(address safe_, address module_, address registry_, address timelock_, address coldWallet_) {
        safe = safe_;
        module = PayoutModule(module_);
        registry = WatchtowerRegistry(registry_);
        timelock = ActionTimelock(timelock_);
        _setColdWallet(coldWallet_);
    }

    /// @notice Protected: change where cold sweeps may go.
    function setColdWallet(address coldWallet_) external {
        if (msg.sender != safe) revert NotSafe();
        _setColdWallet(coldWallet_);
    }

    function checkTransaction(
        address to,
        uint256 value,
        bytes memory data,
        Enum.Operation operation,
        uint256 safeTxGas,
        uint256, /* baseGas */
        uint256 gasPrice,
        address, /* gasToken */
        address payable, /* refundReceiver */
        bytes memory, /* signatures */
        address /* msgSender */
    ) external override {
        if (msg.sender != safe) revert NotSafe();
        if (operation != Enum.Operation.Call) revert DelegateCallBlocked();
        // With both at zero, Safe reverts the whole transaction when the inner call fails. That rolls back
        // the timelock consumption too, and no gas refund can pay anyone out of the vault.
        if (safeTxGas != 0 || gasPrice != 0) revert RefundsBlocked();

        Class c = classify(to, value, data);
        if (c == Class.Rejected) revert ActionNotAllowed(to, _selector(data));
        if (c == Class.Protected) {
            bytes32 id = timelock.opId(to, value, data, uint8(operation));
            timelock.consume(id);
            emit ProtectedActionExecuted(id, to, _selector(data));
        }
    }

    function checkAfterExecution(bytes32, bool) external view override {
        if (msg.sender != safe) revert NotSafe();
    }

    /// @notice Pure classification of an owner call. Public so the status page and tests can preview it.
    function classify(address to, uint256 value, bytes memory data) public view returns (Class) {
        // Cold sweep of native ETH
        if (data.length == 0) {
            return (value > 0 && to == coldWallet) ? Class.Protected : Class.Rejected;
        }
        if (data.length < 4) return Class.Rejected;
        bytes4 sel = _selector(data);

        // Cold sweep of an ERC-20: token.transfer(coldWallet, amount)
        if (sel == TRANSFER && value == 0 && data.length == 68 && to.code.length > 0) {
            address recipient = _wordAsAddress(data, 4);
            if (recipient == coldWallet) return Class.Protected;
        }

        if (value != 0) return Class.Rejected;

        // Safe self-configuration: owners, threshold, modules, guards, fallback handler
        if (to == safe) return Class.Protected;

        if (to == address(timelock)) {
            if (sel == ActionTimelock.schedule.selector || sel == ActionTimelock.cancel.selector) {
                return Class.Immediate;
            }
            if (sel == ActionTimelock.setDelay.selector) return Class.Protected;
            return Class.Rejected;
        }

        if (to == address(module)) {
            if (
                sel == PayoutModule.lowerCap.selector || sel == PayoutModule.lowerThreshold.selector
                    || sel == PayoutModule.lowerMaxPayouts.selector
                    || sel == PayoutModule.raisePayoutDelay.selector
                    || sel == PayoutModule.removeDelayExemption.selector
                    || sel == PayoutModule.disableAsset.selector
                    || sel == PayoutModule.revokeOperator.selector
                    || sel == PayoutModule.cancelQueued.selector
            ) return Class.Immediate;
            if (
                sel == PayoutModule.configureAsset.selector || sel == PayoutModule.setOperator.selector
                    || sel == PayoutModule.addDelayExemption.selector
                    || sel == PayoutModule.setPayoutDelay.selector
            ) return Class.Protected;
            return Class.Rejected;
        }

        if (to == address(registry)) {
            if (sel == WatchtowerRegistry.ownerPause.selector) return Class.Immediate;
            if (
                sel == WatchtowerRegistry.resumeFromIncident.selector
                    || sel == WatchtowerRegistry.rearm.selector
                    || sel == WatchtowerRegistry.addWatcher.selector
                    || sel == WatchtowerRegistry.removeWatcher.selector
                    || sel == WatchtowerRegistry.addGuardian.selector
                    || sel == WatchtowerRegistry.removeGuardian.selector
                    || sel == WatchtowerRegistry.setPolicy.selector
            ) return Class.Protected;
            return Class.Rejected;
        }

        if (to == address(this) && sel == this.setColdWallet.selector) return Class.Protected;

        return Class.Rejected;
    }

    function _setColdWallet(address c) internal {
        if (c == address(0) || c == safe) revert BadColdWallet();
        coldWallet = c;
        emit ColdWalletSet(c);
    }

    function _selector(bytes memory data) internal pure returns (bytes4 sel) {
        if (data.length < 4) return bytes4(0);
        assembly {
            sel := mload(add(data, 32))
        }
    }

    function _wordAsAddress(bytes memory data, uint256 offset) internal pure returns (address a) {
        uint256 word;
        assembly {
            word := mload(add(add(data, 32), offset))
        }
        if (word >> 160 != 0) return address(0); // non-canonical encoding never matches
        a = address(uint160(word));
    }
}
