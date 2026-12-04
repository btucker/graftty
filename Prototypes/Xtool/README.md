# Compile GrafttyMobile on exe.dev

Use this prototype to check that GrafttyMobile compiles and links for arm64
iOS on a Linux VM. The project uses the app's Swift sources and the package's
Apple targets. It skips the Watch target, asset catalog, launch storyboard,
and Ghostty string catalog. Use Xcode for app packaging and Apple runtime
tests. See the [GrafttyMobile build instructions](../../Apps/GrafttyMobile/README.md).

## Prepare the inputs

1. Check out the branch on a Mac and on an x86_64 Linux VM with Docker. The
   proof used Ubuntu 24.04 with 2 vCPUs, 4 GiB RAM, and a 30 GB disk.
2. On the Mac, install XcodeGen and generate the compile project. Copy
   `Prototypes/Xtool/GrafttyMobile.xcodeproj` to the same path in the VM
   checkout. Regenerate it after adding or removing app source files.

   ```sh
   xcodegen generate --spec Prototypes/Xtool/project.yml
   ```

3. Put the matching GhosttyKit and Tailcat XCFrameworks and `ghostty.key` in
   the VM checkout's `.deps/`. Use the `native-deps` artifact from a CI run
   with matching dependency inputs, or prepare them on a Mac and copy the
   framework directories with symlinks followed.
   [Native dependency instructions](../../deps/README.md)

   When using the CI archive on Linux, exclude macOS metadata files so
   Clang sees only the public headers.

   ```sh
   mkdir -p .deps
   tar --exclude='._*' -xf /path/to/native-deps.tar -C .deps
   ```
4. Download the xtool 2.0.0-beta.2 Linux AppImage for x86_64 and make it
   executable. Build a Darwin SDK with the same xtool version from your
   own Xcode 27.2 installation. Copy the SDK directory to your private VM.
   [xtool release](https://github.com/xtool-org/xtool/releases/tag/2.0.0-beta.2)

   ```sh
   xtool sdk build /Applications/Xcode.app /tmp/xtool-sdk --arch x86_64
   ```

   Copy the generated `/tmp/xtool-sdk/darwin.xtoolsdk` directory. When using
   the downloaded Mac app directly, its CLI is `xtool.app/Contents/Resources/bin/xtool`.

## Build on the VM

From the root of the VM checkout, build the Docker image and run the compile
check. Use the paths to your VM's SDK and AppImage.

```sh
docker build --build-arg SWIFT_IMAGE="$(cat scripts/linux/SWIFT_IMAGE)" \
  --tag graftty-xtool Prototypes/Xtool
Prototypes/Xtool/build-ios.sh "$HOME/darwin.xtoolsdk" "$HOME/xtool"
```

Expect `Mach-O 64-bit arm64 executable` for the executable in
`Prototypes/Xtool/xtool/GrafttyMobile.app`. The compile check needs no Apple
signing credentials.

## Compare GitHub Actions build times

The compile benchmark stages its inputs ahead of time so Ubuntu can build
while Xcode is queued. Both benchmark branches must contain trusted code.
Build tools on Ubuntu can read the decrypted SDK. [Benchmark workflow](../../.github/workflows/xtool-benchmark.yml)

1. Set the Actions secret `XTOOL_BENCHMARK_SDK_KEY` to a temporary random
   high-entropy passphrase. Push the revision to benchmark to
   `graftty-linux-xtool-inputs`. Staging generates the Xcode project from
   that revision and stores it alongside a GPG-encrypted SDK for one day.
   The latest successful push CI run on `main` must still have its
   `native-deps` artifact.
2. Once staging passes, push to `graftty-linux-xtool` to start the timed run.
   An Ubuntu job selects the staged inputs, then GitHub schedules Ubuntu and
   Xcode independently. Both build the pushed commit using its package lockfile.
   The jobs check that the staged native dependencies and project file list
   still match, then time a Debug arm64 device build and a one-line edit.
   Use the workflow creation time and
   the timestamped build results to measure time to feedback. The job
   summaries report the build durations, including Swift package resolution.
3. Remove the temporary Actions secret and the encrypted SDK artifact from
   the staging run when the comparison finishes.

In one hosted comparison, the first verified device build took 4m 14s from
workflow creation on Ubuntu and 4m 41s on Xcode. Runner queues accounted for
3s and 18s respectively. [Paired run](https://github.com/btucker/graftty/actions/runs/47381945958)

The required iOS job builds test bundles, embeds the Watch app and runs
simulator tests. To estimate an end-to-end saving, compare that job's finish
time with the last independent CI job in the same run. When macOS finishes
later, speeding up the iOS build alone saves no time waiting for CI.

## Run portable Swift tests

Run the tests from a second checkout of the same branch. SwiftPM rewrites
`Package.resolved` for the Linux graph, which removes pins that the iOS check
uses. Reuse the Docker image and replace the filter to select other portable
tests. SwiftPM and the native build tools cache their outputs in a Docker
volume.

```sh
docker run --rm --init \
  --mount "type=bind,src=$PWD,dst=/workspace" --workdir /workspace \
  --mount type=volume,src=graftty-linux-swiftpm,dst=/swiftpm \
  --env GIT_CONFIG_COUNT=1 --env GIT_CONFIG_KEY_0=safe.directory \
  --env GIT_CONFIG_VALUE_0=/workspace \
  --env GRAFTTY_SWIFTPM_SHARED_DIR=/swiftpm --env GRAFTTY_DEPS_CACHE=/swiftpm/deps \
  graftty-xtool scripts/swiftpm test --no-parallel \
  --filter 'Watch(Inbox|Terminal|ConnectionAccess)Tests|RunnerTailcatLinkTests'
```
