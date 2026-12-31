import Quickshell.Io
import QtQuick

// Owned by the window so switching groups cannot interrupt a write.
Process {
    required property string scriptPath
    required property var setting
    readonly property bool dynamicChoices: setting.type === "files" || setting.type === "folders"
    property var options: setting.options ?? []
    property var confirmed: null
    property var pending: null
    property bool busy: false
    property int writeCode: 0
    property string message: ""
    property bool failed: false
    readonly property string displayed: pending ?? confirmed ?? ""

    stdout: StdioCollector { id: output }

    function refresh() {
        if (busy) return
        busy = true
        failed = false
        message = "Loading…"
        exec([scriptPath, dynamicChoices ? "choices" : "get", setting.id])
    }

    function save(value) {
        if (busy || confirmed === null) return
        busy = true
        pending = value
        failed = false
        message = "Saving…"
        exec([scriptPath, "set", setting.id, value])
    }

    function finish(result, error) {
        failed = error
        message = result
        pending = null
        busy = false
    }

    // FailedToStart only emits runningChanged. Normal completion emits exited first.
    onRunningChanged: {
        if (!running && busy)
            finish(command[1] === "set" ? "Could not start save" : "Could not verify value", true)
    }

    onExited: (code, status) => {
        const ok = status === 0 && code === 0
        if (command[1] === "choices") {
            options = ok && output.text ? output.text.replace(/\n$/, "").split("\n") : []
            exec([scriptPath, "get", setting.id])
        } else if (command[1] === "set") {
            // The write may have committed before a post-command failed.
            writeCode = status === 0 ? code : -1
            exec([scriptPath, "get", setting.id])
        } else if (!ok) {
            finish("Could not verify value", true)
        } else {
            const previous = confirmed
            confirmed = output.text
            if (dynamicChoices && !options.length)
                finish("No choices available", true)
            else if (pending === null)
                finish("", false)
            else if (confirmed !== pending)
                finish(writeCode === 0 ? "Stored value differs" : "Not saved", true)
            else if (writeCode === 3)
                finish("Saved · Could not apply", true)
            else if (writeCode !== 0)
                finish(confirmed !== previous ? "Value stored · Command failed" : "Save failed", true)
            else
                finish(setting.post_command ? "Saved · Live update unverified" : "Saved", false)
        }
    }
}
