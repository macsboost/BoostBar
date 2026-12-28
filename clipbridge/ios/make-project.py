#!/usr/bin/env python3
"""Writes ClipBridge.xcodeproj. Files put in App/, Shared/, Control/, Send/ or UITests/ are picked up by Xcode by themselves; run this again only
when a shared core file (../mac/Sources/ClipBridge) is added or a build setting changes."""
import hashlib
import os

HERE = os.path.dirname(os.path.abspath(__file__))
CORE = ["Ble", "Bonjour", "Crypto", "Engine", "Files", "Hold", "Lan", "PortMap", "Preview", "Proto", "Store", "Vectors"]
VERSION = open(os.path.join(HERE, "..", "VERSION")).read().strip()


def i(name): return hashlib.md5(name.encode()).hexdigest()[:24].upper()


core_refs = "\n".join(f'\t\t{i("ref" + c)} = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {c}.swift; sourceTree = "<group>"; }};' for c in CORE)
core_builds = "\n".join(f'\t\t{i("build" + c)} = {{isa = PBXBuildFile; fileRef = {i("ref" + c)}; }};' for c in CORE)
control_builds = "\n".join(f'\t\t{i("control" + c)} = {{isa = PBXBuildFile; fileRef = {i("ref" + c)}; }};' for c in CORE if c != "Vectors")
send_builds = "\n".join(f'\t\t{i("send" + c)} = {{isa = PBXBuildFile; fileRef = {i("ref" + c)}; }};' for c in CORE if c != "Vectors")
send_srcs = " ".join(i("send" + c) + "," for c in CORE if c != "Vectors")
control_srcs = " ".join(i("control" + c) + "," for c in CORE if c != "Vectors")
core_kids = " ".join(i("ref" + c) + "," for c in CORE)
core_srcs = " ".join(i("build" + c) + "," for c in CORE)


def config(name, kind, settings):
    body = "".join(f"\t\t\t\t{k} = {v};\n" for k, v in settings.items())
    return f'\t\t{i(kind + name)} = {{isa = XCBuildConfiguration; buildSettings = {{\n{body}\t\t\t}}; name = {name}; }};'


def configs(kind, common, debug=None, release=None):
    a = config("Debug", kind, {**common, **(debug or {})}) + "\n" + config("Release", kind, {**common, **(release or {})})
    b = f'\t\t{i("list" + kind)} = {{isa = XCConfigurationList; buildConfigurations = ({i(kind + "Debug")}, {i(kind + "Release")},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release; }};'
    return a, b


p1, p2 = configs("project", {"SDKROOT": "iphoneos", "IPHONEOS_DEPLOYMENT_TARGET": "16.4", "SWIFT_VERSION": "5.0", "TARGETED_DEVICE_FAMILY": '"1,2"',
                             "CLANG_ENABLE_MODULES": "YES", "CODE_SIGN_STYLE": "Automatic", "DEVELOPMENT_TEAM": "S6K8YB57AB",
                             "MARKETING_VERSION": VERSION, "CURRENT_PROJECT_VERSION": "1", "GENERATE_INFOPLIST_FILE": "YES", "ENABLE_USER_SCRIPT_SANDBOXING": "YES"},
                 # (-O here too: pairing by one key does its arithmetic in Swift, and takes seconds without it)
                 {"ONLY_ACTIVE_ARCH": "YES", "SWIFT_OPTIMIZATION_LEVEL": '"-O"', "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG", "ENABLE_TESTABILITY": "YES", "DEBUG_INFORMATION_FORMAT": "dwarf"},
                 {"SWIFT_COMPILATION_MODE": "wholemodule", "DEBUG_INFORMATION_FORMAT": '"dwarf-with-dsym"', "VALIDATE_PRODUCT": "YES"})
a1, a2 = configs("app", {"PRODUCT_BUNDLE_IDENTIFIER": "com.macsboost.clipbridge", "PRODUCT_NAME": "ClipBridge", "INFOPLIST_FILE": "Info.plist",
                         "CODE_SIGN_ENTITLEMENTS": "ClipBridge.entitlements",
                         "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon", "INFOPLIST_KEY_UILaunchScreen_Generation": "YES",
                         "INFOPLIST_KEY_UIApplicationSceneManifest_Generation": "YES", "INFOPLIST_KEY_LSApplicationCategoryType": '"public.app-category.utilities"',
                         "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad": '"UIInterfaceOrientationPortrait UIInterfaceOrientationPortraitUpsideDown UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight"',
                         "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone": "UIInterfaceOrientationPortrait",
                         "LD_RUNPATH_SEARCH_PATHS": '"$(inherited) @executable_path/Frameworks"'})
