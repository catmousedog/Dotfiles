// TrayService.qml
// Tray items, minus the ones whose app says they don't need to be shown.

pragma Singleton

import Quickshell
import Quickshell.Services.SystemTray
import QtQuick

Singleton {
    readonly property var items: SystemTray.items.values.filter(i => i.status !== Status.Passive)
}
