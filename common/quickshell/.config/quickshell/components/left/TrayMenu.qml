// TrayMenu.qml
// Rows of a tray app's menu, for in a Popup. Submenus unfold in place.

import QtQuick
import QtQuick.Layouts
import Quickshell
import qs.components.generic

ColumnLayout {
    id: root

    property var menu: null
    property int indent: 0

    // an entry was clicked, in this menu or a submenu
    signal triggered

    Layout.fillWidth: true
    spacing: 2

    QsMenuOpener {
        id: opener
        menu: root.menu
    }

    Repeater {
        model: opener.children

        delegate: ColumnLayout {
            id: entry
            required property var modelData
            readonly property bool checked: modelData.checkState !== Qt.Unchecked
            property bool open: false

            Layout.fillWidth: true
            spacing: 2

            Separator {
                visible: entry.modelData.isSeparator
            }

            MenuRow {
                visible: !entry.modelData.isSeparator
                clickable: entry.modelData.enabled
                dimmed: !entry.modelData.enabled
                active: entry.checked || entry.open
                indent: root.indent
                icon: {
                    switch (entry.modelData.buttonType) {
                    case QsMenuButtonType.CheckBox:
                        return entry.checked ? "󰄲" : "󰄱";
                    case QsMenuButtonType.RadioButton:
                        return entry.checked ? "󰐾" : "󰐽";
                    }
                    return "";
                }
                text: entry.modelData.text
                detail: entry.modelData.hasChildren ? (entry.open ? "󰅀" : "󰅂") : ""
                onClicked: {
                    if (entry.modelData.hasChildren) {
                        entry.open = !entry.open;
                        return;
                    }
                    entry.modelData.triggered();
                    root.triggered();
                }
            }

            // by file name: a component can't contain itself directly
            Loader {
                id: submenu
                Layout.fillWidth: true
                visible: entry.open
                active: entry.open
                onActiveChanged: if (active)
                    setSource("TrayMenu.qml", {
                        menu: entry.modelData,
                        indent: root.indent + 16
                    })

                Connections {
                    target: submenu.item

                    function onTriggered() {
                        root.triggered();
                    }
                }
            }
        }
    }
}
