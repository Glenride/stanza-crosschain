// SPDX-License-Identifier: MIT
// LicenseSplitter — splits each reader-license settlement 60% scholar / 40% treasury.
//
// Why this exists: NEAR Intents 1Click appFees are capped at 500 bps (5%) combined,
// so a 40% treasury share cannot ride the swap itself. Instead the 1Click quote's
// recipient is this contract (full license price in USDC on Base), and the relayer
// calls split() after the license is recorded, forwarding 60% to the work's scholar
// and 40% to the treasury.
//
// Design rules (D'Vaughn, Dec 4 2026): scholars get paid 60%. The 40% goes to the
// TREASURY (STANZA treasury Safe). USDC-on-Base settlement unchanged. Prices unchanged.
//
// Hardening (D'Vaughn, Dec 6 2026 — approved scope; splitter undeployed, registry v2 HELD):
//   * Payment verification stays OFF-CHAIN in Laravel (the payment authority). This
//     contract does accounting enforcement only: it cannot release funds for a
//     proofHash LicenseRegistry has not recorded as settled, and it cannot release
//     an amount other than the one authorized for that proofHash.
//   * Two-step flow: authorizeSplit() snapshots the scholar (read from the registry
//     at authorization time) and the authorized amount for a proofHash; split() then
//     pays the SNAPSHOT scholar, so a later registry scholar-address change cannot
//     redirect an already-recorded license's earnings.
//   * Zero-value settlements revert; constructor addresses are validated; transfers
//     use OpenZeppelin SafeERC20 so a failed transfer reverts the whole split.
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";

interface ILicenseRegistry {
    function works(bytes32 workId) external view returns (address scholar, string memory metadataUri, bool exists);
    function settled(bytes32 proofHash) external view returns (bool);
}

contract LicenseSplitter {
    using SafeERC20 for IERC20;

    address public immutable relayer;
    address public immutable treasury;
    IERC20 public immutable usdc;
    ILicenseRegistry public immutable registry;

    uint256 public constant SCHOLAR_BPS = 6000; // 60%
    uint256 public constant BPS_DENOMINATOR = 10000;

    /// @notice Per-license authorization recorded by authorizeSplit(): the scholar
    /// snapshot and the exact amount split() is allowed to release for a proofHash.
    struct Authorization {
        address scholar;
        bytes32 workId;
        uint256 amount;
        bool exists;
    }

    mapping(bytes32 => Authorization) public authorizations;
    mapping(bytes32 => bool) public splitDone;

    event SplitAuthorized(
        bytes32 indexed proofHash,
        bytes32 indexed workId,
        address indexed scholar,
        uint256 amount
    );

    event LicenseSplit(
        bytes32 indexed workId,
        bytes32 indexed proofHash,
        address indexed scholar,
        uint256 scholarAmount,
        uint256 treasuryAmount
    );

    error NotRelayer();
    error ZeroAddress();
    error ZeroAmount();
    error NotSettled();
    error UnknownWork();
    error AlreadyAuthorized();
    error NotAuthorized();
    error WorkMismatch();
    error AmountMismatch();
    error AlreadySplit();
    error InsufficientBalance();

    constructor(address _relayer, address _treasury, address _usdc, address _registry) {
        if (_relayer == address(0) || _treasury == address(0) || _usdc == address(0) || _registry == address(0)) {
            revert ZeroAddress();
        }
        relayer = _relayer;
        treasury = _treasury;
        usdc = IERC20(_usdc);
        registry = ILicenseRegistry(_registry);
    }

    /// @notice Step 1: authorize one recorded license for splitting. Snapshots the
    /// scholar from LicenseRegistry NOW and records the exact amount split() may
    /// release. Accounting enforcement only — payment verification happened
    /// off-chain in Laravel before recordLicense; this binds the on-chain release
    /// to the recorded license and amount so the relayer cannot choose either at
    /// distribution time.
    /// @param proofHash The license proof hash (must already be settled in the registry).
    /// @param workId    The work the license is for.
    /// @param amount    USDC amount (6 decimals) authorized for this license.
    function authorizeSplit(bytes32 proofHash, bytes32 workId, uint256 amount) external {
        if (msg.sender != relayer) revert NotRelayer();
        if (amount == 0) revert ZeroAmount();
        if (splitDone[proofHash]) revert AlreadySplit();
        if (authorizations[proofHash].exists) revert AlreadyAuthorized();
        if (!registry.settled(proofHash)) revert NotSettled();

        (address scholar,, bool exists) = registry.works(workId);
        if (!exists || scholar == address(0)) revert UnknownWork();

        authorizations[proofHash] = Authorization({scholar: scholar, workId: workId, amount: amount, exists: true});

        emit SplitAuthorized(proofHash, workId, scholar, amount);
    }

    /// @notice Step 2: split one authorized license settlement: 60% to the
    /// SNAPSHOT scholar recorded by authorizeSplit(), 40% to treasury.
    /// @param workId    The work the license is for (must match the authorization).
    /// @param proofHash The license proof hash (replay protection: one split per license).
    /// @param amount    USDC amount (6 decimals); must equal the authorized amount.
    function split(bytes32 workId, bytes32 proofHash, uint256 amount) external {
        if (msg.sender != relayer) revert NotRelayer();
        if (amount == 0) revert ZeroAmount();
        if (splitDone[proofHash]) revert AlreadySplit();
        if (!registry.settled(proofHash)) revert NotSettled();

        Authorization memory auth = authorizations[proofHash];
        if (!auth.exists) revert NotAuthorized();
        if (auth.workId != workId) revert WorkMismatch();
        if (auth.amount != amount) revert AmountMismatch();
        if (usdc.balanceOf(address(this)) < amount) revert InsufficientBalance();

        splitDone[proofHash] = true;

        uint256 scholarAmount = (amount * SCHOLAR_BPS) / BPS_DENOMINATOR;
        uint256 treasuryAmount = amount - scholarAmount;

        // SafeERC20 reverts on a failed/false-returning transfer, so a failed
        // leg rolls back the whole split (including splitDone) atomically.
        usdc.safeTransfer(auth.scholar, scholarAmount);
        usdc.safeTransfer(treasury, treasuryAmount);

        emit LicenseSplit(workId, proofHash, auth.scholar, scholarAmount, treasuryAmount);
    }
}
