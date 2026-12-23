// WorkspaceIndicator.qml
// Scroll: move up/down the watrix grid, shift + scroll: left/right

import QtQuick
import Quickshell
import qs.config
import qs.services
import qs.components.generic

Item {
    // the arrows differ in width: a fixed one keeps the bar still
    implicitWidth: label.font.pointSize * 1.6

    // a MouseArea, because WheelHandler only takes one orientation
    MouseArea {
        property real last: 0

        anchors.fill: parent
        acceptedButtons: Qt.NoButton
        onWheel: wheel => {
            // one step per 250 ms, touchpads send a burst of events
            if (Date.now() - last < 250)
                return;
            last = Date.now();
            const horizontal = wheel.angleDelta.y === 0 || KeyboardService.shiftScrollAt > Date.now() - 150;
            const delta = wheel.angleDelta.y !== 0 ? wheel.angleDelta.y : wheel.angleDelta.x;
            const dir = horizontal ? (delta > 0 ? "left" : "right") : (delta > 0 ? "up" : "down");
            Quickshell.execDetached([Quickshell.env("HOME") + "/.config/hypr/scripts/watrix.fish", "workspace", dir]);
        }
    }

    Bartext {
        id: label
        anchors.centerIn: parent
        text: getIcon()
        font.weight: 1000

        function getIcon() {
            let id = WorkspaceService.activeWorkspace?.id ?? -1;
            if (id == -1)
                return "";

            id = (id - 1) % 9;

            const icons = ["󰁛", "󰁝", "󰁜", "󰁍", "", "󰁔", "󰁂", "󰁅", "󰁃"];
            return icons[id];
        }
    }
}
