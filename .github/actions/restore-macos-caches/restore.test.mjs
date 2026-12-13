import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
import { restore } from './restore.mjs'

const env = {
  PROWL_DERIVED_DATA_PATH: '/mac/derived',
  PROWL_GHOSTTY_CACHE_KEY: 'ghostty',
  PROWL_MISE_CACHE_KEY: 'tools',
  SPM_CACHE_BASE: 'mac-spm-',
  PROWL_SPM_CACHE_KEY: 'spm-lock',
  PROWL_APP_CACHE_KEY: 'app-project-slice-0-hash',
  APP_CACHE_PREFIX: 'app-project-',
  APP_CACHE_BASE: 'app-',
  PROWL_CI_TEST_SLICE: '0',
  TOOLS_KEY: 'binary-key',
}

test('start independent restores together and distinguish fallbacks from exact hits', async () => {
  const calls = new Map()
  let release
  const gate = new Promise(resolve => { release = resolve })
  const result = restore(env, true, async (paths, key, prefixes) => {
    calls.set(key, { paths, prefixes })
    await gate
    if (key === 'spm-lock') return undefined
    if (key === env.PROWL_APP_CACHE_KEY) return 'app-project-slice-0-earlier'
    return key
  })
  assert.equal(calls.size, 5)
  release()
  assert.deepEqual(calls.get(env.PROWL_APP_CACHE_KEY), {
    paths: ['/mac/derived'],
    prefixes: ['app-project-slice-0-', 'app-project-', 'app-'],
  })
  assert.deepEqual(calls.get('spm-lock').prefixes, ['mac-spm-v3-', 'mac-spm-v1-'])
  assert.deepEqual(calls.get('binary-key').prefixes, [])
  assert.deepEqual(calls.get('ghostty').prefixes, [])
  const mise = readFileSync(new URL('../setup-mise/action.yml', import.meta.url), 'utf8')
  assert.deepEqual(calls.get('tools').paths, Array.from(mise.matchAll(/^ +(~\/\S+)$/gm), match => match[1]))
  const paths = [...calls.values()].flatMap(call => call.paths)
  assert.equal(new Set(paths).size, paths.length)
  assert.deepEqual(await result, { MISE: true, GHOSTTY: true, SPM: false, APP: false, TOOLS: true })
})

test('do not stage binaries for a two-revision comparison', async () => {
  const result = await restore(env, false, async (_, key) => key)
  assert.deepEqual(result, { MISE: true, GHOSTTY: true, SPM: true, APP: true })
})

test('do not use a similar executable key or hide a failed restore', async () => {
  const result = await restore(env, true, async (_, key) => key + '-old')
  assert.equal(result.TOOLS, false)
  await assert.rejects(restore(env, true, async () => { throw new Error('invalid key') }), /invalid key/)
})
