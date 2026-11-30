// Acceptance probe for Quickshell.Cocoa.SessionLock.
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

ShellRoot {
    readonly property bool _touch: Cocoa.SessionLock.isSecure

    IpcHandler {
        target: "lock"

        function check(): string {
            const sl = Cocoa.SessionLock;
            if (sl === undefined) return "undefined";
            if (typeof sl.isLocked !== "boolean") return "isLocked not boolean";
            if (typeof sl.isSleeping !== "boolean") return "isSleeping not boolean";
            if (sl.isSecure !== true) return "isSecure not true";
            return "ok";
        }

        function isLocked(): bool {
            return Cocoa.SessionLock.isLocked;
        }

        function isSecure(): bool {
            return Cocoa.SessionLock.isSecure;
        }
    }
}
