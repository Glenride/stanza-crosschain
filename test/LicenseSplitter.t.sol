// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {LicenseSplitter} from "../src/LicenseSplitter.sol";
import {LicenseRegistry} from "../src/LicenseRegistry.sol";

contract MockUSDC {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// Token whose transfer always returns false (no state change) — SafeERC20
/// must turn this into a revert so the split rolls back atomically.
contract FailingUSDC {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }
}

contract LicenseSplitterTest is Test {
    LicenseRegistry registry;
    LicenseSplitter splitter;
    MockUSDC usdc;

    address relayer = address(0xBEEF);
    address treasury = address(0x7EA5);
    address scholar = address(0x5C01);
    address scholar2 = address(0x5C02);
    address scholar3 = address(0x5C03);
    address buyer = address(0xB0B);
    bytes32 workId = keccak256("work-1");
    bytes32 workId2 = keccak256("work-2");
    bytes32 workId3 = keccak256("work-3");
    bytes32 proofHash = keccak256("license-1");

    function setUp() public {
        registry = new LicenseRegistry(relayer);
        usdc = new MockUSDC();
        splitter = new LicenseSplitter(relayer, treasury, address(usdc), address(registry));
        registry.registerWork(workId, scholar, "ipfs://work-1");
        registry.registerWork(workId2, scholar2, "ipfs://work-2");
        registry.registerWork(workId3, scholar3, "ipfs://work-3");
    }

    /// Record the license in the registry (as the relayer does in production
    /// after off-chain payment verification) and authorize the split.
    function _recordAndAuthorize(bytes32 _workId, bytes32 _proofHash, uint256 amount) internal {
        vm.startPrank(relayer);
        registry.recordLicense(buyer, _workId, "Read", _proofHash);
        splitter.authorizeSplit(_proofHash, _workId, amount);
        vm.stopPrank();
    }

    function testSplitReadTierOneDollar() public {
        // $1 Read tier = 1_000_000 micro-USDC -> scholar 0.60, treasury 0.40
        usdc.mint(address(splitter), 1_000_000);
        _recordAndAuthorize(workId, proofHash, 1_000_000);
        vm.prank(relayer);
        splitter.split(workId, proofHash, 1_000_000);
        assertEq(usdc.balanceOf(scholar), 600_000);
        assertEq(usdc.balanceOf(treasury), 400_000);
        assertEq(usdc.balanceOf(address(splitter)), 0);
    }

    function testSplitCommercialTier() public {
        // $150 Commercial = 150_000_000 -> scholar 90, treasury 60
        usdc.mint(address(splitter), 150_000_000);
        _recordAndAuthorize(workId, proofHash, 150_000_000);
        vm.prank(relayer);
        splitter.split(workId, proofHash, 150_000_000);
        assertEq(usdc.balanceOf(scholar), 90_000_000);
        assertEq(usdc.balanceOf(treasury), 60_000_000);
    }

    function testOnlyRelayerCanSplit() public {
        usdc.mint(address(splitter), 1_000_000);
        _recordAndAuthorize(workId, proofHash, 1_000_000);
        vm.expectRevert(LicenseSplitter.NotRelayer.selector);
        splitter.split(workId, proofHash, 1_000_000);
    }

    function testOnlyRelayerCanAuthorize() public {
        vm.prank(relayer);
        registry.recordLicense(buyer, workId, "Read", proofHash);
        vm.expectRevert(LicenseSplitter.NotRelayer.selector);
        splitter.authorizeSplit(proofHash, workId, 1_000_000);
    }

    function testReplayProtection() public {
        usdc.mint(address(splitter), 2_000_000);
        _recordAndAuthorize(workId, proofHash, 1_000_000);
        vm.startPrank(relayer);
        splitter.split(workId, proofHash, 1_000_000);
        vm.expectRevert(LicenseSplitter.AlreadySplit.selector);
        splitter.split(workId, proofHash, 1_000_000);
        vm.stopPrank();
    }

    function testAuthorizeTwiceReverts() public {
        vm.startPrank(relayer);
        registry.recordLicense(buyer, workId, "Read", proofHash);
        splitter.authorizeSplit(proofHash, workId, 1_000_000);
        vm.expectRevert(LicenseSplitter.AlreadyAuthorized.selector);
        splitter.authorizeSplit(proofHash, workId, 1_000_000);
        vm.stopPrank();
    }

    function testUnknownWorkReverts() public {
        // proofHash settled under workId, but authorize names an unknown work.
        vm.prank(relayer);
        registry.recordLicense(buyer, workId, "Read", proofHash);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.UnknownWork.selector);
        splitter.authorizeSplit(proofHash, keccak256("nope"), 1_000_000);
    }

    function testInsufficientBalanceReverts() public {
        _recordAndAuthorize(workId, proofHash, 1_000_000);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.InsufficientBalance.selector);
        splitter.split(workId, proofHash, 1_000_000);
    }

    function testUnrecordedProofHashCannotAuthorizeOrSplit() public {
        usdc.mint(address(splitter), 1_000_000);
        // Never recorded in the registry: authorize must revert NotSettled...
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.NotSettled.selector);
        splitter.authorizeSplit(proofHash, workId, 1_000_000);
        // ...and split must revert NotSettled too (settled check precedes auth check).
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.NotSettled.selector);
        splitter.split(workId, proofHash, 1_000_000);
    }

    function testSplitWithoutAuthorizeReverts() public {
        usdc.mint(address(splitter), 1_000_000);
        vm.prank(relayer);
        registry.recordLicense(buyer, workId, "Read", proofHash);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.NotAuthorized.selector);
        splitter.split(workId, proofHash, 1_000_000);
    }

    function testIncorrectWorkIdCannotSplit() public {
        usdc.mint(address(splitter), 1_000_000);
        _recordAndAuthorize(workId, proofHash, 1_000_000);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.WorkMismatch.selector);
        splitter.split(workId2, proofHash, 1_000_000);
    }

    function testIncorrectAmountCannotSplit() public {
        usdc.mint(address(splitter), 2_000_000);
        _recordAndAuthorize(workId, proofHash, 1_000_000);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.AmountMismatch.selector);
        splitter.split(workId, proofHash, 2_000_000);
    }

    function testScholarChangeCannotRedirectEarnings() public {
        usdc.mint(address(splitter), 1_000_000);
        _recordAndAuthorize(workId, proofHash, 1_000_000);
        // Registry scholar address changes AFTER authorization (registerWork is
        // permissionless in the deployed registry). The split must still pay
        // the snapshot scholar, not the new address.
        address attacker = address(0xBAD);
        registry.registerWork(workId, attacker, "ipfs://work-1");
        vm.prank(relayer);
        splitter.split(workId, proofHash, 1_000_000);
        assertEq(usdc.balanceOf(scholar), 600_000);
        assertEq(usdc.balanceOf(attacker), 0);
        assertEq(usdc.balanceOf(treasury), 400_000);
    }

    function testZeroValueReverts() public {
        vm.prank(relayer);
        registry.recordLicense(buyer, workId, "Read", proofHash);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.ZeroAmount.selector);
        splitter.authorizeSplit(proofHash, workId, 0);

        _recordAndAuthorize(workId2, keccak256("license-zero"), 1_000_000);
        vm.prank(relayer);
        vm.expectRevert(LicenseSplitter.ZeroAmount.selector);
        splitter.split(workId2, keccak256("license-zero"), 0);
    }

    function testTransferFailureRevertsAtomically() public {
        FailingUSDC bad = new FailingUSDC();
        LicenseSplitter badSplitter = new LicenseSplitter(relayer, treasury, address(bad), address(registry));
        bad.mint(address(badSplitter), 1_000_000);
        vm.startPrank(relayer);
        registry.recordLicense(buyer, workId, "Read", proofHash);
        badSplitter.authorizeSplit(proofHash, workId, 1_000_000);
        // SafeERC20 turns the false return into a revert; nothing may stick.
        vm.expectRevert();
        badSplitter.split(workId, proofHash, 1_000_000);
        vm.stopPrank();
        assertFalse(badSplitter.splitDone(proofHash));
        assertEq(bad.balanceOf(address(badSplitter)), 1_000_000);
        assertEq(bad.balanceOf(scholar), 0);
        assertEq(bad.balanceOf(treasury), 0);
    }

    function testSixtyFortyInvariantAcrossMultipleSettlements() public {
        uint256 total = 1_000_000 + 25_000_000 + 500_000_000; // Read $1, Citation $25, Exclusive $500
        usdc.mint(address(splitter), total);
        _recordAndAuthorize(workId, keccak256("lic-a"), 1_000_000);
        _recordAndAuthorize(workId2, keccak256("lic-b"), 25_000_000);
        _recordAndAuthorize(workId3, keccak256("lic-c"), 500_000_000);
        vm.startPrank(relayer);
        splitter.split(workId, keccak256("lic-a"), 1_000_000);
        splitter.split(workId2, keccak256("lic-b"), 25_000_000);
        splitter.split(workId3, keccak256("lic-c"), 500_000_000);
        vm.stopPrank();

        uint256 scholarTotal = usdc.balanceOf(scholar) + usdc.balanceOf(scholar2) + usdc.balanceOf(scholar3);
        assertEq(scholarTotal, (total * 6000) / 10000);
        assertEq(usdc.balanceOf(treasury), total - scholarTotal);
        assertEq(usdc.balanceOf(address(splitter)), 0);
    }

    function testConstructorRejectsZeroAddresses() public {
        vm.expectRevert(LicenseSplitter.ZeroAddress.selector);
        new LicenseSplitter(address(0), treasury, address(usdc), address(registry));
        vm.expectRevert(LicenseSplitter.ZeroAddress.selector);
        new LicenseSplitter(relayer, address(0), address(usdc), address(registry));
        vm.expectRevert(LicenseSplitter.ZeroAddress.selector);
        new LicenseSplitter(relayer, treasury, address(0), address(registry));
        vm.expectRevert(LicenseSplitter.ZeroAddress.selector);
        new LicenseSplitter(relayer, treasury, address(usdc), address(0));
    }
}
