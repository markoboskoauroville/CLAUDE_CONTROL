# momentaryupdates

16.11.2026, Marko: "Please build a menu bar item which is going to be run as soon as any of Claude's code sessions are running, which is called Claude Control. And I can pause all the tasks which are happening and also resume them. Play pause button, simple."

16.11.2026, Marko: "Please expand the pause to macro recorder and Queen. All our tools need to be paused at the same time and need to have this kind of API calls to be stopped."

16.11.2026 (Marko, 16.11.2026): "Please with all my apps on the menu bar, make a comprehensive pop-up menu. When I hover over, I want to see what is it and what is it doing." and "for my apps always make a pipes before and after so I know where one app ends and other begins."
**Status:** saved first; building in v2 (HoverCard kit; pipes in StatusBand).

16.11.2026, Marko: "Please fix this Claude pausing and running thing. At the top I need to have Claude running, Claude paused. So I understand what's running, what's paused. Now I don't know what's running, what's paused. It's so stupid."
**Status:** saved first; v4: words "CLAUDE ▶ RUNNING" / "CLAUDE ❚❚ PAUSED" plus any differing tool ("· MACRO ❚❚ PAUSED"), item forced visible, menu with per-thing Pause/Resume.

5.12.2026, Marko: "my connection is coming on and offline; Claude Control Mantra is automatically going into pause; system in a mess from the first session."
**Status:** saved first; root cause and guards in v8 (LESSONS 5.12.2026).

5.12.2026, Marko: "Claude Control should recognize all sessions running and I can pause individual session or pause all."
**Status:** saved first; building in v8 (session list with names in the menu, per-session Pause/Resume, `claudectl pause|resume <pid|name>`, `claudectl list [--json]`).

5.12.2026, Marko: "again some strange characters are appearing at the bottom of the iTerm"
**Status:** saved first; v8 (the shell above a session is held during a pause, so the terminal never goes back to the prompt and echoes mouse reports).

5.12.2026, Marko (relayed): Queen is retired; never use or restart it.
**Status:** saved first; v8 skips any tool named Queen and never calls its API.

13.12.2026, Marko: "With our application, which is still not finished, at the top, Claude Control (Mantra) is not finished with features. Last I requested an update, this, and I'm going to click on that icon. There will be the first button, a resume session, and then it's going to open Claude in iTerm and start everything as we didn't restart. It needs to do as we didn't restart."
**Status:** saved first; v11: RESUME SESSIONS is the first menu item; each session reopens in its own iTerm tab and folder with `claude --resume <id> "resume sessions"`; a shutdown/restart keeps every open session to be resumed.
- "The green thing, green play or whatever pause, whatever is there, needs just to have circle around it in a copper color. So circle it and remove pipes." (15.12.2026) - v12: a 1.5 pt copper ring (#e8a07a, COPPER skin) round the symbol (a pill round longer words), no pipes, no dark band.
- "for the icon, it is not good this icon when you put circle around the play button. Always for my icons everything must be 100% centered, vertical and horizontal ... even one pixel off is not acceptable." (15.12.2026) - v13: play and pause are drawn shapes (triangle by its centroid, bars by their box) in an 18 pt copper ring centred in a 20 pt band on whole pixels; the alarm turns the ring red instead of adding "!".

## 15.12.2026
> "Any other suspects which can cause this kind of delays and problems you simply need to check the code and fix the bugs with your worker."

v14: one look at the processes every 3 s instead of three. **Status:** pushed, installed when the master releases the Mac.
