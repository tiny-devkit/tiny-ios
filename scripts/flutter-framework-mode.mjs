import fs from 'node:fs'
import path from 'node:path'

/**
 * Point `ios/Vendor/Flutter/Active` at the framework variant matching the
 * build target: Debug has the simulator JIT `kernel_blob.bin`, Release has the
 * device AOT binary that can be launched outside Xcode/Flutter tooling.
 */
export function activateFlutterFrameworks(iosDir, mode) {
  const base = path.join(iosDir, 'Vendor/Flutter')
  const target = path.join(base, mode)
  if (!fs.existsSync(path.join(target, 'Flutter.xcframework'))) {
    throw new Error(
      `Flutter frameworks for ${mode} not found at ${target}. Run "pnpm ios:assets" first.`,
    )
  }
  const active = path.join(base, 'Active')
  fs.rmSync(active, { recursive: true, force: true })
  fs.symlinkSync(mode, active, 'dir')

  // Mirror active Flutter.xcframework into Vendor so standalone SwiftPM
  // builds and `pnpm ios:tinykit:test` resolve `import Flutter` cleanly.
  const vendorDir = path.join(iosDir, 'Vendor')
  fs.mkdirSync(vendorDir, { recursive: true })
  const rootFlutter = path.join(vendorDir, 'Flutter.xcframework')
  fs.rmSync(rootFlutter, { recursive: true, force: true })
  fs.symlinkSync('Flutter/Active/Flutter.xcframework', rootFlutter, 'dir')
  return active
}
