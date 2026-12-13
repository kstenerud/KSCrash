# Samples CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with the Sample app in this directory.

## Prerequisites
- Mise installed: `curl https://mise.run | sh` or follow [mise installation guide](https://mise.jdx.dev/getting-started.html)
- Xcode 26 or later

## Version Management
This project uses Mise to pin the Tuist version for consistency across development and CI environments.

- **Tuist version**: Defined in `../.mise.toml` 
- **Install tools**: `mise install` (installs Tuist version from config)
- **Trust config**: `mise trust` (required once for security)
- **Run Tuist**: `mise exec -- tuist <command>` or activate mise in your shell

## Sample App Workflow
1. Install tools: `mise install`
2. Trust config: `mise trust` (first time only)
3. Generate project: `mise exec -- tuist generate`
4. Open workspace: `open KSCrashSamples.xcworkspace`
5. Build and run the Sample scheme in Xcode

## Building Sample App

### Using Tuist (via Mise)
```bash
# Install and trust tools first
mise install
mise trust

# Generate the project first (if not already done)
mise exec -- tuist generate

# Build the Sample scheme for iOS
mise exec -- tuist build Sample --platform ios

# Build with specific configuration
mise exec -- tuist build Sample --platform ios --configuration Debug
```

### Using Tuist (if activated in shell)
```bash
# Add to your shell profile (~/.zshrc, ~/.bashrc)
eval "$(mise activate zsh)"  # or bash/fish

# Then use tuist directly
tuist generate
tuist build Sample --platform ios
```

### Using xcodebuild
```bash
# Build the Sample scheme for iOS Simulator
xcodebuild -scheme Sample -sdk iphonesimulator

# Build with specific device
xcodebuild -scheme Sample -destination 'platform=iOS Simulator,name=iPhone 15'
```

## Integration Tests

The integration tests run on the Mac whatever platform they test. They launch the Sample app
themselves (a child process on macOS, `simctl` on a simulator), crash it on purpose, relaunch it
to send the report, and check what arrives. XCTest never launches or watches the app. On a
simulator platform they create a fresh simulator for the run and delete it afterwards. It is set
up before the first test starts (`IntegrationTestsSetup`, the bundle's principal class), and has
the background jobs that load a new device (media analysis, Siri, Health and others, listed in
`SimulatorDevice.busyJobs`) disabled and stopped.

### Running Integration Tests
CI (`.github/workflows/integration-tests.yml`) is the reference. Locally, from `Samples/`:
```bash
mise exec -- tuist generate --no-open

# Simulator platforms only: build the app for that simulator (tests look for it in the
# same derived data). Use the tvOS, watchOS or visionOS Simulator destination to match.
xcodebuild build -workspace KSCrashSamples.xcworkspace -scheme Sample -configuration Release \
    -destination 'generic/platform=iOS Simulator'

# The tests always run on macOS; KSCRASH_IT_PLATFORM (required) names the platform they drive.
TEST_RUNNER_KSCRASH_IT_PLATFORM=iOS xcodebuild test -workspace KSCrashSamples.xcworkspace \
    -scheme Sample -destination 'platform=macOS'
```
Add `-only-testing:SampleTests/NSExceptionTests/testGenericException` to run one test. On a
simulator platform the tests create a simulator for the run and delete it afterwards;
`KSCRASH_IT_DEVICE`, `KSCRASH_IT_RUNTIME` and `KSCRASH_IT_DEVICE_TYPE` (each passed with the
`TEST_RUNNER_` prefix) choose one instead.

A test class that only applies to some platforms lists them in `platforms`, and is skipped
elsewhere with the reason in the results. Retries are off: a flaky test is a bug to fix.

### Enhanced Security
A second macOS lane runs the suite against the Sample built the way an app adopting Xcode's
Enhanced Security capability is built: arm64e, signed with `EnhancedSecurity.entitlements`, which
holds the capability's default entitlements. `EnhancedSecurityTests` runs only in this lane and fails
it if the app is not arm64e, is not signed with those entitlements, or does not run under the
restrictions. macOS enforces them from 26 on,
and only with System Integrity Protection on; where it is off, as on GitHub's runners, the
enforcement check is skipped with that reason. Where they are enforced, the `dyld-ro` entitlement
keeps `__DATA_CONST` read-only, so the `__cxa_throw` hook cannot install, and the C++ tests that
need it are skipped. Locally, from `Samples/`:
```bash
xcodebuild build-for-testing -workspace KSCrashSamples.xcworkspace -scheme Sample -configuration Release \
    -destination 'platform=macOS' -derivedDataPath /tmp/es ENABLE_POINTER_AUTHENTICATION=YES \
    ARCHS="arm64 arm64e" KSCRASH_SAMPLE_ENTITLEMENTS=EnhancedSecurity.entitlements

TEST_RUNNER_KSCRASH_IT_PLATFORM=macOS TEST_RUNNER_KSCRASH_IT_ENHANCED_SECURITY=1 \
    TEST_RUNNER_KSCRASH_IT_APP=/tmp/es/Build/Products/Release/Sample.app \
    xcodebuild test-without-building -workspace KSCrashSamples.xcworkspace -scheme Sample \
    -configuration Release -destination 'platform=macOS' -derivedDataPath /tmp/es
```

### Available Test Types
- NSException (generic exception)
- Mach exception (bad access)
- C++ exception (runtime exception)
- Signal (abort, termination)
- User reported exceptions

## Sample App Features

### Crash Types
The sample app demonstrates various crash types that KSCrash can detect:
- Signal crashes (abort, segmentation fault)
- NSExceptions
- C++ exceptions
- Deadlocks
- Memory issues
- User-reported crashes

### Generating and Viewing Crash Reports
1. Launch the app and navigate to the Crash tab
2. Select a crash type to trigger
3. After relaunching the app, navigate to the Reports tab to view crash reports
4. Use the UI to export or send reports for further analysis

## Binary Size Apps

`SizeApp` (`BinarySize/SizeApp`) is a normal install with every product an app would use. It is
never run. The `BinarySize` scheme builds it together with `CorpseReporter`, the extension, and
`.github/workflows/binary-size.yml` links both with dead stripping and reads their link maps to
report what KSCrash adds to each, by module and by symbol. A new product belongs in `SizeApp`, or
the report lists its module as not measured. Locally, from `Samples/` (in a checkout whose
directory is named `KSCrash`):
```bash
mise exec -- tuist generate --no-open
xcodebuild build -workspace KSCrashSamples.xcworkspace -scheme BinarySize -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath /tmp/size CODE_SIGNING_ALLOWED=NO \
    LD_GENERATE_MAP_FILE=YES
python3 ../.github/scripts/binary_size.py --build-dir /tmp/size --repo-root ..
```
