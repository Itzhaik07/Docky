// PrivateApis.swift
//
// VENDORED from DockDoor (https://github.com/ejbills/DockDoor)
//   Copyright (C) 2024 ejbills — GPL-3.0
//   Original: DockDoor/Utilities/PrivateApis.swift
//   Which itself borrows from alt-tab-macos
//   (https://github.com/lwouis/alt-tab-macos, Copyright (C) lwouis, GPL-3.0)
//
// Modifications for Docky (2026, Itzhaik07):
//   - Replaced DockDoor's DebugLogger calls with NSLog
//   - Replaced the mutable-global SkyLight symbol cache with an immutable
//     lazily-initialized struct, for Swift 6 strict-concurrency safety
//   - No other functional changes
//
// These declarations bind private WindowServer (SkyLight/CGS), CoreDock and
// Accessibility symbols. They are the accumulated knowledge of which private
// calls actually work for window capture, Space queries, and window focusing —
// the part of DockDoor most worth carrying forward intact.

import Cocoa

struct CGSWindowCaptureOptions: OptionSet {
    let rawValue: UInt32
    static let ignoreGlobalClipShape = CGSWindowCaptureOptions(rawValue: 1 << 11)
    // on a retina display, 1px is spread on 4px, so nominalResolution is 1/4 of bestResolution
    static let nominalResolution = CGSWindowCaptureOptions(rawValue: 1 << 9)
    static let bestResolution = CGSWindowCaptureOptions(rawValue: 1 << 8)
    // when Stage Manager is enabled, screenshots can become skewed. This param gets us full-size screenshots regardless
    static let fullSize = CGSWindowCaptureOptions(rawValue: 1 << 19)
}

// returns the CGWindowID of the provided AXUIElement
// * macOS 10.10+
@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ axUiElement: AXUIElement, _ wid: inout CGWindowID) -> AXError

// for some reason, these attributes are missing from AXAttributeConstants
let kAXFullscreenAttribute = "AXFullScreen"

// returns CoreDock orientation and pinning state
@_silgen_name("CoreDockGetOrientationAndPinning")
func CoreDockGetOrientationAndPinning(_ outOrientation: UnsafeMutablePointer<Int32>, _ outPinning: UnsafeMutablePointer<Int32>)

// Toggles the Dock's auto-hide state
@_silgen_name("CoreDockSetAutoHideEnabled")
func CoreDockSetAutoHideEnabled(_ flag: Bool)

// Retrieves the current auto-hide state of the Dock
@_silgen_name("CoreDockGetAutoHideEnabled")
func CoreDockGetAutoHideEnabled() -> Bool

// Retrieves the current magnification state of the Dock
@_silgen_name("CoreDockIsMagnificationEnabled")
func CoreDockIsMagnificationEnabled() -> Bool

// Define the private API types
typealias CGSConnectionID = UInt32
typealias CGSWindowCount = UInt32
typealias CGSSpaceID = UInt64
typealias CGSSpaceMask = UInt64

// All spaces mask (private constant)
let kCGSAllSpacesMask: CGSSpaceMask = 0xFFFF_FFFF_FFFF_FFFF

// Define the private API functions with @_silgen_name
@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSHWCaptureWindowList")
func CGSHWCaptureWindowList(
    _ cid: CGSConnectionID,
    _ windowList: UnsafePointer<UInt32>,
    _ count: CGSWindowCount,
    _ options: CGSWindowCaptureOptions
) -> CFArray?

// Private spaces API: returns array of space IDs corresponding to the provided windows
@_silgen_name("CGSCopySpacesForWindows")
func CGSCopySpacesForWindows(
    _ cid: CGSConnectionID,
    _ mask: CGSSpaceMask,
    _ windowIDs: CFArray
) -> CFArray?

// Private: returns managed display spaces info (current space per display)
@_silgen_name("CGSCopyManagedDisplaySpaces")
func CGSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> CFArray?

// Private: get window level
@_silgen_name("CGSGetWindowLevel")
func CGSGetWindowLevel(
    _ cid: CGSConnectionID,
    _ wid: UInt32,
    _ outLevel: UnsafeMutablePointer<Int32>
) -> Int32

// Private: copy window property (e.g., kCGSWindowTitle)
@_silgen_name("CGSCopyWindowProperty")
func CGSCopyWindowProperty(
    _ cid: CGSConnectionID,
    _ wid: UInt32,
    _ key: CFString,
    _ outValue: UnsafeMutablePointer<CFTypeRef?>
) -> Int32

