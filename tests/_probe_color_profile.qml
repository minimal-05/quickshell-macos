import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

ShellRoot {
    id: root

    readonly property bool _touch: Cocoa.ColorProfile.supported

    IpcHandler {
        target: "colorprofile"

        function check(): string {
            if (!Cocoa.ColorProfile.supported) return "unsupported";
            return "ok";
        }

        function get(): string {
            return Cocoa.ColorProfile.activeProfile;
        }

        function isWideGamut(): string {
            return Cocoa.ColorProfile.isWideGamut ? "true" : "false";
        }

        function count(): string {
            return String(Cocoa.ColorProfile.availableProfiles.length);
        }

        function reset(): string {
            const ok = Cocoa.ColorProfile.resetProfile();
            return ok ? "ok" : "fail";
        }

        function set(name: string): string {
            const ok = Cocoa.ColorProfile.setProfile(name);
            return ok ? "ok" : "fail";
        }
    }
}
