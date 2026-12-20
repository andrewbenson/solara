import AppKit
import SolaraCore
#if SOLARA_NATIVE_ONLY
import SolaraModel
#endif
import SolaraStoreAdapter
import SolaraSyncAdapter

SolaraCoreHost.prepareEnvironment()

if getenv("SOLARA_PREWARM") != nil { exit(0) }

#if SOLARA_NATIVE_ONLY
ReactNativeLaunch.disableForNativeApp()
#endif

if let code = SafeStorageRekeyRun.runAtLaunch(
  chromeUsesRealKeychain: SolaraCoreHost.chromeUsesRealKeychain, installedUserDataDir: SolaraCoreHost.installedDataDirectory,
  stores: { RekeyStores(onStaged: $0) }) { exit(code) }

let storeOpened = MainActor.assumeIsolated { NativeStore.launchAtStartup() }
SolaraCoreHost.safeMode = NativeStore.safeMode || (!storeOpened && !NativeStore.handedOff)

if !SolaraCoreHost.safeMode { SolaraCoreHost.holdNavigationsForHooks() }

exit(SolaraCoreHost.run(argc: CommandLine.argc, argv: CommandLine.unsafeArgv) { AppDelegate() })
