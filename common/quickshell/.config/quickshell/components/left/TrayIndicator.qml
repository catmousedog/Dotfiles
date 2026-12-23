// TrayIndicator.qml
// Left click: the app's menu, right click: the app's own click action.
// Not the other way around: some apps (Steam) only have a menu.

import QtQuick
import QtQuick.Layouts
import Quickshell.Widgets
import qs.services
import qs.components.generic

Barbox {
    id: root

    implicitHeight: parent.height
    implicitWidth: row.implicitWidth + implicitHeight
    visible: TrayService.items.length > 0

    RowLayout {
        id: row
        anchors.centerIn: parent
        spacing: ConfigService.get("left.tray.spacing")

        Repeater {
            model: TrayService.items

            delegate: IconImage {
                id: trayItem

                required property var modelData

                implicitSize: Math.round(root.implicitHeight * 0.6)
                source: modelData.icon

                MouseArea {
                    anchors.fill: parent
                    acceptedButtons: Qt.LeftButton | Qt.RightButton
                    cursorShape: Qt.PointingHandCursor
                    onClicked: mouse => {
                        if (mouse.button === Qt.RightButton || !trayItem.modelData.hasMenu)
                            trayItem.modelData.activate();
                        else
                            popup.toggle();
                    }
                }

                Popup {
                    id: popup
                    anchorItem: trayItem
                    growRight: true
                    title: trayItem.modelData.title

                    TrayMenu {
                        // only while open, so the app fills it in fresh
                        menu: popup.visible ? trayItem.modelData.menu : null
                        onTriggered: popup.close()
                    }
                }
            }
        }
    }
}
