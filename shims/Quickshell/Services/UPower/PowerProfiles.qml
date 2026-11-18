pragma Singleton

// Quickshell.Services.UPower -- macOS compatibility shim.
//
// Mirrors qs::service::upower::PowerProfilesQml
// (quickshell/src/services/upower/powerprofiles.hpp).
// There is no power-profiles-daemon on macOS; the values come from
// Quickshell.Cocoa.Power, which watches NSProcessInfo for Low Power Mode and
// thermal changes and re-reads the pmset preferences on every power event.
//
// REAL:
//   profile               -- Low Power Mode on maps to PowerProfile.PowerSaver.
//                            On the MacBook Pros that expose High Power Mode,
//                            that mode on maps to Performance. Otherwise Balanced.
//                            Writing `profile` invokes qs-power-mode (via pmset).
//   hasPerformanceProfile -- true only when the machine has a High Power Mode
//                            setting at all (what `pmset -g` lists as
//                            highpowermode). False on every other Mac.
//   degradationReason     -- HighTemperature while NSProcessInfo.thermalState
//                            is serious or critical, the two levels at which
//                            macOS is actually throttling; None otherwise.
//   holds                 -- permanently []. No daemon, so no application holds.

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

Singleton {
    id: root

    property int profile: root._derivedProfile
    readonly property bool hasPerformanceProfile: Cocoa.Power.hasHighPowerMode
    readonly property int degradationReason: Cocoa.Power.thermalState >= Cocoa.Power.Serious
        ? PerformanceDegradationReason.HighTemperature
        : PerformanceDegradationReason.None
    readonly property var holds: []

    readonly property int _derivedProfile: Cocoa.Power.lowPowerMode ? PowerProfile.PowerSaver
        : Cocoa.Power.highPowerMode ? PowerProfile.Performance
        : PowerProfile.Balanced

    Process {
        id: _setter
        property string targetMode: ""
        command: ["qs-power-mode", targetMode]
        onExited: {
            if (Cocoa.Power)
                Cocoa.Power.refresh();
        }
    }

    function setProfile(target: int): void {
        const modeStr = target === PowerProfile.PowerSaver ? "saver"
            : target === PowerProfile.Performance ? "performance" : "balanced";
        _setter.running = false;
        _setter.targetMode = modeStr;
        _setter.running = true;
    }

    // Restore the binding a write broke, so the property keeps tracking the system.
    onProfileChanged: {
        if (root.profile === root._derivedProfile)
            return;
        const target = root.profile;
        root.setProfile(target);
        Qt.callLater(() => {
            root.profile = Qt.binding(() => root._derivedProfile);
        });
    }
}
