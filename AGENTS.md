# Agent Instructions

## install.sh rules
- **Keep "Last updated" current:** Whenever `install.sh` is modified, update the `# Last updated:` date and time in the header comment at the top of `install.sh` to the current local date and time (run `date "+%Y-%m-%d %H:%M %Z"`), for example `# Last updated: 2026-12-22 08:00 CST`.
- **Verify before committing:** Run `bash -n install.sh` and `bash tests/test.sh` after any change to `install.sh` or `bin/pinger`.

## Copy terminology
- **Say "Pinger client":** Refer to the thing that pings Pinger as the "Pinger client". Never single out Hubitat unless the text is specifically about Hubitat.
- **Say "Device ID":** Write "Device ID" (capital D, capital ID) in all user-facing text.
- **Say "notification", not "alert":** In user-facing text, docs, and READMEs, use "notification" / "notifications" instead of "alert" / "alerts".

## Release rules
- In Pinger, any time a CLI release is tagged in usepinger/install, the same agent session updates public/cli/latest.json in usepinger/usepinger.com with the new version and install command (no deploy step required by this rule).
