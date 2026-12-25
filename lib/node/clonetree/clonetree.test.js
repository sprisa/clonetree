#!/usr/bin/env node
// Tests the package with the addons that `zig build node` builds in lib/. Its
// temporary directories have to be on a filesystem that can clone. Where they
// cannot, tests that clone are skipped, unless CLONETREE_TEST_REQUIRE is set.
import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { afterEach, test } from 'node:test'
import { addon } from './addon.js'
import * as clonetree from './index.js'

const dirs = []
afterEach(() => {
  for (const dir of dirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true })
})

/**
 * A new project in the temporary directory, with README.md and subdirs * files
 * files in src, and a function for paths in it.
 */
function project(subdirs = 10, files = 20) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'clonetree-test-'))
  dirs.push(dir)
  fs.writeFileSync(path.join(dir, 'README.md'), 'readme')
  for (let d = 0; d < subdirs; d++) {
    fs.mkdirSync(path.join(dir, `src/sub-${d}`), { recursive: true })
    for (let f = 0; f < files; f++) fs.writeFileSync(path.join(dir, `src/sub-${d}/file-${d * files + f}`), `${d * files + f}`)
  }
  return (name = '') => path.join(dir, name)
}

/** Skips t, and returns false, if cloning does not work in the project. */
async function clones(t, p) {
  try {
    await clonetree.new(p(), 'probe')
    await clonetree.delete(p(), 'probe')
    return true
  } catch (err) {
    if (err.code !== 'OperationUnsupported' || process.env.CLONETREE_TEST_REQUIRE) throw err
    t.skip(`${p()} cannot clone`)
    return false
  }
}

test('the types have every error', () => {
  const types = fs.readFileSync(new URL('index.d.ts', import.meta.url), 'utf8')
  const names = addon.errorNames()
  assert.ok(names.length > 20, `only ${names.length} errors`)
  for (const name of names) assert.match(types, new RegExp(`\\| '${name}'`), `index.d.ts has no ${name}`)
})

test('creates, lists, measures and deletes', async (t) => {
  const p = project()
  if (!(await clones(t, p))) return

  const reports = []
  const created = await clonetree.new(p(), 'feature', { onProgress: (progress) => reports.push(progress) })
  const snapshot = { id: 'feature', path: p('clonetree/feature.clonetree') }
  assert.deepEqual(created.snapshot, snapshot)
  assert.equal(created.entries, 213) // 200 files, 10 + 1 directories, README.md and the root.
  assert.ok(created.size > 0)
  assert.equal(fs.readFileSync(p('clonetree/feature.clonetree/src/sub-3/file-63'), 'utf8'), '63')
  const last = reports.at(-1)
  assert.ok(last, 'no progress')
  assert.deepEqual([last.cloned, last.total], [created.entries, created.entries])
  assert.ok(['waiting', 'counting', 'cloning', 'checking', 'removing'].includes(last.phase), last.phase)

  assert.deepEqual(await clonetree.list(p()), [snapshot])

  const measured = []
  const infos = await clonetree.info(p(), { onProgress: (infos) => measured.push(infos) })
  assert.equal(infos.length, 1)
  assert.deepEqual(infos[0].snapshot, snapshot)
  assert.deepEqual([infos[0].state, infos[0].entries, infos[0].size], ['done', created.entries, created.size])
  assert.equal(typeof infos[0].privateSize, 'number')
  assert.ok(infos[0].elapsedMs >= 0)
  assert.deepEqual(measured.at(-1), infos)
  const sizes = await clonetree.info(p(), { sizeOnly: true })
  assert.equal(sizes[0].privateSize, null)

  let removed = 0
  await clonetree.delete(p(), 'feature', { onProgress: (n) => (removed = n) })
  assert.ok(removed >= created.entries, `removed ${removed} of ${created.entries}`)
  assert.ok(!fs.existsSync(snapshot.path))
  assert.deepEqual(await clonetree.list(p()), [])
})

test('finds what uses the most in a snapshot', async (t) => {
  const p = project()
  if (!(await clones(t, p))) return
  await clonetree.new(p(), 'x')
  await clonetree.new(p(), 'x', { dir: p('other') })
  for (const snapshot of ['clonetree/x.clonetree', 'other/x.clonetree']) {
    fs.mkdirSync(p(`${snapshot}/out`))
    for (let i = 0; i < 12; i++) fs.writeFileSync(p(`${snapshot}/out/${i}`), 'n'.repeat(256 << 10), { flush: true })
    fs.writeFileSync(p(`${snapshot}/README.md`), 'r'.repeat(1 << 20), { flush: true })
  }
  const { privateSize, entries } = await clonetree.usage(p(), 'x')
  assert.ok(privateSize >= 4 << 20)
  assert.deepEqual(entries, [
    { path: 'out', directory: true, privateSize: 3 << 20, missingSize: 3 << 20 },
    { path: 'README.md', directory: false, privateSize: 1 << 20, missingSize: 0 },
  ])
  // It is not known where the project is.
  const elsewhere = await clonetree.usage(p('other'), 'x')
  assert.deepEqual(elsewhere.entries.map((e) => e.missingSize), [null, null])
  await assert.rejects(clonetree.usage(p(), 'missing'), { code: 'FileNotFound' })
  await assert.rejects(clonetree.usage(p()), TypeError)
})

