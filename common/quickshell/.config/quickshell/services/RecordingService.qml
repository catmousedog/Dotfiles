// RecordingService.qml
// Recording mode of the desktop (hosts/desktop/.../hypr/recording.lua): the bar
// hides on the recording workspace, unless a special workspace (scratchpad) is
// open on top of it. Hyprland writes the state to $XDG_RUNTIME_DIR/recording-mode
// and this watches the file, so it also picks it up after a restart.

pragma Singleton

import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import QtQuick

Singleton {
    id: root

    // id of the recording workspace, -1 while recording mode is off
    property int workspace: -1

    // monitor name -> name of the special workspace open on it ("" when none)
    property var specials: ({})

    function hidesBar(screen: var): bool {
        if (workspace < 1)
            return false;
        const monitor = Hyprland.monitorFor(screen);
        if (!monitor || monitor.activeWorkspace?.id !== workspace)
            return false;
        const special = specials[monitor.name] ?? monitor.lastIpcObject?.specialWorkspace?.name ?? "";
        return special === "";
    }

    FileView {
        path: Quickshell.env("XDG_RUNTIME_DIR") + "/recording-mode"
        watchChanges: true
        printErrors: false
        onFileChanged: reload()
        onLoaded: {
            const match = text().match(/^workspace=(-?\d+)$/m);
            root.workspace = match ? parseInt(match[1]) : -1;
        }
        onLoadFailed: root.workspace = -1
    }

    Connections {
        target: Hyprland

        // activespecial>>NAME,MONITOR, NAME is empty when it closes
        function onRawEvent(event) {
            if (event.name !== "activespecial")
                return;
            const [name, monitor] = event.parse(2);
            const specials = Object.assign({}, root.specials);
            specials[monitor] = name;
            root.specials = specials;
        }
    }
}
