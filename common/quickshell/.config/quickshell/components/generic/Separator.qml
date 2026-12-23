// Separator.qml
// Thin line between rows, or between columns with vertical: true

import QtQuick
import QtQuick.Layouts
import qs.config

Rectangle {
    property bool vertical: false

    Layout.fillWidth: !vertical
    Layout.fillHeight: vertical
    Layout.topMargin: vertical ? 8 : 4
    Layout.bottomMargin: vertical ? 8 : 4
    Layout.leftMargin: vertical ? 0 : 8
    Layout.rightMargin: vertical ? 0 : 8
    implicitWidth: vertical ? 1 : 0
    implicitHeight: vertical ? 0 : 1
    color: vertical ? Theme.surface_hi : Theme.surface_alt
}
