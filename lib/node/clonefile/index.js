import { addon, loadError } from './addon.js'

export async function clone(src, dst) {
  if (typeof src !== 'string' || typeof dst !== 'string') {
    throw new TypeError('clone takes two paths, as strings')
  }
  if (!addon) {
    const err = new Error('OperationUnsupported', { cause: loadError })
    err.code = 'OperationUnsupported'
    throw err
  }
  return addon.clone(src, dst)
}
