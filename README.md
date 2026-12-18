# Backtrace Integration with iOS

<p align="center">
    <img src="https://img.shields.io/badge/platform-iOS%2013%2B%20%7C%20tvOS%2013%2B%20%7C%20macOS%2012%2B-blue.svg" alt="Supported platforms"/>
    <a href="https://masterer.apple.com/swift"><img src="https://img.shields.io/badge/language-swift%205%20%7C%20objective--c-brigthgreen.svg" alt="Supported languages" /></a>
    <img src="http://img.shields.io/badge/license-MIT-lightgrey.svg?style=flat" alt="License: MIT" />
    <img src="https://github.com/backtrace-labs/backtrace-cocoa/actions/workflows/test.yml/badge.svg" alt="Build Status" />
</p>

Backtrace's integration with iOS, macOS, and tvOS applications allows you to capture and report handled and unhandled exceptions so you can prioritize and debug software errors.

## Installation

We recommend Swift Package Manager. You can also download prebuilt XCFrameworks.

> **The `Backtrace` pod is deprecated.** [CocoaPods trunk is read-only](https://blog.cocoapods.org/Future-of-Xcodeproj/). Existing releases stay available on trunk. New releases omit the podspec, so projects that load it from Git or a local path must migrate before upgrading.
>
> Remove `Backtrace` from your `Podfile` and run `pod install` in that directory. Then add Backtrace to each affected target using one of the methods below.

### Swift Package Manager in Xcode

1. In Xcode, choose **File > Add Package Dependency**.
2. Enter `https://github.com/backtrace-labs/backtrace-cocoa.git` and select a version.
3. Add the `Backtrace` library product to your app target.

### Swift Package Manager in `Package.swift`

Add the package to the top-level `dependencies` array in `Package.swift`.

```swift
.package(url: "https://github.com/backtrace-labs/backtrace-cocoa.git", from: "2.2.1")
```

Add the `Backtrace` product to your target's `dependencies` array.

```swift
.product(name: "Backtrace", package: "backtrace-cocoa")
```

### Prebuilt XCFrameworks

The binary distribution supports iOS, macOS, Mac Catalyst, and tvOS.

1. Download the standard `Archive_XCFrameworks_<version>.tar.gz` archive from [GitHub Releases](https://github.com/backtrace-labs/backtrace-cocoa/releases) and extract it.
2. Add `Backtrace.xcframework` and `PLCrashReporter/CrashReporter.xcframework` from the `frameworks` directory to your target in Xcode.
3. Under **Frameworks, Libraries, and Embedded Content**, embed the dynamic `Backtrace.xcframework` and select **Do Not Embed** for the static `CrashReporter.xcframework`.

If you manage the binaries with Swift Package Manager, declare each XCFramework as a `binaryTarget`.

## Building from source

Open `Backtrace.xcworkspace` in Xcode. Swift Package Manager resolves the dependencies for the example apps, framework targets, and tests. Select an `Example-*` scheme to run an app or a `Backtrace-*-lib` scheme to run platform tests. Use `SwiftPMIntegration.xcworkspace` to test the package directly.

For command-line tests, run `bash scripts/install.sh` to install the development tools and resolve packages, then `bash scripts/test.sh`. To build the standard and Unity XCFramework archives, run `bash scripts/xcframeworkgen.sh`. The script downloads and verifies the matching static CrashReporter XCFramework for binary consumers.

## Usage
### Swift
https://github.com/backtrace-labs/backtrace-cocoa/blob/8551020be9334f61cd9f27d39a7b4e7d2733d4b0/Examples/Example-iOS/AppDelegate.swift#L21-L41

### Objective-C
https://github.com/backtrace-labs/backtrace-cocoa/blob/8551020be9334f61cd9f27d39a7b4e7d2733d4b0/Examples/Example-iOS-ObjC/AppDelegate.m#L19-L45

### Isolating native crash storage

When another crash reporter runs in the same process, give PLCrashReporter a private payload path.
This prevents another PLCrashReporter-based SDK from discovering or purging Backtrace's pending native crash.

```swift
let payloadDirectory = cachesDirectory.appendingPathComponent("BacktraceCrashPayload", isDirectory: true)

guard let plcConfig = PLCrashReporterConfig(signalHandlerType: .BSD,
                                             symbolicationStrategy: .all,
                                             basePath: payloadDirectory.path) else {
    fatalError("Unable to configure PLCrashReporter")
}

let crashReporter = BacktraceCrashReporter(config: plcConfig)
let configuration = BacktraceClientConfiguration(credentials: credentials)
configuration.loggingDestinations = [BacktraceConsoleDestination(level: .debug)]
BacktraceClient.shared = try BacktraceClient(configuration: configuration,
                                             crashReporter: crashReporter)
```

## Documentation
For more information about the iOS SDK, including installation, usage, and configuration options, see the [iOS Integration guide](https://docs.saucelabs.com/error-reporting/platform-integrations/ios/setup/) in the Sauce Labs documentation.
