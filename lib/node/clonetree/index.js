import { addon, loadError } from './addon.js'

export { newSnapshot as new, deleteSnapshot as delete }

async function newSnapshot(project, id, { dir, onProgress, signal } = {}) {
  check({ project, id }, 'string')
  check({ dir }, 'string', true)
  check({ onProgress }, 'function', true)
  const created = await run(signal, (cancel) => addon.new(project, id, dir, onProgress, cancel))
  const path = join(dir ?? join(project, 'clonetree'), `${id}.clonetree`)
  return { snapshot: { id, path }, ...created }
}

export async function list(dir) {
  check({ dir }, 'string')
  return run(undefined, () => addon.list(dir))
}

export async function usage(dir, id) {
  check({ dir, id }, 'string')
  return run(undefined, () => addon.usage(dir, id))
}

export async function compact(dir, { dryRun = false } = {}) {
  check({ dir }, 'string')
  check({ dryRun }, 'boolean')
  return run(undefined, () => addon.compact(dir, dryRun))
}

export async function info(dir, { sizeOnly = false, onProgress, signal } = {}) {
  check({ dir }, 'string')
  check({ sizeOnly }, 'boolean')
  check({ onProgress }, 'function', true)
  return run(signal, (cancel) => addon.info(dir, sizeOnly, onProgress, cancel))
}

async function deleteSnapshot(dir, id, { onProgress, signal } = {}) {
  check({ dir, id }, 'string')
  check({ onProgress }, 'function', true)
  await run(signal, (cancel) => addon.delete(dir, id, onProgress, cancel))
}

/**
 * Runs start with a cancel flag: a byte that the addon checks while it runs,
 * set to 1 once signal aborts, or by the addon if the progress callback throws.
 */
async function run(signal, start) {
  if (signal !== undefined && !(signal instanceof AbortSignal)) {
    throw new TypeError('signal must be an AbortSignal')
  }
  if (!addon) {
    const err = new Error('OperationUnsupported', { cause: loadError })
    err.code = 'OperationUnsupported'
    err.leftBehind = false
    throw err
  }
  const cancel = new Uint8Array(new SharedArrayBuffer(1))
  if (!signal) return start(cancel)
  const abort = () => Atomics.store(cancel, 0, 1)
  if (signal.aborted) abort()
  else signal.addEventListener('abort', abort, { once: true })
  try {
    return await start(cancel)
  } catch (err) {
    if (err?.code === 'Canceled' && signal.aborted) err.cause ??= signal.reason
    throw err
  } finally {
    signal.removeEventListener('abort', abort)
  }
}

function check(values, type, optional = false) {
  for (const [name, value] of Object.entries(values)) {
    if (typeof value !== type && !(optional && value === undefined)) {
      throw new TypeError(`${name} must be a ${type}`)
    }
  }
}

/** Joins as the paths that list returns do, which start with the directory given. */
function join(dir, name) {
  return dir.endsWith('/') ? dir + name : `${dir}/${name}`
}
