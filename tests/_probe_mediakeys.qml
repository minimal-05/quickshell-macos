import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

ShellRoot {
    id: root

    property int volumeUps: 0
    property int brightnessUps: 0

    Connections {
        target: Cocoa.MediaKeys
        function onVolumeUp() { root.volumeUps++; }
        function onBrightnessUp() { root.brightnessUps++; }
    }

    IpcHandler {
        target: "mediakeys"

        function check(): string {
            return "ok " + Cocoa.MediaKeys.trusted;
        }

        function counts(): string {
            return root.volumeUps + " " + root.brightnessUps;
        }

        function triggerVol(): string {
            Cocoa.MediaKeys.handleMediaKey(0, 10, false);
            return String(root.volumeUps);
        }

        function triggerBright(): string {
            Cocoa.MediaKeys.handleMediaKey(2, 10, false);
            return String(root.brightnessUps);
        }
    }
}
