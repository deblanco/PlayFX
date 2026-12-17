#if !os(macOS)
import Foundation

// iOS and iPadOS have no IOKit HID or CoreAudio HAL for apps. The DualSense audio-haptics adapters that need them
// (USBPadHID, BluetoothHapticsSender, HapticsOutputUnit) are macOS-only and find no pad here, so StreamSession plays
// the console's haptics as GameController rumble instead. These stand-ins keep the shared logic's types compiling.

/// IOKit's result code (`kern_return_t`).
typealias IOReturn = Int32
let kIOReturnSuccess: IOReturn = 0

/// Stands in for IOKit's HID device handle; always nil on iOS (no pad is ever found through HID).
typealias IOHIDDevice = AnyObject
#endif

#if !os(macOS)
/// CoreAudio HAL's device ID; only ever 0 (the system's route) on iOS.
typealias AudioDeviceID = UInt32
#endif
