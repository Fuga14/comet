// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.15;

/**
 * @title Asset List Registry Errors
 * @notice Errors raised by the AssetListRegistry.
 * @author Compound
 */
interface IAssetListRegistryErrors {
    /// @notice Reverts when the CREATE of the data contract holding the packed list fails.
    error DataContractDeploymentFailed();

    /// @notice Reverts when an update drops assets from the list.
    error AssetListShrunk();

    /**
     * @notice Reverts when an update changes the asset sitting at an already used index.
     * @param index The index whose asset address the update tried to change.
     */
    error AssetIndexReused(uint8 index);
}
