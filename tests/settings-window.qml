import Quickshell
import QtQuick
import QtQuick.Controls
import "SettingsApp"

ShellRoot {
    SettingsWindow { id: window; visible: true }

    function control(item, type) {
        if (item.visible && item instanceof type) return item
        for (const child of item.children) {
            const match = control(child, type)
            if (match) return match
        }
        return null
    }

    Timer {
        interval: 20
        repeat: true
        running: true
        property int step: 0
        onTriggered: {
            const blur = window.values.blur_effect
            const choice = window.values.choice
            const toggle = window.values.toggle
            if (!blur || !choice || !toggle) return
            const input = control(window.contentItem, TextInput)
            const box = control(window.contentItem, ComboBox)
            const button = control(window.contentItem, Switch)
            if (step === 0) {
                if (!blur.busy || input.enabled) return
                blur.save("9x9")
                step++
                return
            }
            if (blur.busy || choice.busy || toggle.busy) return
            switch (step) {
            case 1:
                if (input.text !== "50x30" || button.checked || box.currentIndex !== 0) return
                input.clear()
                input.insert(0, "bad")
                input.accepted()
                button.click()
                break
            case 2:
                if (!blur.failed || input.text !== "50x30" || button.checked || toggle.message !== "Not saved") return
                input.clear()
                input.insert(0, "0x0")
                input.accepted()
                blur.save("2x2")
                box.incrementCurrentIndex()
                if (box.enabled || input.enabled || !button.enabled) return
                window.selectedGroupIndex = 1
                break
            case 3:
                if (blur.message !== "Saved" || choice.message !== "Saved · Could not apply") return
                window.selectedGroupIndex = 0
                break
            case 4:
                if (!box || box.currentIndex !== 1 || input.text !== "0x0") return
                window.scriptPath += "-missing"
                button.click()
                break
            case 5:
                if (button.checked || !button.enabled || toggle.message !== "Could not start save") return
                window.visible = false
                window.scriptPath = window.scriptPath.replace(/-missing$/, "")
                window.visible = true
                break
            case 6:
                if (!input || input.text !== "0x0" || box.currentIndex !== 1 || toggle.message) return
                box.decrementCurrentIndex()
                button.click()
                break
            case 7:
                if (box.currentIndex !== 1 || !choice.failed || !button.checked) return
                if (toggle.message !== "Saved · Live update unverified") return
                console.log("Settings window checks passed")
                Qt.quit()
            }
            step++
        }
    }
}
