#!/usr/bin/env node

/**
 * NEAR Chain Signatures MPC Split Script for Base
 * Dec 4 2026: 60% scholar / 40% treasury split via LicenseSplitter.sol
 * Dec 6 2026 hardening: LicenseSplitter is now two-step. This script sends
 * BOTH transactions in one invocation so the Laravel wiring
 * (MpcSettlementService::splitOnBase) is unchanged:
 *   tx1 authorizeSplit(proofHash, workId, amount) — snapshots the scholar from
 *       LicenseRegistry and records the authorized amount for the proofHash
 *       (skipped if authorizations(proofHash) already exists on-chain, so a
 *       retry after a failed split does not revert AlreadyAuthorized)
 *   tx2 split(workId, proofHash, amount) — pays the snapshot scholar 60%,
 *       treasury 40%; contract enforces registry.settled(proofHash), the
 *       authorized workId/amount, and one-time settlement.
 *
 * Per transaction:
 * 1. Queries Base RPC for relayer nonce, baseFee, and gas parameters
 * 2. Builds unsigned EIP-1559 transaction and computes keccak256 signing hash
 * 3. Calls NEAR Chain Signatures MPC contract `sign` (v1.signer on mainnet)
 * 4. Assembles signed EIP-1559 raw transaction using returned (r, s, recovery_id)
 * 5. Relays raw transaction to Base mainnet RPC
 * 6. Waits for receipt, verifies status 0x1 and the expected event
 */

const fs = require('fs');
const path = require('path');
const { execSync } = require('child_process');

// Dynamically locate near-cli's node_modules if near-api-js is not in workspace
function loadNearApi() {
  try {
    return require('near-api-js');
  } catch (e) {
    const candidatePaths = [
      '/home/housedv/.local/share/mise/installs/node/26.12.1/lib/node_modules/near-cli/node_modules',
      '/home/housedv/.local/share/mise/installs/node/26/lib/node_modules/near-cli/node_modules',
    ];
    try {
      const globalRoot = execSync('npm root -g', { encoding: 'utf8' }).trim();
      candidatePaths.push(path.join(globalRoot, 'near-cli', 'node_modules'));
    } catch (_) {}

    for (const p of candidatePaths) {
      if (fs.existsSync(p)) {
        module.paths.unshift(p);
        try {
          return require('near-api-js');
        } catch (_) {}
      }
    }
    throw new Error('near-api-js could not be loaded from workspace or near-cli global modules');
  }
}

// Pure JS Keccak-256 implementation
function keccak256(data) {
  const RC = [
    0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
    0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
    0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
    0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
    0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
    0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n
  ];
  const R = [
    [0, 36, 3, 41, 18],
    [1, 44, 10, 45, 2],
    [62, 6, 43, 15, 61],
    [28, 55, 25, 21, 56],
    [27, 20, 39, 8, 14]
  ];
  const rotl64 = (x, n) => {
    const shift = BigInt(n % 64);
    return ((x << shift) & 0xffffffffffffffffn) | (x >> (64n - shift));
  };
  const rate = 136;
  const padlen = rate - (data.length % rate);
  const padded = Buffer.concat([
    data,
    padlen === 1 ? Buffer.from([0x81]) : Buffer.concat([Buffer.from([0x01]), Buffer.alloc(padlen - 2), Buffer.from([0x80])])
  ]);
  const state = Array.from({ length: 5 }, () => Array(5).fill(0n));
  for (let offset = 0; offset < padded.length; offset += rate) {
    for (let i = 0; i < 17; i++) {
      state[i % 5][Math.floor(i / 5)] ^= padded.readBigUInt64LE(offset + i * 8);
    }
    for (let round = 0; round < 24; round++) {
      const C = Array.from({ length: 5 }, (_, x) => state[x][0] ^ state[x][1] ^ state[x][2] ^ state[x][3] ^ state[x][4]);
      const D = Array.from({ length: 5 }, (_, x) => C[(x + 4) % 5] ^ rotl64(C[(x + 1) % 5], 1));
      for (let x = 0; x < 5; x++) {
        for (let y = 0; y < 5; y++) {
          state[x][y] ^= D[x];
        }
      }
      const B = Array.from({ length: 5 }, () => Array(5).fill(0n));
      for (let x = 0; x < 5; x++) {
        for (let y = 0; y < 5; y++) {
          B[y][(2 * x + 3 * y) % 5] = rotl64(state[x][y], R[x][y]);
        }
      }
      for (let x = 0; x < 5; x++) {
        for (let y = 0; y < 5; y++) {
          state[x][y] = B[x][y] ^ ((~B[(x + 1) % 5][y]) & B[(x + 2) % 5][y]);
        }
      }
      state[0][0] ^= RC[round];
    }
  }
  const out = Buffer.alloc(32);
  let outOffset = 0;
  for (let y = 0; y < 5 && outOffset < 32; y++) {
    for (let x = 0; x < 5 && outOffset < 32; x++) {
      out.writeBigUInt64LE(state[x][y], outOffset);
      outOffset += 8;
    }
  }
  return out;
}

