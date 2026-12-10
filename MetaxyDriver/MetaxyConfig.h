// SPDX-License-Identifier: GPL-3.0-only
// Build-time customization of unmodified BlackHole v0.7.1.
// kDriver_Name derives the device UID (Between_UID); it stays for saved routes.
#define kDriver_Name "Between"
#define kHas_Driver_Name_Format false
#define kDevice_Name "Metaxy"
#define kDevice2_Name "Metaxy Mirror"
#define kPlugIn_BundleID "audio.between.VirtualMicrophone"
#define kPlugIn_Icon "Metaxy.icns"
#define kManufacturer_Name "Metaxy"
#define kNumber_Of_Channels 2
#define kDevice2_IsHidden true
// Do not offer the loopback as the system sound-effects output.
#define kCanBeDefaultSystemDevice false
// A distinct factory symbol and UUID allow coexistence with BlackHole.
#define BlackHole_Create Between_Create
