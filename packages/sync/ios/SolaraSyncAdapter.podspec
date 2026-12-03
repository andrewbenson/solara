Pod::Spec.new do |s|
  s.name           = 'SolaraSyncAdapter'
  s.version        = '0.0.0'
  s.summary        = 'End-to-end-encrypted sync through a folder the user chooses'
  s.author         = ''
  s.homepage       = 'https://github.com/solara'
  s.license        = 'Apache-2.0'
  s.platforms      = { :osx => '14.0' }
  s.source         = { git: '' }
  s.static_framework = true
  s.dependency 'ExpoModulesCore'
  s.dependency 'SolaraImportAdapter'
  s.dependency 'SolaraCore'
  s.dependency 'SolaraShell'
  s.frameworks     = 'AppKit', 'CoreImage', 'CryptoKit', 'Security', 'LocalAuthentication'
  s.source_files   = 'SyncModule.swift', 'SyncSession.swift', 'NativeSync*.swift', 'PairingCoordinator.swift', 'PairingService.swift', 'PairingInstallationHost.swift', 'Core/**/*.swift'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