// RLP encoding functions
function encodeLength(len, offset) {
  if (len < 56) return Buffer.from([len + offset]);
  let hexLen = len.toString(16);
  if (hexLen.length % 2 !== 0) hexLen = '0' + hexLen;
  const bufLen = Buffer.from(hexLen, 'hex');
  return Buffer.concat([Buffer.from([offset + 55 + bufLen.length]), bufLen]);
}

function rlpEncode(input) {
  if (Buffer.isBuffer(input)) {
    if (input.length === 1 && input[0] < 128) return input;
    return Buffer.concat([encodeLength(input.length, 128), input]);
  }
  if (typeof input === 'string') {
    if (input.startsWith('0x')) {
      const clean = input.slice(2);
      if (clean.length === 0) return Buffer.from([0x80]);
      const padded = clean.length % 2 !== 0 ? '0' + clean : clean;
      return rlpEncode(Buffer.from(padded, 'hex'));
    }
    return rlpEncode(Buffer.from(input, 'utf8'));
  }
  if (typeof input === 'number' || typeof input === 'bigint') {
    if (input === 0 || input === 0n) return Buffer.from([0x80]);
    let hex = input.toString(16);
    if (hex.length % 2 !== 0) hex = '0' + hex;
    return rlpEncode(Buffer.from(hex, 'hex'));
  }
  if (Array.isArray(input)) {
    const encodedList = Buffer.concat(input.map(rlpEncode));
    return Buffer.concat([encodeLength(encodedList.length, 192), encodedList]);
  }
  throw new Error('Unsupported RLP input: ' + input);
}

// ABI encoder for split(bytes32 workId, bytes32 proofHash, uint256 amount)
// Selector: 0x8531d64d (keccak256("split(bytes32,bytes32,uint256)")[:4], verified via cast)
function encodeSplitCall(workId, proofHash, amount) {
  const selector = '8531d64d';
  const cleanWorkId = workId.toLowerCase().replace('0x', '').padEnd(64, '0');
  const cleanProof = proofHash.toLowerCase().replace('0x', '').padEnd(64, '0');
  const cleanAmount = BigInt(amount).toString(16).padStart(64, '0');
  return '0x' + selector + cleanWorkId + cleanProof + cleanAmount;
}

// ABI encoder for authorizeSplit(bytes32 proofHash, bytes32 workId, uint256 amount)
// Selector: 0x379785fa (keccak256("authorizeSplit(bytes32,bytes32,uint256)")[:4], verified via cast)
function encodeAuthorizeCall(proofHash, workId, amount) {
  const selector = '379785fa';
  const cleanProof = proofHash.toLowerCase().replace('0x', '').padEnd(64, '0');
  const cleanWorkId = workId.toLowerCase().replace('0x', '').padEnd(64, '0');
  const cleanAmount = BigInt(amount).toString(16).padStart(64, '0');
  return '0x' + selector + cleanProof + cleanWorkId + cleanAmount;
}

