// Use the same paths, in the same order, as the save actions. The cache
// service includes this list in the archive version. Each archive has its
// own destination, so another restore can download while tar is running.
export async function restore(env, stageTools, restoreCache) {
  const entries = [
    ['GHOSTTY', env.PROWL_GHOSTTY_CACHE_KEY, [
      'App/Frameworks/GhosttyKit.xcframework',
      'App/Resources/ghostty',
      'App/Resources/terminfo',
      '.ghostty_hash',
      '.ghostty_build_stamp',
    ]],
    ['SPM', env.PROWL_SPM_CACHE_KEY, ['~/Library/Caches/prowl-spm-cache/SourcePackages'], [
      `${env.SPM_CACHE_BASE}v3-`,
      `${env.SPM_CACHE_BASE}v1-`,
    ]],
    // Xcode can reuse the app and packages from another slice. It rebuilds
    // the tests when the file list changes.
    ['APP', env.PROWL_APP_CACHE_KEY, [env.PROWL_DERIVED_DATA_PATH], [
      `${env.APP_CACHE_PREFIX}slice-${env.PROWL_CI_TEST_SLICE ?? ''}-`,
      env.APP_CACHE_PREFIX,
      env.APP_CACHE_BASE,
    ]],
  ]
  if (stageTools) {
    entries.push(['WORKSPACE', env.WORKSPACE_KEY, [
      'Prowl.xcworkspace',
      'App/Prowl.xcodeproj',
      'Mirror/iOS/ProwlMirror-iOS.xcodeproj',
    ]])
    entries.push(['XCSIFT', env.PROWL_XCSIFT_CACHE_KEY, ['~/.local/bin/prowl-xcsift']])
    entries.push(['TOOLS', env.TOOLS_KEY, [
      'App/Resources/prowl-cli/prowl',
      'App/Resources/prowl-mirror-relay/prowl-mirror-relay',
    ]])
  } else {
    entries.push(['MISE', env.PROWL_MISE_CACHE_KEY, [
      '~/.local/bin/mise',
      '~/.local/share/mise/plugins',
      '~/.local/share/mise/installs/tuist',
      '~/.local/share/mise/installs/swiftlint',
      '~/.local/share/mise/installs/github-ldomaradzki-xcsift',
    ]])
  }
  const hits = await Promise.all(entries.map(async ([name, key, paths, prefixes = []]) => {
    const match = await restoreCache(paths, key, prefixes)
    return [name, match === key]
  }))
  return Object.fromEntries(hits)
}
