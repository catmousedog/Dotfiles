// TrayIndicator.qml
// Left click: the app's menu, right click: the app's own click action.
// Not the other way around: some apps (Steam) only have a menu.

import QtQuick
import QtQuick.Layouts
import Quickshell.Widgets
import qs.services
import qs.components.generic

RowLayout {
    id: root

    property int iconSize: 20

    spacing: ConfigService.get("left.tray.spacing")
    visible: TrayService.items.length > 0

    Repeater {
        model: TrayService.items

        delegate: IconImage {
            id: trayItem

            required property var modelData

            implicitSize: root.iconSize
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
