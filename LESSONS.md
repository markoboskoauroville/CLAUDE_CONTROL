# LESSONS

- 16.11.2026: never SIGSTOP the app that owns an input lock (Macro Recorder): pause it through its API.
- The session that runs `claudectl pause` is itself under a Claude root: the CLI excludes its own pid and anything with "claudectl" in its command line.
- Nothing can be compiled on the Mac: test the CLI on a dummy tree from the release build.

## Lesson: hover card and pipes (16.11.2026)
Poll the mouse (macOS draws a status item once per display, only one copy owns the button, so a tracking area misses the other display). The panel needs `titleVisibility = .hidden` for the one-title guard. A non-activating NSPanel at statusBar+1 never takes focus. Pipes for text items: attributed title; for icon items: pipedIcon + rightPipe; for view items: drawPipes or PipesView.

## Lesson: say which thing (16.11.2026)
A bare "RUNNING 1" says nothing when several things can be paused. Every word names its subject (CLAUDE, QUEEN, MACRO); show only what differs. Verify the item with `screencapture -x -D 2` (display 2 = MacBook here) cropped to the right half of the top strip.

## Lesson: SIGSTOP on a terminal's foreground job is not a pause (5.12.2026)
- The shell above it is waiting for it. It sees the stop, takes the terminal back, and after SIGCONT the job runs in the background until its next read from the terminal, where the kernel stops it again (SIGTTIN, "suspended (tty input)"). Stop the shell first and continue it last; then it never notices.
- Proof of which stop it was: only the processes of the terminal's foreground group were in T, the session's own Bash children (their own sessions, no terminal) were running; a pause by this app stops those too. And `ps -o pgid,tpgid`: tpgid was the shell's.
- A state file must never be the only memory of a SIGSTOP. Read `ps`; write the file before the signal; treat a failed `ps` as "unknown", never as "nothing there".
- Do not continue a stopped sibling `-zsh` of a job: it is zsh's holder for the rest of a function.
- The dummy tree test of v1 had no terminal and no shell above it, so it could not show any of this. Test a terminal thing in a pty.
- Terminal modes cannot be read from outside, so "restore the modes" is not possible; keeping the terminal with the program (shell held) needs no restore.

## Lesson: a restart is not a close (13.12.2026)
A shutdown kills the sessions while this app is still alive and watching: v9 wrote them down as "ended" (closed), so after the restart there was nothing to bring back. Catch NSWorkspace.willPowerOffNotification, keep every live session as "interrupted", and stop following ps until the machine is gone. A first prompt for a resumed session goes on the command line (`claude --resume <id> 'prompt'`), placed before variadic options like --add-dir.

## Lesson: one look, many readers (15.12.2026)
Functions that each read `ps` for themselves are fine in the CLI and expensive in a 3 s timer. Take the picture once and pass it on.