// ABI encoder for authorizations(bytes32 proofHash) view call
// Selector: 0xe8d7d5eb (keccak256("authorizations(bytes32)")[:4], verified via cast)
function encodeAuthorizationsCall(proofHash) {
  const selector = 'e8d7d5eb';
  const cleanProof = proofHash.toLowerCase().replace('0x', '').padEnd(64, '0');
  return '0x' + selector + cleanProof;
}

// JSON-RPC helper for Base
async function rpcCall(url, method, params = []) {
  const res = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: Date.now(), method, params })
  });
  if (!res.ok) {
    throw new Error(`RPC HTTP error ${res.status}: ${await res.text()}`);
  }
  const json = await res.json();
  if (json.error) {
    throw new Error(`RPC error (${method}): ${JSON.stringify(json.error)}`);
  }
  return json.result;
}

// MPC deposit: v1.signer v3.17.0 removed the signature-deposit view
// (experimental_signature_deposit / experimantal_signature_deposit both
// return MethodNotFound live, verified 2026-11-09). The contract uses
// SIGN_DEPOSIT_YOCTONEAR = 1. sign() requires 1 yoctoNEAR attached.
// NOTE: a FunctionCall key CANNOT attach any deposit (NEAR protocol
// DepositWithFunctionCall) — the configured key must be FullAccess.

// Verify LicenseSplit(bytes32 indexed workId, bytes32 indexed proofHash, address indexed scholar, uint256 scholarAmount, uint256 treasuryAmount)
function verifyLicenseSplitEvent(receipt, splitterAddress, workId, proofHash, amount) {
  const eventSig = 'LicenseSplit(bytes32,bytes32,address,uint256,uint256)';
  const expectedTopic0 = '0x' + keccak256(Buffer.from(eventSig, 'utf8')).toString('hex').toLowerCase();
  const expectedWorkId = '0x' + workId.toLowerCase().replace(/^0x/, '').padEnd(64, '0');
  const expectedProofHash = '0x' + proofHash.toLowerCase().replace(/^0x/, '').padEnd(64, '0');
  const targetAddress = splitterAddress.toLowerCase();
  const expectedScholar = (BigInt(amount) * 6000n) / 10000n;
  const expectedTreasury = BigInt(amount) - expectedScholar;

  const logs = Array.isArray(receipt.logs) ? receipt.logs : [];
  for (const log of logs) {
    if (!log || typeof log.address !== 'string' || log.address.toLowerCase() !== targetAddress) continue;
    const topics = Array.isArray(log.topics) ? log.topics.map(t => String(t).toLowerCase()) : [];
    if (topics.length < 4) continue;
    if (topics[0] !== expectedTopic0 || topics[1] !== expectedWorkId || topics[2] !== expectedProofHash) continue;
    if (typeof log.data === 'string' && log.data.startsWith('0x') && log.data.length >= 2 + 128) {
      const hexData = log.data.slice(2);
      const scholarAmount = BigInt('0x' + hexData.slice(0, 64));
      const treasuryAmount = BigInt('0x' + hexData.slice(64, 128));
      if (scholarAmount !== expectedScholar || treasuryAmount !== expectedTreasury) continue;
    }
    return true;
  }
  return false;
}