# the paperclip in Control Center: a program of its own, with the same core
k1, k2 = configs("control", {"PRODUCT_BUNDLE_IDENTIFIER": "com.macsboost.clipbridge.control", "PRODUCT_NAME": "ClipBridgeControl", "INFOPLIST_FILE": '"Control-Info.plist"',
                             "CODE_SIGN_ENTITLEMENTS": "ClipBridge.entitlements", "IPHONEOS_DEPLOYMENT_TARGET": "18.0", "SKIP_INSTALL": "YES",
                             "SWIFT_ACTIVE_COMPILATION_CONDITIONS": '"$(inherited) CONTROL"',
                             "LD_RUNPATH_SEARCH_PATHS": '"$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks"'})
# Send to ClipBridge in the share sheet: another program of its own, with the same core
s1, s2 = configs("send", {"PRODUCT_BUNDLE_IDENTIFIER": "com.macsboost.clipbridge.send", "PRODUCT_NAME": "ClipBridgeSend", "INFOPLIST_FILE": '"Send-Info.plist"',
                          "CODE_SIGN_ENTITLEMENTS": "ClipBridge.entitlements", "SKIP_INSTALL": "YES", "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
                          "SWIFT_ACTIVE_COMPILATION_CONDITIONS": '"$(inherited) CONTROL"',
                          "LD_RUNPATH_SEARCH_PATHS": '"$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks"'})
t1, t2 = configs("tests", {"PRODUCT_BUNDLE_IDENTIFIER": "com.macsboost.clipbridge.uitests", "PRODUCT_NAME": '"$(TARGET_NAME)"', "TEST_TARGET_NAME": "ClipBridge"})

out = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{}};
	objectVersion = 77;
	objects = {{
{core_builds}
{control_builds}
{send_builds}
		{i("embeddedsend")} = {{isa = PBXBuildFile; fileRef = {i("sendproduct")}; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy,); }}; }};
		{i("embedded")} = {{isa = PBXBuildFile; fileRef = {i("controlproduct")}; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy,); }}; }};
		{i("buildvectors")} = {{isa = PBXBuildFile; fileRef = {i("refvectors")}; }};
{core_refs}
		{i("refvectors")} = {{isa = PBXFileReference; lastKnownFileType = text.json; name = v1.json; path = ../vectors/v1.json; sourceTree = "<group>"; }};
		{i("appproduct")} = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = ClipBridge.app; sourceTree = BUILT_PRODUCTS_DIR; }};
		{i("controlproduct")} = {{isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; includeInIndex = 0; path = ClipBridgeControl.appex; sourceTree = BUILT_PRODUCTS_DIR; }};
		{i("sendproduct")} = {{isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; includeInIndex = 0; path = ClipBridgeSend.appex; sourceTree = BUILT_PRODUCTS_DIR; }};
		{i("sharedfolder")} = {{isa = PBXFileSystemSynchronizedRootGroup; path = Shared; sourceTree = "<group>"; }};
		{i("controlfolder")} = {{isa = PBXFileSystemSynchronizedRootGroup; path = Control; sourceTree = "<group>"; }};
		{i("sendfolder")} = {{isa = PBXFileSystemSynchronizedRootGroup; path = Send; sourceTree = "<group>"; }};
		{i("testproduct")} = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = UITests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};
		{i("appfolder")} = {{isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = "<group>"; }};
		{i("testfolder")} = {{isa = PBXFileSystemSynchronizedRootGroup; path = UITests; sourceTree = "<group>"; }};
		{i("coregroup")} = {{isa = PBXGroup; children = ({core_kids}); name = "Core (shared with the Mac)"; path = ../mac/Sources/ClipBridge; sourceTree = "<group>"; }};
		{i("products")} = {{isa = PBXGroup; children = ({i("appproduct")}, {i("controlproduct")}, {i("sendproduct")}, {i("testproduct")},); name = Products; sourceTree = "<group>"; }};
		{i("main")} = {{isa = PBXGroup; children = ({i("appfolder")}, {i("sharedfolder")}, {i("controlfolder")}, {i("sendfolder")}, {i("coregroup")}, {i("testfolder")}, {i("refvectors")}, {i("products")},); sourceTree = "<group>"; }};
		{i("appsources")} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({core_srcs}); runOnlyForDeploymentPostprocessing = 0; }};
		{i("appframeworks")} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};
		{i("appresources")} = {{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({i("buildvectors")},); runOnlyForDeploymentPostprocessing = 0; }};
		{i("embed")} = {{isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({i("embedded")}, {i("embeddedsend")},); name = "Embed Foundation Extensions"; runOnlyForDeploymentPostprocessing = 0; }};
		{i("controlsources")} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({control_srcs}); runOnlyForDeploymentPostprocessing = 0; }};
		{i("sendsources")} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({send_srcs}); runOnlyForDeploymentPostprocessing = 0; }};
		{i("controlframeworks")} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};
		{i("sendframeworks")} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};
		{i("sendresources")} = {{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};
		{i("control")} = {{isa = PBXNativeTarget; buildConfigurationList = {i("listcontrol")}; buildPhases = ({i("controlsources")}, {i("controlframeworks")},); buildRules = (); dependencies = (); fileSystemSynchronizedGroups = ({i("sharedfolder")}, {i("controlfolder")},); name = ClipBridgeControl; productName = ClipBridgeControl; productReference = {i("controlproduct")}; productType = "com.apple.product-type.app-extension"; }};
		{i("send")} = {{isa = PBXNativeTarget; buildConfigurationList = {i("listsend")}; buildPhases = ({i("sendsources")}, {i("sendframeworks")}, {i("sendresources")},); buildRules = (); dependencies = (); fileSystemSynchronizedGroups = ({i("sharedfolder")}, {i("sendfolder")},); name = ClipBridgeSend; productName = ClipBridgeSend; productReference = {i("sendproduct")}; productType = "com.apple.product-type.app-extension"; }};
		{i("controlproxy")} = {{isa = PBXContainerItemProxy; containerPortal = {i("root")}; proxyType = 1; remoteGlobalIDString = {i("control")}; remoteInfo = ClipBridgeControl; }};
		{i("sendproxy")} = {{isa = PBXContainerItemProxy; containerPortal = {i("root")}; proxyType = 1; remoteGlobalIDString = {i("send")}; remoteInfo = ClipBridgeSend; }};
		{i("controldep")} = {{isa = PBXTargetDependency; target = {i("control")}; targetProxy = {i("controlproxy")}; }};
		{i("senddep")} = {{isa = PBXTargetDependency; target = {i("send")}; targetProxy = {i("sendproxy")}; }};
		{i("testsources")} = {{isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};
		{i("testframeworks")} = {{isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};
		{i("testresources")} = {{isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; }};
		{i("app")} = {{isa = PBXNativeTarget; buildConfigurationList = {i("listapp")}; buildPhases = ({i("appsources")}, {i("appframeworks")}, {i("appresources")}, {i("embed")},); buildRules = (); dependencies = ({i("controldep")}, {i("senddep")},); fileSystemSynchronizedGroups = ({i("appfolder")}, {i("sharedfolder")},); name = ClipBridge; productName = ClipBridge; productReference = {i("appproduct")}; productType = "com.apple.product-type.application"; }};
		{i("tests")} = {{isa = PBXNativeTarget; buildConfigurationList = {i("listtests")}; buildPhases = ({i("testsources")}, {i("testframeworks")}, {i("testresources")},); buildRules = (); dependencies = ({i("dep")},); fileSystemSynchronizedGroups = ({i("testfolder")},); name = UITests; productName = UITests; productReference = {i("testproduct")}; productType = "com.apple.product-type.bundle.ui-testing"; }};
		{i("proxy")} = {{isa = PBXContainerItemProxy; containerPortal = {i("root")}; proxyType = 1; remoteGlobalIDString = {i("app")}; remoteInfo = ClipBridge; }};
		{i("dep")} = {{isa = PBXTargetDependency; target = {i("app")}; targetProxy = {i("proxy")}; }};
{p1}
{a1}
{k1}
{s1}
{t1}
{p2}
{a2}
{k2}
{s2}
{t2}
		{i("root")} = {{isa = PBXProject; attributes = {{BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 2600; LastUpgradeCheck = 2600; TargetAttributes = {{{i("tests")} = {{TestTargetID = {i("app")}; }}; }}; }}; buildConfigurationList = {i("listproject")}; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base,); mainGroup = {i("main")}; preferredProjectObjectVersion = 77; productRefGroup = {i("products")}; projectDirPath = ""; projectRoot = ""; targets = ({i("app")}, {i("control")}, {i("send")}, {i("tests")},); }};
	}};
	rootObject = {i("root")};
}}
"""
d = os.path.join(HERE, "ClipBridge.xcodeproj")
os.makedirs(os.path.join(d, "xcshareddata", "xcschemes"), exist_ok=True)
open(os.path.join(d, "project.pbxproj"), "w").write(out)


def ref(t, name): return f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{i(t)}" BuildableName="{name}" BlueprintName="{"ClipBridge" if t == "app" else "UITests"}" ReferencedContainer="container:ClipBridge.xcodeproj"/>'


app = ref("app", "ClipBridge.app")
open(os.path.join(d, "xcshareddata", "xcschemes", "ClipBridge.xcscheme"), "w").write(f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries>
    <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{app}</BuildActionEntry>
  </BuildActionEntries></BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
    <Testables><TestableReference skipped="NO">{ref("tests", "UITests.xctest")}</TestableReference></Testables>
  </TestAction>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app}</BuildableProductRunnable></LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app}</BuildableProductRunnable></ProfileAction>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
""")
print("wrote ClipBridge.xcodeproj")
