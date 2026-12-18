# Backtrace Integration with iOS

<p align="center">
    <img src="https://img.shields.io/badge/platform-iOS%2013%2B%20%7C%20tvOS%2013%2B%20%7C%20macOS%2012%2B-blue.svg" alt="Supported platforms"/>
    <a href="https://masterer.apple.com/swift"><img src="https://img.shields.io/badge/language-swift%205%20%7C%20objective--c-brigthgreen.svg" alt="Supported languages" /></a>
    <a href="https://cocoapods.org/pods/Backtrace"><img src="https://img.shields.io/cocoapods/v/Backtrace.svg?style=flat" alt="CocoaPods compatible" /></a>
    <img src="http://img.shields.io/badge/license-MIT-lightgrey.svg?style=flat" alt="License: MIT" />
    <img src="https://github.com/backtrace-labs/backtrace-cocoa/actions/workflows/test.yml/badge.svg" alt="Build Status" />
</p>

Backtrace's integration with iOS, macOS, and tvOS applications allows you to capture and report handled and unhandled exceptions so you can prioritize and debug software errors.

## Installation 

You can use this SDK through either Swift Package Manager or CocoaPods. The SPM package can be integrated directly within Xcode or by editing your package's Package.swift file.<br>
Choose one of the following integration methods.

### Via Xcode
1. In **File > Add Packages**, search for and add `https://github.com/backtrace-labs/backtrace-cocoa.git`
2. Verify your project **Package Dependencies** list backtrace-cocoa.
3. Add Backtrace to your target’s **Frameworks, Libraries, and Embedded Content**.

### Via Package.swift
Add this dependency to your `Package.swift` file:
```
.package(url: "https://github.com/backtrace-labs/backtrace-cocoa.git)
```

### Via CocoaPods
Add the following to your `Podfile`:
- Specify `use_frameworks!`.
- Add the `Backtrace` pod:

    ```
    pod 'Backtrace'
    ```

### Via Multiplatform Binary Framework Bundle
1. Obtain and Unarchive [Backtrace](https://github.com/backtrace-labs/backtrace-cocoa/releases) binary frameworks
2. Add Backtrace multiplatform binary framework bundle to your project using the method that best fits your workflow:
    * Drag & drop `.framework` or `.xcframework` from Finder into Xcode's Project Navigator and check the Target Membership setting
    * Using Swift Package Manager's `binaryTarget` flag
    * Using CocoaPods's `vendored_frameworks` flag <br><br>

   > **Note:**
   > Backtrace multiplatform binary framework contains Mach-O 64-bit dynamic binaries for iOS, macOS, Mac Catalyst and tvOS.
   > When adding Backtrace to your project, set `Frameworks, Libraries and Embedded Content` section to `Embed`.
   > PLCrashReporter multiplatform binary framework contains static binaries, set `Frameworks, Libraries and Embedded Content` section to `Do Not Embed`.

## Usage
### Swift
https://github.com/backtrace-labs/backtrace-cocoa/blob/8551020be9334f61cd9f27d39a7b4e7d2733d4b0/Examples/Example-iOS/AppDelegate.swift#L21-L41

### Objective-C
https://github.com/backtrace-labs/backtrace-cocoa/blob/8551020be9334f61cd9f27d39a7b4e7d2733d4b0/Examples/Example-iOS-ObjC/AppDelegate.m#L19-L45

### Choosing one directory for SDK reports

To keep a client's reports in a dedicated location, set `storageDirectory` **before** creating the client. The SDK reads this option once. The default value of `nil` preserves the existing locations.

```swift
let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                          in: .userDomainMask, appropriateFor: nil, create: true)
let configuration = BacktraceClientConfiguration(credentials: credentials)
configuration.storageDirectory = support.appendingPathComponent("MyApp/Backtrace", isDirectory: true)
BacktraceClient.shared = try BacktraceClient(configuration: configuration)
```

In Objective-C, assign the same directory to the configuration before initialization.

```objc
BacktraceClientConfiguration *configuration = [[BacktraceClientConfiguration alloc] initWithCredentials:credentials];
configuration.storageDirectory = [support URLByAppendingPathComponent:@"MyApp/Backtrace" isDirectory:YES];
NSError *error = nil;
BacktraceClient *client = [[BacktraceClient alloc] initWithConfiguration:configuration error:&error];
```

Use a writable, absolute local file URL inside your app's private storage. Choose a separate directory for each app and reporting destination. The SDK creates four subdirectories and excludes them from backups.

| Directory | Contents |
| --- | --- |
| `database` | Retry queue, report attributes, copied attachments, recovery archives and delivery locks |
| `metadata` | Out-of-memory state and earlier report metadata |
| `breadcrumbs` | Breadcrumb log on supported platforms. Use a single filename in breadcrumb settings. |
| `native-crashes` | PLCrashReporter payload and matching crash context |

The client throws on invalid storage paths or a conflicting crash reporter. Keep the directory under app control. Avoid symbolic links, overlapping stores and concurrent use by other apps. File isolation does not change the process-wide native handler or device identifier. Files supplied by the app remain the app's responsibility.

**Upgrades and retries.** Resolve the same app-relative directory on every launch, including after an update. The absolute path of an iOS app container can change. If you already have queued reports, continue using their original directory and credentials until delivery completes. Selecting a different directory leaves the old queue in place. The SDK never automatically combines stores.

### Configuring only the native crash payload directory

Existing integrations can still set a custom PLCrashReporter base path with `storageDirectory` left at `nil`. This changes the native payload and snapshot location while keeping the other SDK defaults. If you also set `storageDirectory`, give PLCrashReporter its exact `native-crashes` subdirectory as the base path.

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

### Recovering native crash context

Set the client's attributes and attachments during normal execution. 
The SDK publishes an atomic snapshot in the app's crash store and embeds a session marker in the native payload.
Use the same crash store on the next launch. The SDK reads the snapshot for the crashing process before retrying delivery. It can still read older crash payloads.

Snapshots are limited to 512 KiB and the first 20 attachment references. Keep those files available and unchanged through recovery. 
The snapshot holds file bookmarks, writing new contents to a file can change what is recovered. If the marked snapshot is missing or invalid, the SDK reports `backtrace.crash_metadata=unavailable` without substituting the new session's attributes.

### Filtering handled report attributes

Set `prepareHandledAttributes` before you create the client. This optional closure runs synchronously on the calling thread before dispatch, storage or upload.

```swift
configuration.prepareHandledAttributes = { attributes in
    if attributes["skipReport"] as? Bool == true { return nil }
    var allowed = attributes
    allowed.removeValue(forKey: "account.email")
    return allowed
}
```

Return a complete property-list-compatible dictionary. Returning `[:]` keeps the report with an empty attribute set, including on retry. Returning `nil` or unsupported values drops the report and completes with `.filtered`.
The hook applies only to handled attributes. Raw diagnostic bytes and attachments remain unchanged, and transport delegates can still modify individual attempts.

## Documentation
For more information about the iOS SDK, including installation, usage, and configuration options, see the [iOS Integration guide](https://docs.saucelabs.com/error-reporting/platform-integrations/ios/setup/) in the Sauce Labs documentation.
