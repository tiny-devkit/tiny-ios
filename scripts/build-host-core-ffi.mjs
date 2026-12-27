import fs from 'node:fs'
import fsp from 'node:fs/promises'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const scriptDir = path.dirname(fileURLToPath(import.meta.url))
const iosDir = path.resolve(scriptDir, '..')
const coreDir = process.env.TINY_CORE_DIR ? path.resolve(iosDir, process.env.TINY_CORE_DIR) : ''
if (!coreDir) {
  console.error('Set TINY_CORE_DIR=/path/to/tiny to build native/host-core-ffi.')
  process.exit(1)
}
const nativeDir = path.join(coreDir, 'native')
const requestedTargets = process.env.TINY_IOS_RUST_TARGETS
  ?? process.env.TINY_IOS_RUST_TARGET
  ?? 'aarch64-apple-ios-sim,aarch64-apple-ios'
const targets = requestedTargets.split(',').map((value) => value.trim()).filter(Boolean)
const vendorDir = path.join(iosDir, 'Vendor')
const bindingsDir = path.join(iosDir, 'Sources/TinyKit/HostCoreGenerated')
const headerDir = path.join(iosDir, 'Sources/tiny_host_core_ffiFFI/include')
const xcframeworkPath = path.join(iosDir, 'Vendor/TinyHostCoreFFI.xcframework')
const libraries = targets.map((target) => path.join(nativeDir, 'target', target, 'release', 'libtiny_host_core_ffi.a'))
const vendorLibraries = targets.map((target) => path.join(
  vendorDir,
  target.includes('sim') ? 'sim' : 'device',
  'libtiny_host_core_ffi.a',
))

function run(command, args, cwd) {
  const result = spawnSync(command, args, { cwd, stdio: 'inherit' })
  if (result.status !== 0) {
    throw new Error(`${command} ${args.join(' ')} failed`)
  }
}

console.log(`Building UniFFI HostCore for ${targets.join(', ')}...`)
for (const [index, target] of targets.entries()) {
  run('cargo', ['build', '-p', 'tiny-host-core-ffi', '--target', target, '--release'], nativeDir)
  if (!fs.existsSync(libraries[index])) {
    throw new Error(`Rust static library was not produced: ${libraries[index]}`)
  }
}

for (const [index, vendorLibrary] of vendorLibraries.entries()) {
  await fsp.mkdir(path.dirname(vendorLibrary), { recursive: true })
  await fsp.copyFile(libraries[index], vendorLibrary)
  console.log(`  ${targets[index]} -> ${path.relative(iosDir, vendorLibrary)}`)
}
await fsp.rm(xcframeworkPath, { recursive: true, force: true })
await fsp.mkdir(path.dirname(xcframeworkPath), { recursive: true })
const xcframeworkArgs = ['-create-xcframework']
for (const vendorLibrary of vendorLibraries) {
  xcframeworkArgs.push('-library', vendorLibrary)
}
xcframeworkArgs.push('-output', xcframeworkPath)
run('xcodebuild', xcframeworkArgs, iosDir)
console.log(`  xcframework -> ${path.relative(iosDir, xcframeworkPath)}`)
await fsp.mkdir(bindingsDir, { recursive: true })
await fsp.mkdir(headerDir, { recursive: true })
run(
  'cargo',
  [
    'run', '-p', 'tiny-host-core-ffi', '--features', 'cli', '--bin', 'uniffi-bindgen',
    '--', 'generate',
    '--library', libraries[0],
    '--language', 'swift',
    '--out-dir', bindingsDir,
  ],
  nativeDir,
)
await fsp.copyFile(
  path.join(bindingsDir, 'tiny_host_core_ffiFFI.h'),
  path.join(headerDir, 'tiny_host_core_ffiFFI.h'),
)
await fsp.copyFile(
  path.join(nativeDir, 'skyline-ffi/include/tiny_skyline_ffi.h'),
  path.join(headerDir, 'tiny_skyline_ffi.h'),
)
const umbrellaPath = path.join(headerDir, 'tiny_host_core_ffiFFI.h')
const umbrellaSource = await fsp.readFile(umbrellaPath, 'utf8')
if (!umbrellaSource.includes('#include "tiny_skyline_ffi.h"')) {
  await fsp.writeFile(umbrellaPath, `${umbrellaSource.trimEnd()}\n#include "tiny_skyline_ffi.h"\n`)
}
for (const generated of [
  'tiny_host_core_ffiFFI.h',
  'tiny_host_core_ffiFFI.modulemap',
  'module.modulemap',
]) {
  await fsp.rm(path.join(bindingsDir, generated), { force: true })
}
console.log('UniFFI Swift bindings generated in Sources/TinyKit/HostCoreGenerated')
