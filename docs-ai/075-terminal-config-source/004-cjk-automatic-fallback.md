# 075.004 — Automatic CJK fallback on macOS

## Scope

Keep the configuration boundary in [003](003-cjk-font-fallback.md). When a mapping misses
a glyph or a user configures a Western family, Ghostty still has to find a fallback.
A face loaded for ∢ can supply Chinese text later in the same grid. Expanding the
Core Text query alone misses this case because the collection already has a match.

## Decision

Honor a mapping for the requested codepoint and the configured family list. Prefer
sans-serif faces for automatic CJK text, including when reusing faces. Let Core Text
choose according to the system language and retain a readable glyph when no sans-serif
face covers it. Keep the fallback size adjustment. Appending primary families changes
unrelated symbols and can change the cell width when a configured font is missing.

## Implementation

In [the fork patch](https://github.com/onevcat/ghostty/commit/d10d848d0ed51ed3d3db2d61941293520602a61f),
the resolver marks dynamically discovered and mapped faces when adding them to the
collection. The mark survives lazy loading. For automatic CJK text, a face without
Core Text's sans-serif class is deferred. The active override is checked separately
and configured families retain their priority. The ranges follow the union of
`cjkRanges` and `hangulRanges` in `GhosttyCJKFontFallback.swift`.

If the collection misses, try a system-selected sans-serif face. When ranking installed
faces, prefer coverage first, then sans-serif, then the existing score. Reuse an existing
match if only non-sans faces remain. The family can still vary with earlier text, for
example when Apple SD Gothic Neo loaded for Hangul also covers later Han characters.

## Verification

Compare `9811138fb` and `d10d848d0` on macOS 27.2 with Core Text. Use a fresh process
for each example in [#1235](https://github.com/onevcat/Prowl/issues/1235). With Fira
Code at 13 pt, Japanese preferences and no automatic maps:

| Input | Before | After |
| --- | --- | --- |
| A中文 | Hiragino Sans | Hiragino Sans |
| A가中文 | PCMyungjo for Hangul and Han | Apple SD Gothic Neo for both |
| A中文가中文 | PCMyungjo for Hangul | Apple SD Gothic Neo for Hangul, Han stays Hiragino Sans |
| AＡ，中文 | BIZ UDMincho after A | Hiragino Sans after A |
| A∢中文 | PCMyungjo for ∢ and Han | PCMyungjo for ∢, Hiragino Sans for Han |

The Japanese and Traditional Chinese maps missed ㈜, which switched from PCMyungjo to
Apple SD Gothic Neo. With the Korean map, ｟ switched from BIZ UDMincho to PingFang SC.
The exact families depend on the installed fonts and system language.

For a rendering check, create two GhosttyKit Metal surfaces in the same app with the
same font settings (Fira Code, 18 pt, 2×). Render A∢ in the first, then A, two spaces
and 中文漢字語 in the second. Compare the five Han cells with a fresh process that
renders only the second string. The old second surface matched the serif sample.
The patched surface matched the fresh process byte for byte. Explicit Hiragino Mincho
ProN and Maple Mono NF CN retained their original Han glyphs.

Run the fork regression tests from `ThirdParty/ghostty` on macOS:

```sh
zig build test -Demit-macos-app=false -Demit-xcframework=false -Dsentry=false -Dtest-filter='CJK fallback'
```

## Refs

- [Plan](000-plan.md)
- [Ghostty fork sync](../007-ghostty-embedding-integration/ghostty-fork-sync.md)
