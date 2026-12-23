#!/bin/sh
# Passes a Claude Code hook event to the DevSweep app.
# Only exit code 2 blocks a command. Everything else, including a missing or
# crashing app, ends in exit 0 so the agent can carry on.

input=$(cat)

# Most commands need no check, so don't start DevSweep for them.
# DevSweep looks more closely at the ones that get through.
if [ "$1" = "before-command" ]; then
  case "$input" in
    *xcodebuild*|*simctl*|*worktree*|*EnterWorktree*|*swift*|*docker*|*npm*|*yarn*|*bun*|*clone*) ;;
    *) exit 0 ;;
  esac
fi

for app in "$DEVSWEEP_APP" "$HOME/Applications/DevSweep.app" "/Applications/DevSweep.app"; do
  # Older versions have no hook command and would open a second app instead.
  if [ -n "$app" ] && [ -d "$app/Contents/Resources/claude-marketplace" ] && [ -x "$app/Contents/MacOS/DevSweep" ]; then
    printf '%s' "$input" | "$app/Contents/MacOS/DevSweep" hook "$1"
    [ $? -eq 2 ] && exit 2
    exit 0
  fi
done
exit 0