// Verify SplitAuthorized(bytes32 indexed proofHash, bytes32 indexed workId, address indexed scholar, uint256 amount)
function verifySplitAuthorizedEvent(receipt, splitterAddress, proofHash, workId, amount) {
  const eventSig = 'SplitAuthorized(bytes32,bytes32,address,uint256)';
  const expectedTopic0 = '0x' + keccak256(Buffer.from(eventSig, 'utf8')).toString('hex').toLowerCase();
  const expectedProofHash = '0x' + proofHash.toLowerCase().replace(/^0x/, '').padEnd(64, '0');
  const expectedWorkId = '0x' + workId.toLowerCase().replace(/^0x/, '').padEnd(64, '0');
  const targetAddress = splitterAddress.toLowerCase();

  const logs = Array.isArray(receipt.logs) ? receipt.logs : [];
  for (const log of logs) {
    if (!log || typeof log.address !== 'string' || log.address.toLowerCase() !== targetAddress) continue;
    const topics = Array.isArray(log.topics) ? log.topics.map(t => String(t).toLowerCase()) : [];
    if (topics.length < 4) continue;
    if (topics[0] !== expectedTopic0 || topics[1] !== expectedProofHash || topics[2] !== expectedWorkId) continue;
    if (typeof log.data === 'string' && log.data.startsWith('0x') && log.data.length >= 2 + 64) {
      const authorizedAmount = BigInt('0x' + log.data.slice(2, 2 + 64));
      if (authorizedAmount !== BigInt(amount)) continue;
    }
    return true;
  }
  return false;
}

// True if authorizations(proofHash).exists is already set on-chain, so a
// retry does not send a second authorizeSplit that would revert.
async function isAuthorizedOnChain(baseRpcUrl, splitterAddress, proofHash) {
  try {
    const result = await rpcCall(baseRpcUrl, 'eth_call', [
      { to: splitterAddress, data: encodeAuthorizationsCall(proofHash) },
      'latest'
    ]);
    if (typeof result !== 'string' || result.length < 2 + 64 * 4) return false;
    // returns (address scholar, bytes32 workId, uint256 amount, bool exists)
    const existsWord = result.slice(2 + 64 * 3, 2 + 64 * 4);
    return BigInt('0x' + existsWord) !== 0n;
  } catch (_) {
    return false;
  }
}

