#!/usr/bin/env python3
"""Generate the dependency-free Xcode project; safe to rerun after adding sources."""
from pathlib import Path
import hashlib

root = Path(__file__).resolve().parents[1]
def uid(value): return hashlib.sha1(value.encode()).hexdigest()[:24].upper()
def quote(value): return '"' + str(value).replace('\\', '\\\\').replace('"', '\\"') + '"'
objects = []
def obj(name, body):
    identifier = uid(name)
    objects.append(f'{identifier} = {{ {body} }};')
    return identifier
def array(items): return '(' + ','.join(items) + ',)' if items else '()'

sources = sorted(root.glob('Sources/PhotoCore/*.swift')) + sorted(root.glob('Sources/App/*.swift'))
refs, builds = [], []
for file in sources:
    path = str(file.relative_to(root))
    ref = obj('ref:'+path, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {quote(path)}; sourceTree = SOURCE_ROOT;')
    refs.append(ref)
    builds.append(obj('build:'+path, f'isa = PBXBuildFile; fileRef = {ref};'))
resource_refs, resource_builds = [], []
for path, typ in [('Resources/Info.plist','text.plist.xml'), ('Resources/FotosDeCarpetas.entitlements','text.plist.entitlements'), ('Resources/AppIcon.icns','image.icns')]:
    ref = obj('ref:'+path, f'isa = PBXFileReference; lastKnownFileType = {typ}; path = {quote(path)}; sourceTree = SOURCE_ROOT;')
    resource_refs.append(ref)
    if path.endswith('.icns'): resource_builds.append(obj('build:'+path, f'isa = PBXBuildFile; fileRef = {ref};'))
product = obj('product', 'isa = PBXFileReference; explicitFileType = wrapper.application; path = "Luma.app"; sourceTree = BUILT_PRODUCTS_DIR;')
source_group = obj('sources', f'isa = PBXGroup; name = Sources; children = {array(refs)}; sourceTree = "<group>";')
resource_group = obj('resources', f'isa = PBXGroup; name = Resources; children = {array(resource_refs)}; sourceTree = "<group>";')
products = obj('products', f'isa = PBXGroup; name = Products; children = ({product},); sourceTree = "<group>";')
main = obj('main', f'isa = PBXGroup; children = ({source_group},{resource_group},{products},); sourceTree = "<group>";')
source_phase = obj('source_phase', f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = {array(builds)}; runOnlyForDeploymentPostprocessing = 0;')
resource_phase = obj('resource_phase', f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = {array(resource_builds)}; runOnlyForDeploymentPostprocessing = 0;')
framework_phase = obj('framework_phase', 'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;')
project_configs, target_configs = [], []
for mode in ['Debug', 'Release']:
    project_configs.append(obj('project:'+mode, f'isa = XCBuildConfiguration; name = {mode}; buildSettings = {{ SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 14.0; CLANG_ENABLE_MODULES = YES; SWIFT_VERSION = 5.0; }};'))
    settings = {
        'PRODUCT_NAME': 'Luma', 'PRODUCT_BUNDLE_IDENTIFIER': 'es.pavlenka.FotosDeCarpetas',
        'INFOPLIST_FILE': 'Resources/Info.plist', 'CODE_SIGN_ENTITLEMENTS': 'Resources/FotosDeCarpetas.entitlements',
        'CODE_SIGN_IDENTITY': '-', 'CODE_SIGN_STYLE': 'Manual', 'ENABLE_APP_SANDBOX': 'YES',
        'ENABLE_HARDENED_RUNTIME': 'YES', 'SWIFT_VERSION': '5.0', 'ARCHS': 'arm64',
        'GENERATE_INFOPLIST_FILE': 'NO', 'SWIFT_OPTIMIZATION_LEVEL': '-Onone' if mode == 'Debug' else '-O',
        'SWIFT_COMPILATION_MODE': 'singlefile' if mode == 'Debug' else 'wholemodule',
        'DEBUG_INFORMATION_FORMAT': 'dwarf' if mode == 'Debug' else 'dwarf-with-dsym',
        'LD_RUNPATH_SEARCH_PATHS': '$(inherited) @executable_path/../Frameworks',
    }
    target_configs.append(obj('target:'+mode, f'isa = XCBuildConfiguration; name = {mode}; buildSettings = {{ ' + ' '.join(f'{key} = {quote(value)};' for key,value in settings.items()) + ' };'))
project_list = obj('project_configs', f'isa = XCConfigurationList; buildConfigurations = {array(project_configs)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
target_list = obj('target_configs', f'isa = XCConfigurationList; buildConfigurations = {array(target_configs)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
target = obj('target', f'isa = PBXNativeTarget; buildConfigurationList = {target_list}; buildPhases = ({source_phase},{framework_phase},{resource_phase},); buildRules = (); dependencies = (); name = FotosDeCarpetas; productName = "Luma"; productReference = {product}; productType = "com.apple.product-type.application";')
project = obj('project', f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 2700; }}; buildConfigurationList = {project_list}; compatibilityVersion = "Xcode 14.0"; developmentRegion = es; knownRegions = (es,en,Base,); mainGroup = {main}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({target},);')
directory = root / 'FotosDeCarpetas.xcodeproj'
directory.mkdir(exist_ok=True)
(directory / 'project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n'+'\n'.join(objects)+f'\n}}; rootObject = {project}; }}\n')
schemes = directory / 'xcshareddata/xcschemes'
schemes.mkdir(parents=True, exist_ok=True)
(schemes / 'FotosDeCarpetas.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="Luma.app" BlueprintName="FotosDeCarpetas" ReferencedContainer="container:FotosDeCarpetas.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="Luma.app" BlueprintName="FotosDeCarpetas" ReferencedContainer="container:FotosDeCarpetas.xcodeproj"/></BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="Luma.app" BlueprintName="FotosDeCarpetas" ReferencedContainer="container:FotosDeCarpetas.xcodeproj"/></BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>''')
print(directory)
