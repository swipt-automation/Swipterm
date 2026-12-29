# Patched container runner

The DarwinWorker extension ships a patched `libdarwin_runner.dylib` in place of the one in
[SwiptermKit](https://github.com/swipt-automation/SwiptermKit). Without it, Xcode in a macOS container can't use the
signed-in Apple Account: `xcodebuild` reports "No Accounts".

`runner.patch` fixes:

- `KeychainService` failing to verify the code signature of its clients (error 100003).
- A crash in `_dyld_get_image_uuid` when `libsystem_trace` collects the state of guest code.

`make` builds the library before device builds. Before building in Xcode, run:

    sh ThirdParty/SwiptermKit/build.sh

The "Use Patched Runner" build phase then puts it into the extension. When the SwiptermKit package is updated, set the
same version in `build.sh` and run it again.
