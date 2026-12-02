import { concatHex, getContractAddress, size, toHex, type Address, type Hex } from 'viem'
import { CANONICAL, CREATE2_DEPLOYER, MODE } from './constants.js'
import type { FrameSpec } from './types.js'

export const CPSB = 1_530n
export const NEW_ACCOUNT_STATE = 183_600n
export const MAX_VERIFY_STATE_GAS = 500_000n
export const DEPLOY_LIMITS = { execution: 50_000n, state: 300_000n }

const ZERO_SALT: Hex = `0x${'00'.repeat(32)}`

export function cloneCode(impl: Address, owner: Address): Hex {
  return concatHex(['0x363d3d373d3d3d363d73', impl, '0x5af43d82803e903d91602b57fd5bf3', owner])
}

export function accountClone(owner: Address, opts: { impl?: Address; salt?: Hex } = {}): { address: Address; initCode: Hex; deploy: FrameSpec } {
  const code = cloneCode(opts.impl ?? CANONICAL.accountImpl, owner)
  const initCode = concatHex(['0x61', toHex(size(code), { size: 2 }), '0x80600a3d393df3', code])
  const salt = opts.salt ?? ZERO_SALT
  const address = getContractAddress({ opcode: 'CREATE2', from: CREATE2_DEPLOYER, salt, bytecode: initCode })
  if (NEW_ACCOUNT_STATE + CPSB * BigInt(size(code)) > DEPLOY_LIMITS.state) throw new Error('clone does not fit the deploy budget')
  return {
    address,
    initCode,
    deploy: { mode: MODE.DEFAULT, flags: 0, target: CREATE2_DEPLOYER, value: 0n, data: concatHex([salt, initCode]), label: 'deploy account', limits: DEPLOY_LIMITS },
  }
}
