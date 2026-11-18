import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

ShellRoot {
    id: root

    readonly property bool _touch: Cocoa.Brightness.supported

    IpcHandler {
        target: "brightness"

        function check(): string {
            if (!Cocoa.Brightness.supported) return "unsupported";
            return "ok";
        }

        function get(): string {
            return String(Cocoa.Brightness.brightness);
        }

        function increment(): string {
            Cocoa.Brightness.increment(0.05);
            return String(Cocoa.Brightness.brightness);
        }

        function decrement(): string {
            Cocoa.Brightness.decrement(0.05);
            return String(Cocoa.Brightness.brightness);
        }
    }
}