test('compacts', async (t) => {
  const p = project()
  if (!(await clones(t, p))) return
  await clonetree.new(p(), 'x')
  const copy = p('clonetree/x.clonetree/same')
  for (const file of [p('same'), copy]) fs.writeFileSync(file, 's'.repeat(1 << 20), { flush: true })
  const want = [{ id: 'x', files: 1, size: 1 << 20, entries: [{ path: 'same', directory: false, size: 1 << 20 }] }]
  assert.deepEqual(await clonetree.compact(p(), { dryRun: true }), want)
  assert.deepEqual(await clonetree.compact(p()), want)
  assert.deepEqual(await clonetree.compact(p()), [])
  assert.equal(fs.readFileSync(copy, 'utf8'), 's'.repeat(1 << 20))

  fs.mkdirSync(p('other/x.clonetree'), { recursive: true })
  await assert.rejects(clonetree.compact(p('other')), { code: 'OperationUnsupported' })
  await assert.rejects(clonetree.compact(p(), { dryRun: 1 }), TypeError)
})

test('creates in another directory', async (t) => {
  const p = project()
  if (!(await clones(t, p))) return
  const created = await clonetree.new(p(), 'x', { dir: p('elsewhere') })
  assert.equal(created.snapshot.path, p('elsewhere/x.clonetree'))
  assert.equal(created.addedSize === null || typeof created.addedSize === 'number', true)
  assert.ok(fs.existsSync(p('elsewhere/x.clonetree/README.md')))
  assert.deepEqual(await clonetree.list(p('elsewhere')), [created.snapshot])
})

test('cancels with an AbortSignal', async (t) => {
  const p = project()
  if (!(await clones(t, p))) return
  const reason = new Error('reason')
  const err = await clonetree.new(p(), 'x', { signal: AbortSignal.abort(reason) }).catch((e) => e)
  assert.equal(err.code, 'Canceled')
  assert.equal(err.cause, reason)
  assert.ok(!fs.existsSync(p('clonetree/x.clonetree')))

  // While it runs. This project is large enough that it is usually still
  // cloning at the first report, but it may finish before it sees the abort.
  // Either way, there is all of the snapshot or none of it.
  const big = project(40, 500)
  const controller = new AbortController()
  const result = await clonetree
    .new(big(), 'y', { signal: controller.signal, onProgress: () => controller.abort() })
    .catch((e) => e)
  allOrNothing(big('clonetree/y.clonetree'), result instanceof Error ? result : undefined)
  if (result instanceof Error) {
    assert.equal(result.code, 'Canceled')
    assert.equal(result.leftBehind, false)
  }
})

/** Checks that there is all of the snapshot, unless it failed with err. */
function allOrNothing(snapshot, err) {
  const complete = fs.existsSync(path.join(snapshot, 'src/sub-39/file-19999'))
  if (err) assert.ok(complete || !fs.existsSync(snapshot), `part of ${snapshot} is left`)
  else assert.ok(complete, `${snapshot} is incomplete`)
}

// It may have finished before it sees the throw, but the promise rejects with
// what it threw anyway.
test('a throwing callback cancels, and the promise rejects with what it threw', async (t) => {
  const p = project(40, 500)
  if (!(await clones(t, p))) return
  const stop = new Error('stop')
  let calls = 0
  const err = await clonetree
    .new(p(), 'x', {
      onProgress: () => {
        calls++
        throw stop
      },
    })
    .catch((e) => e)
  assert.equal(err, stop)
  assert.equal(calls, 1)
  allOrNothing(p('clonetree/x.clonetree'), err)
})

test('reports errors with their paths', async () => {
  const p = project(0, 0)
  const invalid = await clonetree.new(p(), 'not valid').catch((e) => e)
  assert.ok(invalid instanceof Error)
  assert.deepEqual([invalid.code, invalid.path, invalid.leftBehind], ['InvalidId', 'not valid', false])
  assert.equal(invalid.message, 'not valid: InvalidId')

  const missing = await clonetree.delete(p(), 'missing').catch((e) => e)
  assert.equal(missing.code, 'FileNotFound')
  assert.ok(missing.path.endsWith('missing.clonetree'), missing.message)

  assert.deepEqual(await clonetree.list(p('missing')), [])
  await assert.rejects(clonetree.list('a\0b'), { code: 'BadPathName' })
  await assert.rejects(clonetree.new(p(), 'a\0b'), { code: 'InvalidId' })
  await assert.rejects(clonetree.list(), TypeError)
  await assert.rejects(clonetree.new(p(), 'x', { onProgress: 1 }), TypeError)
  await assert.rejects(clonetree.info(p(), { signal: {} }), TypeError)
})

test('runs several at once, without blocking the event loop', async (t) => {
  const p = project()
  if (!(await clones(t, p))) return
  let ticks = 0
  const timer = setInterval(() => ticks++, 0)
  const created = await Promise.all([1, 2, 3, 4, 5, 6].map((i) => clonetree.new(p(), `s${i}`)))
  clearInterval(timer)
  assert.deepEqual(created.map((c) => c.entries), Array(6).fill(213))
  assert.equal((await clonetree.list(p())).length, 6)
  assert.ok(ticks > 0)
})
