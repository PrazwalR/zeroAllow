import { readFileSync } from 'node:fs'
import { concatHex, decodeErrorResult, encodeFunctionData, encodePacked, formatEther, getAddress, getContractAddress, keccak256, maxUint256, pad, parseAbi, parseEther, zeroAddress, type Address, type Hex } from 'viem'
import { PERMIT2, SAFE_GUARD_SLOT, compileCalls, erc20Abi, safeAbi, safeCheck, safeGuardAbi, safeTx, type Call, type SafeTx } from '../packages/core/src/index.js'
import { addr, deploy, deployRaw, hegota, keys, pub, wallet } from './lib.js'
import { setup } from './setup.js'

const d = await setup()
const me = addr(keys.deployer)
const attacker = addr(keys.attacker)
const w = wallet(keys.deployer)
const code = JSON.parse(readFileSync(new URL('../vectors/safe.json', import.meta.url), 'utf8')).v141
const singleton = await deployRaw('safe 1.4.1', code.safe)
const factory = await deployRaw('proxyFactory', code.proxyFactory)
const multiSend = await deployRaw('multiSendCO', code.multiSendCallOnly)
const guard = await deploy('safeGuard', 'ZeroAllowSafeGuard.sol', [d.seal, PERMIT2])

const factoryAbi = parseAbi(['function proxyCreationCode() pure returns (bytes)'])
const routerAbi = parseAbi(['function swapExactIn(address,address,uint256,uint256,address) returns (uint256)', 'function multicall(address target, bytes data) returns (bytes)'])
const sig = concatHex([pad(me), pad('0x00'), '0x01'])
const exec = (tx: SafeTx) => encodeFunctionData({ abi: safeAbi, functionName: 'execTransaction', args: [tx.to, tx.value, tx.data, tx.operation, 0n, 0n, 0n, zeroAddress, zeroAddress, sig] })
const usdc = (o: Address) => pub.readContract({ address: d.usdc, abi: erc20Abi, functionName: 'balanceOf', args: [o] })
const allowance = (o: Address) => pub.readContract({ address: d.usdc, abi: erc20Abi, functionName: 'allowance', args: [o, d.router] })
const steal = (v: Address, amt: bigint) => encodeFunctionData({ abi: routerAbi, functionName: 'multicall', args: [d.usdc, encodeFunctionData({ abi: erc20Abi, functionName: 'transferFrom', args: [v, attacker, amt] })] })
const sendTx = async (to: Address, data: Hex, gas?: bigint, by = w) => {
  const hash = await by.sendTransaction({ to, data, chain: hegota, ...(gas ? { gas } : {}) })
  return { hash, r: await pub.waitForTransactionReceipt({ hash, timeout: 600_000 }) }
}
const why = (e: unknown) => {
  const raw = (e as { walk?: (f: (x: unknown) => boolean) => unknown }).walk?.((x) => typeof (x as { data?: unknown }).data === 'string') as { data?: Hex } | undefined
  try {
    const err = decodeErrorResult({ abi: safeGuardAbi, data: raw!.data! })
    return `${err.errorName}(${err.args?.map(String).join(', ') ?? ''})`
  } catch {
    return 'reverted'
  }
}

async function makeSafe(nonce: bigint): Promise<Address> {
  const init = encodeFunctionData({ abi: safeAbi, functionName: 'setup', args: [[me], 1n, zeroAddress, '0x', zeroAddress, zeroAddress, 0n, zeroAddress] })
  const creation = await pub.readContract({ address: factory, abi: factoryAbi, functionName: 'proxyCreationCode' })
  const salt = keccak256(encodePacked(['bytes32', 'uint256'], [keccak256(init), nonce]))
  const at = getContractAddress({ opcode: 'CREATE2', from: factory, salt, bytecode: concatHex([creation, pad(singleton)]) })
  if (!(await pub.getCode({ address: at }))) {
    const { r } = await sendTx(factory, encodeFunctionData({ abi: safeAbi, functionName: 'createProxyWithNonce', args: [singleton, init, nonce] }))
    if (r.status !== 'success') throw new Error('safe proxy failed')
  }
  const bal = await usdc(at)
  if (bal < parseEther('1000')) await sendTx(d.usdc, encodeFunctionData({ abi: parseAbi(['function mint(address,uint256)']), functionName: 'mint', args: [at, parseEther('1000') - bal] }))
  return at
}

const guarded = await makeSafe(1n)
const plain = await makeSafe(2n)
if (getAddress(`0x${(await pub.getStorageAt({ address: guarded, slot: SAFE_GUARD_SLOT }))!.slice(26)}`) !== guard) {
  const { hash } = await sendTx(guarded, exec(safeTx([{ to: guarded, data: encodeFunctionData({ abi: safeAbi, functionName: 'setGuard', args: [guard] }) }])))
  console.log(`  setGuard(ZeroAllowSafeGuard)  tx ${hash}`)
}

const dapp = (who: Address): Call[] => [
  { to: d.usdc, data: encodeFunctionData({ abi: erc20Abi, functionName: 'approve', args: [d.router, maxUint256] }) },
  { to: d.router, data: encodeFunctionData({ abi: routerAbi, functionName: 'swapExactIn', args: [d.usdc, d.weth, parseEther('10'), 0n, who] }) },
]

console.log(`\n=== Safe 1.4.1 ${plain} without a guard (real Safe bytecode, MultiSendCallOnly ${multiSend})`)
const open = await sendTx(plain, exec(safeTx(dapp(plain), multiSend)))
console.log(`   dApp batch: ${open.r.status}, allowance left ${(await allowance(plain)) === maxUint256 ? 'max' : formatEther(await allowance(plain))}  tx ${open.hash}`)
const loot = await usdc(plain)
const drain = await sendTx(d.router, steal(plain, loot), 250_000n, wallet(keys.attacker))
console.log(`   exploit: ${drain.r.status}, drained ${formatEther(loot)} USDC  tx ${drain.hash}`)

console.log(`\n=== Safe 1.4.1 ${guarded} with ZeroAllowSafeGuard ${guard}`)
const leaky = safeTx(dapp(guarded), multiSend)
console.log(`   safeCheck: ${safeCheck(leaky, guarded, { batchers: [multiSend] }).keys.length} grant to close`)
try {
  await pub.call({ account: me, to: guarded, data: exec(leaky) })
} catch (e) {
  console.log(`   dApp batch simulated: ${why(e)}`)
}
const leak = await sendTx(guarded, exec(leaky), 500_000n)
console.log(`   sent anyway: ${leak.r.status}  tx ${leak.hash}`)
try {
  await pub.call({ account: me, to: guarded, data: exec({ to: d.router, value: 0n, data: '0x', operation: 1 }) })
} catch (e) {
  console.log(`   delegatecall to the router simulated: ${why(e)}`)
}
const { calls } = compileCalls({ sender: guarded, seal: d.seal, permit2: PERMIT2, calls: dapp(guarded) })
const ok = await sendTx(guarded, exec(safeTx(calls, multiSend)))
console.log(`   compiled by zeroallow: ${ok.r.status}, gas ${ok.r.gasUsed}, allowance left ${formatEther(await allowance(guarded))}  tx ${ok.hash}`)
try {
  await pub.call({ account: attacker, to: d.router, data: steal(guarded, 1n) })
  console.log('   exploit: would succeed')
} catch {
  console.log(`   exploit: reverts, keeps ${formatEther(await usdc(guarded))} USDC`)
}
