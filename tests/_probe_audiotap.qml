import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Cocoa as Cocoa

ShellRoot {
    id: root

    property int frames50: 0
    property int frames24: 0
    property int analyzerFrames: 0
    property var lastFrame: null
    property var lastNonZeroV: null
    property var seenEvents: []

    Connections {
        target: Cocoa.AudioTap
        function onBands50Changed() {
            if (Cocoa.AudioTap.bands50.length === 50) root.frames50++;
        }
        function onBands24Changed() {
            if (Cocoa.AudioTap.bands24.length === 24) root.frames24++;
        }
        function onAnalyzerFrame(frame) {
            if (frame && frame.b && frame.b.length === 24) {
                root.analyzerFrames++;
                root.lastFrame = frame;
                if (frame.v) root.lastNonZeroV = frame.v;
                if (frame.e && frame.e.length > 0) {
                    for (let i = 0; i < frame.e.length; i++)
                        root.seenEvents.push(frame.e[i]);
                }
            }
        }
    }

    IpcHandler {
        target: "audiotap"

        function check(): string {
            if (!Cocoa.AudioTap.supported) return "unsupported";
            Cocoa.AudioTap.demandBands50(1);
            Cocoa.AudioTap.demandBands24(1);
            Cocoa.AudioTap.demandAnalyzer(1);
            const activeOn = Cocoa.AudioTap.active;
            const denied = Cocoa.AudioTap.permissionDenied;
            Cocoa.AudioTap.demandBands50(-1);
            Cocoa.AudioTap.demandBands24(-1);
            Cocoa.AudioTap.demandAnalyzer(-1);
            const activeOff = Cocoa.AudioTap.active;
            return JSON.stringify({
                supported: Cocoa.AudioTap.supported,
                activeOn: activeOn,
                activeOff: activeOff,
                denied: denied
            });
        }

        function start(): string {
            root.frames50 = 0;
            root.frames24 = 0;
            root.analyzerFrames = 0;
            root.lastFrame = null;
            root.lastNonZeroV = null;
            root.seenEvents = [];
            Cocoa.AudioTap.demandBands50(1);
            Cocoa.AudioTap.demandBands24(1);
            Cocoa.AudioTap.demandAnalyzer(1);
            return Cocoa.AudioTap.active ? "active" : "inactive";
        }

        function stats(): string {
            return JSON.stringify({
                active: Cocoa.AudioTap.active,
                denied: Cocoa.AudioTap.permissionDenied,
                frames50: root.frames50,
                frames24: root.frames24,
                analyzerFrames: root.analyzerFrames,
                b50Len: Cocoa.AudioTap.bands50.length,
                b24Len: Cocoa.AudioTap.bands24.length,
                lastV: root.lastNonZeroV,
                eventsCount: root.seenEvents.length,
                lastFrame: root.lastFrame
            });
        }

        function stop(): string {
            Cocoa.AudioTap.demandBands50(-1);
            Cocoa.AudioTap.demandBands24(-1);
            Cocoa.AudioTap.demandAnalyzer(-1);
            return Cocoa.AudioTap.active ? "active" : "inactive";
        }
    }
}
