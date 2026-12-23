// Left.qml

import QtQuick
import QtQuick.Layouts
import qs.services
import qs.components.generic

Barbox {
    id: root

    implicitHeight: parent.height
    implicitWidth: row.implicitWidth + implicitHeight
    anchors.left: parent.left

    RowLayout {
        id: row
        anchors.horizontalCenter: parent.horizontalCenter
        height: parent.height
        spacing: ConfigService.get("common.bar.spacing")

        // full height, so scrolling at the screen edge works too
        WorkspaceIndicator {
            Layout.fillHeight: true
        }

        Separator {
            vertical: true
            visible: temperature.visible
        }

        TemperatureIndicator {
            id: temperature
        }

        Separator {
            vertical: true
            visible: tray.visible
        }

        TrayIndicator {
            id: tray
            iconSize: Math.round(root.height * 0.65)
        }
    }
}
