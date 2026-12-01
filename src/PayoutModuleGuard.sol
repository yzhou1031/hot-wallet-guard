// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Enum} from "@safe/libraries/Enum.sol";
import {BaseModuleGuard} from "@safe/base/ModuleManager.sol";
import {PayoutModule} from "./PayoutModule.sol";

/// @title PayoutModuleGuard
/// @notice Safe v1.5.0 module guard (F5). A second, independent check on the module path:
///         - only the payout module may execute;
///         - only plain calls (no delegatecall);
///         - only a native transfer or `transfer(to, amount)` on an asset the module has enabled;
///         - never a call into the Safe itself, so a module cannot reconfigure the Safe.
///         This holds even if a bug lets the module build some other call.
contract PayoutModuleGuard is BaseModuleGuard {
    address public immutable safe;
    PayoutModule public immutable module;

    error NotSafe();
    error UnknownModule(address module);
    error DelegateCallBlocked();
    error CallShapeNotAllowed();

    constructor(address safe_, address module_) {
        safe = safe_;
        module = PayoutModule(module_);
    }

    function checkModuleTransaction(
        address to,
        uint256 value,
        bytes memory data,
        Enum.Operation operation,
        address module_
    ) external view override returns (bytes32) {
        if (msg.sender != safe) revert NotSafe();
        if (module_ != address(module)) revert UnknownModule(module_);
        if (operation != Enum.Operation.Call) revert DelegateCallBlocked();
        if (to == safe || to == address(0)) revert CallShapeNotAllowed();

        if (data.length == 0) {
            if (value == 0 || !module.isAssetEnabled(address(0))) revert CallShapeNotAllowed();
            return bytes32(0);
        }
        if (value != 0 || data.length != 68 || !module.isAssetEnabled(to)) revert CallShapeNotAllowed();
        bytes4 sel;
        address recipient;
        assembly {
            sel := mload(add(data, 32))
            recipient := mload(add(data, 36))
        }
        if (sel != 0xa9059cbb || recipient == safe) revert CallShapeNotAllowed();
        return bytes32(0);
    }

    function checkAfterModuleExecution(bytes32, bool) external view override {
        if (msg.sender != safe) revert NotSafe();
    }
}
