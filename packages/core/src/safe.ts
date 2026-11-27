import { bytesToBigInt, bytesToHex, concatHex, encodeFunctionData, encodePacked, getAddress, hexToBytes, isAddressEqual, parseAbi, size, zeroAddress, type Address, type Hex } from 'viem'
import { CANONICAL, KIND, PERMIT2 } from './constants.js'
import { classify } from './registry.js'
import type { Call, SealKey } from './types.js'

export const SAFE = {
  '1.3.0': {
    singleton: '0xd9Db270c1B5E3Bd161E8c8503c55cEABeE709552',
    proxyFactory: '0xa6B71E26C5e0845f74c812102Ca7114b6a896AB2',
    multiSendCallOnly: '0x40A2aCCbd92BCA938b02010E17A5b8929b49130D',
    multiSend: '0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761',
  },
  '1.4.1': {
    singleton: '0x41675C099F32341bf84BFc5382aF534df5C7461a',
    proxyFactory: '0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67',
    multiSendCallOnly: '0x9641d764fc13c8B624c04430C7356C1C7C8102e2',
    multiSend: '0x38869bf66a61cF6bDB996A6aE40D5853Fd43B526',
  },
  '1.5.0': {
    singleton: '0xFf51A5898e281Db6DfC7855790607438dF2ca44b',
    proxyFactory: '0x14F2982D601c9458F93bd70B218933A6f8165e7b',
    multiSendCallOnly: '0xA83c336B20401Af773B6219BA5027174338D1836',
    multiSend: '0x218543288004CD07832472D464648173c77D7eB7',
  },
} as const

export const SAFE_GUARD_SLOT = '0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8' as const

export const safeAbi = parseAbi([
  'function setup(address[] owners, uint256 threshold, address to, bytes data, address fallbackHandler, address paymentToken, uint256 payment, address paymentReceiver)',
  'function execTransaction(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, bytes signatures) payable returns (bool)',
  'function getTransactionHash(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, uint256 nonce) view returns (bytes32)',
  'function nonce() view returns (uint256)',
  'function setGuard(address guard)',
  'function setModuleGuard(address guard)',
  'function enableModule(address module)',
  'function execTransactionFromModule(address to, uint256 value, bytes data, uint8 operation) returns (bool)',
  'function createProxyWithNonce(address singleton, bytes initializer, uint256 saltNonce) returns (address)',
  'function multiSend(bytes transactions) payable',
])

export const safeGuardAbi = parseAbi([
  'function checkTransaction(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, bytes signatures, address msgSender)',
  'function checkAfterExecution(bytes32 hash, bool success)',
  'function checkModuleTransaction(address to, uint256 value, bytes data, uint8 operation, address module) returns (bytes32)',
  'function checkAfterModuleExecution(bytes32 hash, bool success)',
  'function supportsInterface(bytes4 id) pure returns (bool)',
  'function isBatcher(bytes32 codehash) pure returns (bool)',
  'error Open(uint8 kind, address token, address spender, uint256 id)',
  'error Unparseable()',
  'error SelfCall()',
  'error DelegateCall()',
  'error GuardCall()',
])

export type SafeTx = { to: Address; value: bigint; data: Hex; operation: 0 | 1 }
export type SafeVerdict = { refused: 'delegatecall' | 'unparseable' | 'self-call' | 'guard-call' | null; keys: SealKey[] }

const MULTI_SEND = '0x8d80ff0a'
const MODULE_EXEC = new Set(['0x468721a7', '0x5229073f'])
const BATCHERS: Address[] = Object.values(SAFE).flatMap((v) => [v.multiSendCallOnly, v.multiSend])

export const encodeMultiSend = (calls: Call[]): Hex =>
  encodeFunctionData({
    abi: safeAbi,
    functionName: 'multiSend',
    args: [concatHex(calls.map((c) => encodePacked(['uint8', 'address', 'uint256', 'uint256', 'bytes'], [0, c.to, c.value ?? 0n, BigInt(size(c.data)), c.data])))],
  })

export function safeTx(calls: Call[], batcher: Address = SAFE['1.4.1'].multiSendCallOnly): SafeTx {
  if (calls.length === 1) return { to: calls[0].to, value: calls[0].value ?? 0n, data: calls[0].data, operation: 0 }
  return { to: batcher, value: 0n, data: encodeMultiSend(calls), operation: 1 }
}

export function decodeMultiSend(data: Hex, self: Address): { calls: Call[]; delegate: boolean } | null {
  const b = hexToBytes(data)
  const u = (o: number) => bytesToBigInt(b.subarray(o, o + 32))
  if (b.length < 0x44 || data.slice(0, 10).toLowerCase() !== MULTI_SEND || u(4) !== 0x20n) return null
  const len = u(0x24)
  if (len > BigInt(b.length - 0x44)) return null
  const end = 0x44 + Number(len)
  const calls: Call[] = []
  let delegate = false
  for (let j = 0x44; j < end; ) {
    if (end - j < 0x55) return null
    const dl = u(j + 0x35)
    if (dl > BigInt(end - j - 0x55)) return null
    const n = Number(dl)
    if (b[j] !== 0) delegate = true
    const to = bytesToHex(b.subarray(j + 1, j + 21))
    calls.push({ to: to === zeroAddress ? getAddress(self) : getAddress(to), value: u(j + 0x15), data: bytesToHex(b.subarray(j + 0x55, j + 0x55 + n)) })
    j += 0x55 + n
  }
  return { calls, delegate }
}

export function safeCheck(tx: SafeTx, safe: Address, opts: { permit2?: Address; batchers?: Address[]; guard?: Address } = {}): SafeVerdict {
  let calls: Call[]
  if (tx.operation === 0) calls = [{ to: tx.to, data: tx.data, value: tx.value }]
  else {
    if (tx.operation !== 1 || !(opts.batchers ?? BATCHERS).some((b) => isAddressEqual(b, tx.to))) return { refused: 'delegatecall', keys: [] }
    const d = decodeMultiSend(tx.data, safe)
    if (!d) return { refused: 'unparseable', keys: [] }
    if (d.delegate) return { refused: 'delegatecall', keys: [] }
    calls = d.calls
  }
  const keys: SealKey[] = []
  for (const c of calls) {
    if (isAddressEqual(c.to, opts.guard ?? CANONICAL.safeGuard)) return { refused: 'guard-call', keys: [] }
    if (isAddressEqual(c.to, safe) && MODULE_EXEC.has(c.data.slice(0, 10).toLowerCase())) return { refused: 'self-call', keys: [] }
    const k = classify(c.to, c.data, safe, opts.permit2 ?? PERMIT2)
    if (k.kind === KIND.MALFORMED) return { refused: 'unparseable', keys: [] }
    if (k.kind !== KIND.NONE) keys.push({ kind: k.kind, token: k.token, spender: k.spender, id: k.id })
  }
  return { refused: null, keys }
}
