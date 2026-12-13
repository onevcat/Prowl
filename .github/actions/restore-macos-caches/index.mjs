import { restoreCache } from '@actions/cache'
import { exportVariable, getBooleanInput, info } from '@actions/core'
import { restore } from './restore.mjs'

const hits = await restore(process.env, getBooleanInput('stage-tools'), async (paths, key, prefixes) => {
  const start = Date.now()
  const match = await restoreCache(paths, key, prefixes)
  info(`${paths[0]} restored in ${((Date.now() - start) / 1000).toFixed(1)} s. Key = ${match ?? 'miss'}`)
  return match
})
for (const [name, hit] of Object.entries(hits)) {
  exportVariable(`PROWL_${name}_CACHE_HIT`, String(hit))
}