async function main() {
  const args = process.argv.slice(2);
  const dryRun = args.includes('--dry-run');
  const filteredArgs = args.filter(a => a !== '--dry-run');

  const workId = filteredArgs[0];
  const proofHash = filteredArgs[1];
  const amount = filteredArgs[2];
  const splitterAddress = filteredArgs[3] || process.env.LICENSE_SPLITTER_ADDRESS;
  const baseRpcUrl = filteredArgs[4] || process.env.BASE_RPC_URL || 'https://mainnet.base.org';
  const nearNodeUrl = filteredArgs[5] || process.env.NEAR_NODE_URL || 'https://rpc.mainnet.near.org';
  const nearAccountId = filteredArgs[6] || process.env.NEAR_ACCOUNT_ID || 'stanza_glenride.near';
  const nearMpcContract = filteredArgs[7] || process.env.NEAR_MPC_CONTRACT || 'v1.signer';
  const derivationPath = filteredArgs[8] || 'ethereum-1';

  if (!workId || !proofHash || !amount || !splitterAddress) {
    console.error('Usage: node scripts/mpc-split.cjs <workId> <proofHash> <amountUnits> [splitterAddress] [baseRpcUrl] [nearNodeUrl] [nearAccountId] [nearMpcContract] [derivationPath] [--dry-run]');
    process.exit(1);
  }

  // Derived relayer address for stanza_glenride.near on path ethereum-1 (v1.signer mainnet)
  const relayerAddress = '0x4D538abf011e0885a6f87667Db466837B10b49f9';
  const chainId = 8453; // Base mainnet

  // 1. Encode both contract calls (two-step flow, Dec 6 2026 hardening):
  //    authorizeSplit snapshots scholar + authorized amount, split pays out.
  const authorizeCallData = encodeAuthorizeCall(proofHash, workId, amount);
  const splitCallData = encodeSplitCall(workId, proofHash, amount);

  // 2. Query Base RPC for starting nonce and gas pricing
  const nonceHex = await rpcCall(baseRpcUrl, 'eth_getTransactionCount', [relayerAddress, 'pending']);
  let nonce = BigInt(nonceHex);

  let priorityFee = 1000000n; // default 0.001 Gwei
  try {
    const tipHex = await rpcCall(baseRpcUrl, 'eth_maxPriorityFeePerGas', []);
    if (tipHex) priorityFee = BigInt(tipHex);
  } catch (_) {}

  const latestBlock = await rpcCall(baseRpcUrl, 'eth_getBlockByNumber', ['latest', false]);
  const baseFee = BigInt(latestBlock.baseFeePerGas || '0x3b9aca00');
  const maxFeePerGas = baseFee * 2n + priorityFee;

  // A retry after a landed authorize (but failed split) must not re-authorize.
  const alreadyAuthorized = await isAuthorizedOnChain(baseRpcUrl, splitterAddress, proofHash);

  if (dryRun) {
    console.log(JSON.stringify({
      dryRun: true,
      relayerAddress,
      splitterAddress,
      nonce: Number(nonce),
      priorityFee: priorityFee.toString(),
      maxFeePerGas: maxFeePerGas.toString(),
      alreadyAuthorized,
      authorizeCallData,
      splitCallData
    }, null, 2));
    return;
  }

  // 4. Request signature from NEAR Chain Signatures MPC
  let nearPrivateKey = process.env.NEAR_PRIVATE_KEY;
  if (!nearPrivateKey) {
    const credPath = path.join(process.env.HOME || '', '.near-credentials', 'mainnet', `${nearAccountId}.json`);
    if (fs.existsSync(credPath)) {
      const credData = JSON.parse(fs.readFileSync(credPath, 'utf8'));
      nearPrivateKey = credData.private_key || credData.secret_key;
    }
  }

  if (!nearPrivateKey) {
    throw new Error('NEAR_PRIVATE_KEY environment variable is required for live MPC settlement');
  }


  const nearAPI = loadNearApi();
  const { keyStores, KeyPair, connect } = nearAPI;
  const keyStore = new keyStores.InMemoryKeyStore();
  const keyPair = KeyPair.fromString(nearPrivateKey);
  await keyStore.setKey('mainnet', nearAccountId, keyPair);

  const near = await connect({
    networkId: 'mainnet',
    nodeUrl: nearNodeUrl,
    keyStore,
  });

  const account = await near.account(nearAccountId);

  // Build, MPC-sign, relay, and confirm one EIP-1559 transaction to the splitter.
  async function sendMpcTransaction(callData, txNonce) {
    let gasLimit = 200000n;
    try {
      const estHex = await rpcCall(baseRpcUrl, 'eth_estimateGas', [{
        from: relayerAddress,
        to: splitterAddress,
        data: callData
      }]);
      if (estHex) {
        gasLimit = BigInt(Math.ceil(Number(BigInt(estHex)) * 1.25));
      }
    } catch (_) {
      // If estimate reverts (e.g. pre-check simulation), use standard gas limit
      gasLimit = 200000n;
    }

    // Unsigned EIP-1559 fields:
    // [chain_id, nonce, max_priority_fee, max_fee, gas_limit, to, value, data, access_list]
    const txFields = [
      chainId,
      txNonce,
      priorityFee,
      maxFeePerGas,
      gasLimit,
      splitterAddress,
      0,
      callData,
      []
    ];

    const unsignedRlp = rlpEncode(txFields);
    const signingPayload = Buffer.concat([Buffer.from([0x02]), unsignedRlp]);
    const signingHash = keccak256(signingPayload); // 32-byte Buffer

    // Call sign on v1.signer
    // Gas: 300 TGas (300000000000000)
    // Deposit: 1 yoctoNEAR (SIGN_DEPOSIT_YOCTONEAR, v1.signer v3.17.0)
    const callResult = await account.functionCall({
      contractId: nearMpcContract,
      methodName: 'sign',
      args: {
        request: {
          payload: Array.from(signingHash),
          path: derivationPath,
          key_version: 0,
        }
      },
      gas: '300000000000000',
      attachedDeposit: '1',
    });

    const sigResult = nearAPI.providers.getTransactionLastResult(callResult);
    if (!sigResult) {
      throw new Error('NEAR MPC sign call did not return a signature result');
    }

    const bigR = sigResult.big_r?.affine_point || sigResult.big_r;
    const sScalar = sigResult.s?.scalar || sigResult.s;
    const recoveryId = sigResult.recovery_id ?? sigResult.v ?? 0;

    if (!bigR || !sScalar) {
      throw new Error('Malformed signature response from NEAR MPC: ' + JSON.stringify(sigResult));
    }

    // Extract r from big_r (strip compressed prefix byte 02 or 03 if 66 hex chars)
    let cleanR = bigR.replace(/^0x/, '');
    if (cleanR.length === 66) {
      cleanR = cleanR.slice(2);
    }
    const rBuf = Buffer.from(cleanR.padStart(64, '0'), 'hex');

    let cleanS = sScalar.replace(/^0x/, '');
    const sBuf = Buffer.from(cleanS.padStart(64, '0'), 'hex');

    // Assemble raw signed EIP-1559 transaction:
    // [chain_id, nonce, max_priority_fee, max_fee, gas_limit, to, value, data, access_list, y_parity, r, s]
    const signedTxFields = [
      chainId,
      txNonce,
      priorityFee,
      maxFeePerGas,
      gasLimit,
      splitterAddress,
      0,
      callData,
      [],
      recoveryId,
      rBuf,
      sBuf
    ];

    const signedRlp = rlpEncode(signedTxFields);
    const rawTx = '0x02' + signedRlp.toString('hex');

    // Relay raw signed transaction to Base RPC
    const txHash = await rpcCall(baseRpcUrl, 'eth_sendRawTransaction', [rawTx]);

    // Poll for transaction receipt (up to 45 seconds)
    let receipt = null;
    const startTime = Date.now();
    while (Date.now() - startTime < 45000) {
      try {
        receipt = await rpcCall(baseRpcUrl, 'eth_getTransactionReceipt', [txHash]);
        if (receipt && receipt.blockNumber) break;
      } catch (_) {}
      await new Promise(res => setTimeout(res, 1500));
    }

    if (!receipt) {
      throw new Error(`Timed out waiting for Base transaction receipt. Tx: ${txHash}`);
    }

    if (receipt.status !== '0x1') {
      throw new Error(`Base transaction execution reverted (status: ${receipt.status}). Tx: ${txHash}`);
    }

    return { txHash, receipt };
  }

  // Step 1: authorizeSplit (snapshot scholar + authorized amount), unless a
  // previous run already landed it.
  let authorizeTxHash = null;
  if (!alreadyAuthorized) {
    const auth = await sendMpcTransaction(authorizeCallData, nonce);
    authorizeTxHash = auth.txHash;
    const authVerified = verifySplitAuthorizedEvent(auth.receipt, splitterAddress, proofHash, workId, amount);
    if (!authVerified) {
      throw new Error(`SplitAuthorized event missing or mismatched in receipt logs for tx: ${auth.txHash}`);
    }
    nonce += 1n;
  }

  // Step 2: split (60% snapshot scholar / 40% treasury)
  const split = await sendMpcTransaction(splitCallData, nonce);
  const eventVerified = verifyLicenseSplitEvent(split.receipt, splitterAddress, workId, proofHash, amount);
  if (!eventVerified) {
    throw new Error(`LicenseSplit event missing or mismatched in receipt logs for tx: ${split.txHash}`);
  }

  const blockNumber = parseInt(split.receipt.blockNumber, 16);

  console.log(JSON.stringify({
    status: 'split',
    txHash: split.txHash,
    authorizeTxHash,
    blockNumber,
    relayedViaMpc: true,
    isStub: false
  }));
}

main().catch(err => {
  console.error(err.message || err);
  process.exit(1);
});
