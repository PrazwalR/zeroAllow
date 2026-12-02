import { concatHex, encodeFunctionData, formatEther, keccak256, maxUint256, parseAbi, parseEther, toHex, zeroAddress, type Address } from 'viem'
import { PERMIT2, accountAbi, accountClone, compile, erc20Abi, prepare, specExample, type Call } from '../packages/core/src/index.js'
import { addr, deploy, fund, hegota, keys, pub, send, table, wallet } from './lib.js'
import { setup } from './setup.js'

const d = await setup()
const impl = await deploy('accountImpl', 'ZeroAllowAccount.sol', [zeroAddress, d.ops, d.seal, PERMIT2])
const ownerKey = keccak256(concatHex([keys.deployer, toHex('clone-owner')]))
const owner = addr(ownerKey)
const c = accountClone(owner, { impl, salt: keccak256(toHex(`m8-${Date.now()}`)) })
const routerAbi = parseAbi(['function swapExactIn(address,address,uint256,uint256,address) returns (uint256)', 'function multicall(address target, bytes data) returns (bytes)'])
const dapp = (who: Address): Call[] => [
  { to: d.usdc, data: encodeFunctionData({ abi: erc20Abi, functionName: 'approve', args: [d.router, maxUint256] }) },
  { to: d.router, data: encodeFunctionData({ abi: routerAbi, functionName: 'swapExactIn', args: [d.usdc, d.weth, parseEther('100'), 0n, who] }) },
]
const allowance = () => pub.readContract({ address: d.usdc, abi: erc20Abi, functionName: 'allowance', args: [c.address, d.router] })
const usdc = () => pub.readContract({ address: d.usdc, abi: erc20Abi, functionName: 'balanceOf', args: [c.address] })
const codeSize = async () => (((await pub.getCode({ address: c.address })) ?? '0x').length - 2) / 2

console.log(`\nnew user, owner ${owner}: zeroallow account ${c.address} (65-byte proxy to ${impl}), no code yet`)
await fund(c.address)
await wallet(keys.deployer).writeContract({ address: d.usdc, abi: parseAbi(['function mint(address,uint256)']), functionName: 'mint', args: [c.address, parseEther('1000')], chain: hegota }).then((hash) => pub.waitForTransactionReceipt({ hash, timeout: 600_000 }))

console.log('\nfirst transaction as spec Example 2 (deploy, verify, atomic approve(router, max), swap)')
const leaky = specExample({ calls: dapp(c.address), account: 'zeroallow', deploy: c.deploy })
const r0 = await send({ sender: c.address, signerKey: ownerKey, frames: leaky, dryRun: true })
console.log(`   simulate: valid=${r0.sim.valid} ${r0.sim.violation ?? r0.sim.executionError ?? ''}; never broadcast, code size still ${await codeSize()}`)

console.log('\nfirst transaction compiled by zeroallow with the deploy frame')
const prepared = await prepare(pub, { sender: c.address, seal: d.seal, permit2: PERMIT2, account: 'zeroallow', deploy: c.deploy, calls: dapp(c.address) })
const { frames } = compile(prepared)
const r1 = await send({ sender: c.address, signerKey: ownerKey, frames })
table(frames, r1.receipt?.frameReceipts.map((f) => `${f.status} gas=${f.gasUsed}`))
const who = await pub.readContract({ address: c.address, abi: accountAbi, functionName: 'owner' })
console.log(`   tx ${r1.hash}`)
console.log(`   code size ${await codeSize()}, owner() ${who}, allowance left ${formatEther(await allowance())}, USDC ${formatEther(await usdc())}`)

console.log('\nsecond transaction from the deployed account, no deploy frame')
const p2 = await prepare(pub, { sender: c.address, seal: d.seal, permit2: PERMIT2, account: 'zeroallow', calls: dapp(c.address) })
const f2 = compile(p2).frames
const r2 = await send({ sender: c.address, signerKey: ownerKey, frames: f2 })
table(f2, r2.receipt?.frameReceipts.map((f) => `${f.status} gas=${f.gasUsed}`))
console.log(`   tx ${r2.hash}, allowance left ${formatEther(await allowance())}`)

try {
  await pub.simulateContract({ account: addr(keys.attacker), address: d.router, abi: routerAbi, functionName: 'multicall', args: [d.usdc, encodeFunctionData({ abi: erc20Abi, functionName: 'transferFrom', args: [c.address, addr(keys.attacker), 1n] })] })
  console.log('   exploit: would succeed')
} catch {
  console.log(`   exploit: reverts, keeps ${formatEther(await usdc())} USDC`)
}
