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
import { clone } from './index.js'

const dirs = []
afterEach(() => {
  for (const dir of dirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true })
})

/** A new temporary directory, and a function for paths in it. */
function tempDir() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'clonefile-test-'))
  dirs.push(dir)
  return (name = '') => path.join(dir, name)
}

/** Skips t, and returns false, if cloning does not work in dir. */
async function clones(t, dir) {
  fs.writeFileSync(dir('probe'), 'probe')
  try {
    await clone(dir('probe'), dir('probe-clone'))
    return true
  } catch (err) {
    if (err.code !== 'OperationUnsupported' || process.env.CLONETREE_TEST_REQUIRE) throw err
    t.skip(`${dir()} cannot clone`)
    return false
  }
}

test('the types have every error', () => {
  const types = fs.readFileSync(new URL('index.d.ts', import.meta.url), 'utf8')
  const names = addon.errorNames()
  assert.ok(names.length > 20, `only ${names.length} errors`)
  for (const name of names) assert.match(types, new RegExp(`\\| '${name}'`), `index.d.ts has no ${name}`)
})

test('clones a file', async (t) => {
  const dir = tempDir()
  if (!(await clones(t, dir))) return
  fs.writeFileSync(dir('file'), 'data')
  assert.equal(await clone(dir('file'), dir('copy')), undefined)
  assert.equal(fs.readFileSync(dir('copy'), 'utf8'), 'data')
  fs.writeFileSync(dir('copy'), 'changed')
  assert.equal(fs.readFileSync(dir('file'), 'utf8'), 'data')
})

test('clones a directory', async (t) => {
  const dir = tempDir()
  if (!(await clones(t, dir))) return
  fs.mkdirSync(dir('src/sub'), { recursive: true })
  fs.writeFileSync(dir('src/sub/file'), 'nested')
  fs.symlinkSync('sub/file', dir('src/link'))
  await clone(dir('src'), dir('copy'))
  assert.equal(fs.readFileSync(dir('copy/sub/file'), 'utf8'), 'nested')
  assert.equal(fs.readlinkSync(dir('copy/link')), 'sub/file')
})

test('never replaces anything', async (t) => {
  const dir = tempDir()
  if (!(await clones(t, dir))) return
  fs.writeFileSync(dir('file'), 'data')
  fs.writeFileSync(dir('existing'), 'keep')
  await assert.rejects(clone(dir('file'), dir('existing')), { code: 'PathAlreadyExists' })
  assert.equal(fs.readFileSync(dir('existing'), 'utf8'), 'keep')
})

test('clones many at once, without blocking the event loop', async (t) => {
  const dir = tempDir()
  if (!(await clones(t, dir))) return
  fs.mkdirSync(dir('src'))
  for (let i = 0; i < 200; i++) fs.writeFileSync(dir(`src/${i}`), `${i}`)
  let ticks = 0
  const timer = setInterval(() => ticks++, 0)
  await Promise.all(Array.from({ length: 8 }, (_, i) => clone(dir('src'), dir(`copy${i}`))))
  clearInterval(timer)
  for (let i = 0; i < 8; i++) assert.equal(fs.readFileSync(dir(`copy${i}/199`), 'utf8'), '199')
  assert.ok(ticks > 0)
})

test('reports errors', async () => {
  const dir = tempDir()
  const err = await clone(dir('missing'), dir('copy')).catch((e) => e)
  assert.ok(err instanceof Error)
  assert.equal(err.code, 'FileNotFound')
  assert.equal(err.message, 'FileNotFound')
  await assert.rejects(clone('a\0b', dir('copy')), { code: 'BadPathName' })
  await assert.rejects(clone(dir('missing')), TypeError)
})
