// Loads the addon for this platform from prebuilds/, which `zig build node`
// builds in lib/. On Linux, the glibc build fails to load where there is only
// musl, so the musl build is tried next.
import { createRequire } from 'node:module'

const require = createRequire(import.meta.url)
const platform = `${process.platform}-${process.arch}`

/** The addon, or undefined where none loads. */
export let addon
/** Why the first build failed to load, if one did. */
export let loadError

for (const build of [platform, `${platform}-musl`]) {
  try {
    addon = require(`./prebuilds/${build}/clonefile.node`)
    break
  } catch (err) {
    loadError ??= err
  }
}
