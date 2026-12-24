#!/bin/zsh
# opens the picker popup (plugin action "park.list")
exec "${HERDR_BIN_PATH:-herdr}" plugin pane open --plugin park --entrypoint picker --placement popup --focus >/dev/null
