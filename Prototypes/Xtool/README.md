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
4. Download the xtool 2.0.0-beta.2 Linux AppImage for x86_64 and make it
   executable. Build a Darwin SDK with the same xtool version from your
   own Xcode 27.2 installation. Copy the SDK directory to your private VM.
   [xtool release](https://github.com/xtool-org/xtool/releases/tag/2.0.0-beta.2)

   ```sh
   xtool sdk build /Applications/Xcode.app /tmp/darwin.xtoolsdk --arch x86_64
   ```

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
