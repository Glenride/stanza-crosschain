// SPDX-License-Identifier: MIT
// LicenseSplitter — splits each reader-license settlement 60% scholar / 40% treasury.
//
// Why this exists: NEAR Intents 1Click appFees are capped at 500 bps (5%) combined,
// so a 40% treasury share cannot ride the swap itself. Instead the 1Click quote's
// recipient is this contract (full license price in USDC on Base), and the relayer
// calls split() after the license is recorded, forwarding 60% to the work's scholar
// (read from LicenseRegistry, the on-chain source of truth) and 40% to the treasury.
//
// Design rules (D'Vaughn, Dec 4 2026): scholars get paid 60%. The 40% goes to the
// TREASURY (STANZA treasury Safe). USDC-on-Base settlement unchanged. Prices unchanged.
pragma solidity ^0.8.24;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface ILicenseRegistry {
    function works(bytes32 workId) external view returns (address scholar, string memory metadataUri, bool exists);
}

contract LicenseSplitter {
    address public immutable relayer;
    address public immutable treasury;
    IERC20 public immutable usdc;
    ILicenseRegistry public immutable registry;

    uint256 public constant SCHOLAR_BPS = 6000; // 60%
    uint256 public constant BPS_DENOMINATOR = 10000;

    event LicenseSplit(
        bytes32 indexed workId,
        bytes32 indexed proofHash,
        address indexed scholar,
        uint256 scholarAmount,
        uint256 treasuryAmount
    );

    error NotRelayer();
    error UnknownWork();
    error AlreadySplit();
    error InsufficientBalance();
    error TransferFailed();

    mapping(bytes32 => bool) public splitDone;

    constructor(address _relayer, address _treasury, address _usdc, address _registry) {
        relayer = _relayer;
        treasury = _treasury;
        usdc = IERC20(_usdc);
        registry = ILicenseRegistry(_registry);
    }

    /// @notice Split one license settlement: 60% to the work's scholar, 40% to treasury.
    /// @param workId    The work the license is for (scholar read from LicenseRegistry).
    /// @param proofHash The license proof hash (replay protection: one split per license).
    /// @param amount    USDC amount (6 decimals) that arrived for this license.
    function split(bytes32 workId, bytes32 proofHash, uint256 amount) external {
        if (msg.sender != relayer) revert NotRelayer();
        if (splitDone[proofHash]) revert AlreadySplit();

        (address scholar,, bool exists) = registry.works(workId);
        if (!exists || scholar == address(0)) revert UnknownWork();
        if (usdc.balanceOf(address(this)) < amount) revert InsufficientBalance();

        splitDone[proofHash] = true;

        uint256 scholarAmount = (amount * SCHOLAR_BPS) / BPS_DENOMINATOR;
        uint256 treasuryAmount = amount - scholarAmount;

        if (!usdc.transfer(scholar, scholarAmount)) revert TransferFailed();
        if (!usdc.transfer(treasury, treasuryAmount)) revert TransferFailed();

        emit LicenseSplit(workId, proofHash, scholar, scholarAmount, treasuryAmount);
    }
}
