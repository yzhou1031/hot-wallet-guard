// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Enum} from "@safe/libraries/Enum.sol";

/// @notice The subset of Safe v1.5.0 that the payout module uses.
interface ISafeMinimal {
    function execTransactionFromModuleReturnData(
        address to,
        uint256 value,
        bytes memory data,
        Enum.Operation operation
    ) external returns (bool success, bytes memory returnData);
}
