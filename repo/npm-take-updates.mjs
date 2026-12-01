// Takes in-range npm updates for Invoke-DependencyCheck.ps1 -Update, so `npm install` can resolve
// them: each package's range in package.json rises to the new version, keeping its ^, ~ or exact
// form, and the lockfile forgets the package's family, with that part of node_modules.
//
// Only a plain range rises: ^X.Y.Z, ~X.Y.Z or X.Y.Z, alone or as the range of an npm: alias
// (npm:vue@^2.7.0 becomes npm:vue@^2.7.16, still fetching vue). Any other range, such as
// >=1.2 <2, 1.x, * or a || b, is left as it is and named on stderr, and its package's lockfile
// entries stay, so nothing the range doesn't say is guessed.
//
// A family is the package and the packages of its scope tied to it by an exact version, either
// way and through each other. Tiptap's packages pin each other exactly through peer dependencies,
// so all of @tiptap/ moves together, where moving some alone leaves two copies of @tiptap/core.
// The @types/ packages name each other by range and are released one by one, so @types/node
// moves alone. The family stays that narrow because npm install doesn't always resolve a dropped
// entry again when only a package it kept needs it: dropping all of @types/ would lose
// @eslint/core's @types/json-schema from the lockfile, and npm ci would then refuse it.
//
// Only entries under the folder's own node_modules/ are dropped: a key such as
// ../shared/lint/web/node_modules/eslint belongs to a package linked from outside the folder.
//
//   node npm-take-updates.mjs <folder> <name>@<version> ...
import { readFileSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const [dir, ...specs] = process.argv.slice(2)
const updates = specs.map((spec) => {
  const at = spec.lastIndexOf('@')
  return { name: spec.slice(0, at), version: spec.slice(at + 1) }
})

// One version, as a plain range and an exact pin both write it.
const version = String.raw`v?\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?`
const plainRange = new RegExp(`^([\\^~]?)${version}$`)
const exactRange = new RegExp(`^=?${version}$`)
// npm:<package>@<range>, the package scoped or not.
const aliasRange = /^(npm:(?:@[^/@\s]+\/)?[^/@\s]+@)(.*)$/

/** The range raised to `to`, keeping its form and any alias, or null when it isn't plain. */
const raise = (range, to) => {
  const [, alias = '', inner = range] = aliasRange.exec(range) ?? []
  const plain = plainRange.exec(inner.trim())
  return plain ? `${alias}${plain[1]}${to}` : null
}

const pkgPath = join(dir, 'package.json')
const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'))
const seeds = new Set()
const unread = []
let raisedCount = 0
for (const { name, version: to } of updates) {
  let named = false
  let raised = false
  for (const section of ['dependencies', 'devDependencies', 'optionalDependencies']) {
    const range = pkg[section]?.[name]
    if (range === undefined) continue
    named = true
    const next = typeof range === 'string' ? raise(range, to) : null
    if (next === null) {
      unread.push(`${name} ${JSON.stringify(range)} (${section})`)
      continue
    }
    pkg[section][name] = next
    raised = true
    raisedCount++
  }
  // A package package.json doesn't name has no range to raise; its entries still go, so npm
  // resolves it again.
  if (raised || !named) seeds.add(name)
}
writeFileSync(pkgPath, `${JSON.stringify(pkg, null, 2)}\n`)
if (unread.length) {
  console.error(
    `${dir}: left ${unread.join(', ')} as written: only ^X.Y.Z, ~X.Y.Z and X.Y.Z, alone or in an npm: alias, are raised`,
  )
}

const lockPath = join(dir, 'package-lock.json')
const lock = JSON.parse(readFileSync(lockPath, 'utf8'))
const marker = 'node_modules/'
const nameOf = (key) => key.slice(key.lastIndexOf(marker) + marker.length)
const scopeOf = (name) => (name.startsWith('@') ? name.split('/')[0] : '')
// A range that names one version, as the members of a family name each other.
const isExact = (range) => typeof range === 'string' && exactRange.test(range.trim())

// The installed packages, every copy of each, and for each name the scope-mates it is tied to by
// an exact version, whichever of the two names the other.
const keys = Object.keys(lock.packages).filter((key) => key.startsWith(marker))
const ties = new Map()
const tie = (from, to) => {
  if (!ties.has(from)) ties.set(from, new Set())
  ties.get(from).add(to)
}
for (const key of keys) {
  const name = nameOf(key)
  const scope = scopeOf(name)
  if (!scope) continue
  for (const section of ['dependencies', 'optionalDependencies', 'peerDependencies']) {
    for (const [dep, range] of Object.entries(lock.packages[key][section] ?? {})) {
      if (scopeOf(dep) !== scope || !isExact(range)) continue
      tie(name, dep)
      tie(dep, name)
    }
  }
}

const family = new Set(seeds)
const queue = [...family]
while (queue.length) {
  for (const next of ties.get(queue.pop()) ?? []) {
    if (family.has(next)) continue
    family.add(next)
    queue.push(next)
  }
}

const dropped = keys.filter((key) => family.has(nameOf(key)))
for (const key of dropped) {
  delete lock.packages[key]
  rmSync(join(dir, key), { recursive: true, force: true })
}
writeFileSync(lockPath, `${JSON.stringify(lock, null, 2)}\n`)
const names = [...new Set(dropped.map(nameOf))].sort()
console.log(
  `${dir}: ${raisedCount} range(s) raised; lockfile entries for ${names.join(', ') || 'nothing'} dropped`,
)
