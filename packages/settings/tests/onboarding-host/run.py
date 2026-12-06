import argparse
import os
from pathlib import Path
import subprocess
import sys

parser = argparse.ArgumentParser()
parser.add_argument('--products')
parser.add_argument('cases', nargs='*')
args = parser.parse_args()
source = Path(__file__).resolve().parents[4]
package = source / 'native/SolaraKit'
output = Path(os.environ['SOLARA_HOST_TEST_BUILD']).resolve()
output.mkdir(parents=True, exist_ok=True)
modules = output / 'Modules'
modules.mkdir(exist_ok=True)
environment = dict(os.environ)
environment['CLANG_MODULE_CACHE_PATH'] = str(output / 'clang')
environment['SWIFTPM_MODULECACHE_OVERRIDE'] = str(output / 'clang')
environment.pop('SOLARA_ONBOARDING', None)
empty = output / 'Empty.swift'
empty.write_text('import Foundation\n')
for name in ['SolaraShell', 'SolaraShaders']:
    subprocess.run(['swiftc', '-emit-module', '-module-name', name, str(empty), '-emit-module-path', str(modules / (name + '.swiftmodule'))], env=environment, check=True)
if args.products:
    build = Path(args.products).resolve()
else:
    build_command = ['swift', 'build', '--package-path', str(package), '--scratch-path', str(output / 'SolaraKit')]
    subprocess.run(build_command, env=environment, check=True, timeout=540)
    build = Path(subprocess.check_output(build_command + ['--show-bin-path'], env=environment, text=True, timeout=120).strip())
store_adapter = modules / 'SolaraStoreAdapter'
subprocess.run(['swiftc', '-emit-module', '-emit-object', '-parse-as-library',
                '-module-name', store_adapter.name, str(Path(__file__).with_name('SolaraStoreAdapter.swift')),
                '-emit-module-path', str(store_adapter.with_suffix('.swiftmodule')),
                '-o', str(store_adapter.with_suffix('.o'))], env=environment, check=True)
objects = [str(store_adapter.with_suffix('.o'))]
for name in ['SolaraUI', 'SolaraModel', 'SolaraStore', 'SolaraOmnibox', 'SolaraEngine', 'SolaraLive', 'SolaraProbes']:
    objects.append(str(build / (name + '.o')))
host = source / 'packages/settings/ios'
files = [host / 'Onboarding/NativeOnboarding.swift', host / 'Onboarding/OnboardingAdapter.swift', host / 'Services/NativeAppStartup.swift', host / 'NewTab/NativeNewTabNotices.swift', Path(__file__).with_name('Stubs.swift'), Path(__file__).with_name('Main.swift')]
command = ['swiftc', '-swift-version', '6', '-D', 'DEBUG', '-parse-as-library', '-I', str(build), '-I', str(modules), '-o', str(output / 'host-tests')] + [str(p) for p in files] + objects
subprocess.run(command, env=environment, check=True)
failed = False
for case in args.cases or ['nativeWindowFacts', 'waitingHostUsesItsOwnWindow', 'dismissalKeepsOwnPresentationId', 'automaticDismissalHasNoPresentationId', 'pendingBrowserEntryRemount', 'failedBrowserEntryRemount', 'pendingBrowserEntryReload', 'failedBrowserEntryReload', 'pendingInstallRemount', 'failedInstallRemount', 'pendingInstallReload', 'failedInstallReload', 'firstLaunchStartupKeepsIntroAndHostWindow', 'showOnboardingWithOnlySessionForcesIntro', 'savedIntroRestartsIntro', 'folderAdapterAdmitsChangeAfterSelection', 'folderAdapterRejectsStaleSelection', 'recoveryWithoutHostReportsUnavailable', 'importCancellationDrainsThroughProductionAdapter', 'approvedInstallSurvivesHostUnmount', 'launchCommittedJoinWithoutOnboardingMount', 'replacementCommittedInstallDoesNotReuseOldBrowserEntry', 'joinedCompletionWaitsForTheDurableWrite', 'joinedWriteWaitsForSuccessfulAcknowledgment', 'joinedWritePropagatesImmediateFailure', 'failedStagedBrowserEntryCanBeRetried', 'failedStagedInstallIsAcknowledgedOnRecovery', 'silentBrowserEntryRetryRemount', 'silentBrowserEntryRetryReload', 'silentBrowserEntryRetryThenInstalled', 'installedBeforeBrowserEntryRetry', 'showOnboardingAfterFinishedCommittedJoin', 'showOnboardingReroutesClosedWindow', 'automaticMountCannotTakeShowOnboarding', 'nilWindowReplayRequiresPresentation', 'supersededReplayCannotMount', 'disconnectedReplayCannotMount', 'unavailableReplayCannotMount']:
    case_environment = environment
    if case == 'firstLaunchStartupKeepsIntroAndHostWindow':
        case_environment = dict(environment, SOLARA_ONBOARDING='1')
    result = subprocess.run([str(output / 'host-tests'), case], env=case_environment)
    failed = failed or result.returncode != 0
sys.exit(1 if failed else 0)
