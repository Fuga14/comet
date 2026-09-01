// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.15;

/**
 * @title Asset List Registry Events
 * @notice Events emitted by the AssetListRegistry.
 * @author Compound
 */
interface IAssetListRegistryEvents {
    /**
     * @notice Emitted when the asset list is replaced.
     * @param oldPointer The data contract holding the previous list, or the zero address on the first write.
     * @param newPointer The data contract holding the new list.
     * @param numAssets The number of assets in the new list.
     */
    event AssetListUpdated(address indexed oldPointer, address indexed newPointer, uint8 numAssets);

    /// @notice Emitted when the base token's price feed is replaced.
    event BaseTokenPriceFeedUpdated(address indexed oldPriceFeed, address indexed newPriceFeed);

    /// @notice Emitted when the account allowed to update the list is changed.
    event GovernorTransferred(address indexed oldGovernor, address indexed newGovernor);
}
