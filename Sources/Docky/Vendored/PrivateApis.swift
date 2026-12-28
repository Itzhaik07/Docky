// PrivateApis.swift
//
// VENDORED from DockDoor (https://github.com/ejbills/DockDoor)
//   Copyright (C) 2024 ejbills — GPL-3.0
//   Original: DockDoor/Utilities/PrivateApis.swift
//   Which itself borrows from alt-tab-macos
//   (https://github.com/lwouis/alt-tab-macos, Copyright (C) lwouis, GPL-3.0)
//
// Modifications for Docky (2026, Itzhaik07):
//   - Replaced the mutable-global SkyLight symbol cache with an immutable
//     lazily-initialized struct, for Swift 6 strict-concurrency safety
//   - Trimmed to the symbols Docky actually calls. The original also binds
//     CoreDock orientation, CGS Spaces queries, window level/property
//     reads, remote-token AX creation, and managed-Space window moves —
//     restore from the original when those stages land, rather than
//     carrying unused private-API surface as macOS-update risk.
//
// These declarations bind private WindowServer (SkyLight/CGS) and
// Accessibility symbols: window capture that works on minimized and
// other-Space windows, the AX→CGWindowID bridge, and the window-focus
// event sequence.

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

// Define the private API types
typealias CGSConnectionID = UInt32
typealias CGSWindowCount = UInt32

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

// Spaces: which windows are really on screen on each desktop.
@_silgen_name("CGSCopyManagedDisplaySpaces")
func CGSCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> CFArray?

@_silgen_name("CGSCopyWindowsWithOptionsAndTags")
func CGSCopyWindowsWithOptionsAndTags(
    _ cid: CGSConnectionID, _ owner: UInt32, _ spaces: CFArray, _ options: UInt32,
    _ setTags: UnsafeMutablePointer<UInt64>, _ clearTags: UnsafeMutablePointer<UInt64>
) -> CFArray?

// Builds an AXUIElement for a window the app won't list (other desktops).
@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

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
