// Barbox.qml
// A box on the bar: a GradientFrame that is always lit, with the border and rounding of
// Hyprland's windows.

import QtQuick
import qs.services

GradientFrame {
    // the config value is used until hyprctl answers
    borderWidth: HyprlandService.borderSize || ConfigService.get("common.theme.borderWidth")
    radius: HyprlandService.rounding
    lit: true
}