// Private: create AXUIElement from remote token (used for brute-force window enumeration)
@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ token: CFData) -> Unmanaged<AXUIElement>?

// MARK: - SkyLight Private APIs for Window Focusing

// Process Serial Number (legacy Carbon API type)
struct ProcessSerialNumber {
    var highLongOfPSN: UInt32 = 0
    var lowLongOfPSN: UInt32 = 0
}

// Get ProcessSerialNumber for a given PID (from ApplicationServices)
@_silgen_name("GetProcessForPID")
func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

enum SLPSMode: UInt32 {
    case allWindows = 0x100
    case userGenerated = 0x200
    case noWindows = 0x400
}

// MARK: SkyLight Function Loading

typealias SLPSSetFrontProcessWithOptionsType = @convention(c) (
    UnsafeMutableRawPointer,
    CGWindowID,
    UInt32
) -> CGError

typealias SLPSPostEventRecordToType = @convention(c) (
    UnsafeMutableRawPointer,
    UnsafeMutablePointer<UInt8>
) -> CGError

// Docky modification: the original used three lazily-assigned mutable globals
// guarded by a load-once function — a data race Swift 6 rejects outright
// (and DockDoor's Swift 5.10 pin merely hides). Replaced with an immutable
// global struct; Swift initializes `let` globals lazily and atomically.
private struct SkyLight: Sendable {
    let setFrontProcess: SLPSSetFrontProcessWithOptionsType?
    let postEventRecord: SLPSPostEventRecordToType?

    static let shared = SkyLight()

    private init() {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let handle = dlopen(path, RTLD_LAZY) else {
            NSLog("[Docky] Failed to load SkyLight framework")
            setFrontProcess = nil
            postEventRecord = nil
            return
        }
        setFrontProcess = dlsym(handle, "_SLPSSetFrontProcessWithOptions").map {
            unsafeBitCast($0, to: SLPSSetFrontProcessWithOptionsType.self)
        }
        postEventRecord = dlsym(handle, "SLPSPostEventRecordTo").map {
            unsafeBitCast($0, to: SLPSPostEventRecordToType.self)
        }
    }
}

func _SLPSSetFrontProcessWithOptions(_ psn: UnsafeMutablePointer<ProcessSerialNumber>, _ wid: CGWindowID, _ mode: SLPSMode.RawValue) -> CGError {
    guard let fn = SkyLight.shared.setFrontProcess else { return CGError(rawValue: -1)! }
    return fn(psn, wid, mode)
}

func SLPSPostEventRecordTo(_ psn: UnsafeMutablePointer<ProcessSerialNumber>, _ bytes: UnsafeMutablePointer<UInt8>) -> CGError {
    guard let fn = SkyLight.shared.postEventRecord else { return CGError(rawValue: -1)! }
    return fn(psn, bytes)
}

func SLSMoveWindowsToManagedSpace(_ windowIDs: [CGWindowID], _ spaceID: CGSSpaceID) -> Bool {

    guard let operationClass = NSClassFromString("SLSBridgedMoveWindowsToManagedSpaceOperation") else {
        NSLog("[Docky] SLSMoveWindowsToManagedSpace: move operation class unavailable")
        return false
    }

    let initSelector = NSSelectorFromString("initWithWindows:spaceID:")
    let performSelector = NSSelectorFromString("performWithWMBridgeDelegate")

    guard let allocated = (operationClass as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
          allocated.responds(to: initSelector)
    else {
        NSLog("[Docky] SLSMoveWindowsToManagedSpace: move operation initializer unavailable")
        return false
    }

    typealias InitFunction = @convention(c) (AnyObject, Selector, NSArray, UInt64) -> AnyObject
    let initFunction = unsafeBitCast(allocated.method(for: initSelector), to: InitFunction.self)
    let operation = initFunction(
        allocated,
        initSelector,
        windowIDs.map { NSNumber(value: UInt32($0)) } as NSArray,
        spaceID
    )

    guard operation.responds(to: performSelector) else {
        NSLog("[Docky] SLSMoveWindowsToManagedSpace: move operation perform selector unavailable")
        return false
    }

    typealias PerformFunction = @convention(c) (AnyObject, Selector) -> Void
    let performFunction = unsafeBitCast(operation.method(for: performSelector), to: PerformFunction.self)
    performFunction(operation, performSelector)
    return true
}
