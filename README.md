# PermPilot

Approve Claude Code's permission prompts from anywhere on your desktop — across
every session you have running at once.

Claude Code asks before it writes a file or runs a command, but that prompt only
exists inside its terminal. If you alt-tabbed into a game, a browser or your IDE,
the session just sits there waiting and you don't know it. And if you're running
three sessions on three different tasks, you have to go hunting for which one
stopped.

PermPilot puts every one of those prompts into a single window. When any session
is about to touch something, the window pulls itself to the front and shows one
card per pending request — labelled with the session it came from and what that
session is working on. Answer them individually, in any order. Each answer
releases that session instantly, from whatever window you were in.

```
╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
 PERMPILOT                                   2 pending across 2 sessions

 ┌────────────────────────────────────────────────────────────────────────┐
 │ ❯ riftline-demo~a1b2c3   [Write]                                 04:58 │
 │   add a model profile type and wire it into the loader                 │
 │                                                                        │
 │   Do you want to create modelProfile.ts?                               │
 │   src/models/modelProfile.ts                                           │
 │   ┌──────────────────────────────────────────────────────────────────┐ │
 │   │ New contents                                                     │ │
 │   │ + export interface ModelProfile {                                │ │
 │   │ +   id: string;                                                  │ │
 │   │ + }                                                              │ │
 │   └──────────────────────────────────────────────────────────────────┘ │
 │   [ 1.  Yes ] [ 2.  Yes, allow all in this session ] [ 3.  No ]        │
 └────────────────────────────────────────────────────────────────────────┘
 ┌────────────────────────────────────────────────────────────────────────┐
 │   solis-agent~d4e5f6    [Bash]                                   04:52 │
 │   run the test suite before deploying                                  │
 │                                                                        │
 │   Do you want to run npm test -- --run                                 │
 │   ...                                                                  │
 └────────────────────────────────────────────────────────────────────────┘

 ↑/↓ or Tab pick a request - 1 approve - 2 approve all in that session
 - 3 reject - A approve everything - Esc reject selected
```

## How it works

PermPilot registers a [`PreToolUse` hook](https://docs.claude.com/en/docs/claude-code/hooks)
in `~/.claude/settings.json`. Claude Code pipes each pending tool call to the hook
on stdin and **blocks until the hook exits** — so approval is genuinely
synchronous, not a notification you acknowledge after the fact.

Every session runs its own hook process, but the hooks don't own windows. Each one
posts its request into a shared queue and waits:

```
Claude Code session A ──> hook ──┐
Claude Code session B ──> hook ──┼──> queue ──> PermPilot console (one window)
Claude Code session C ──> hook ──┘                     │
              ▲                                        │
              └──────────── verdict ───────────────────┘
```

A single console process (guarded by a named mutex) renders the queue, and writes
each verdict back. The waiting hook picks it up and answers Claude Code:

| You pick | Hook returns | Effect |
| --- | --- | --- |
| 1. Yes | `permissionDecision: allow` | That one call runs |
| 2. Yes, allow all in this session | `allow` + a session grant | Every later call from *that session only* is auto-approved |
| 3. No | `permissionDecision: deny` | Claude is told you rejected it and asks what to do instead |
| *timeout* | nothing | Falls back to the normal terminal prompt |

Sessions stay isolated: approving everything in session A never approves anything
in session B.

The queue is plain files rather than pipes, so a console crash can't wedge a
session — the hook simply reaches its own deadline and hands the prompt back to
the terminal. Errors, timeouts and unparseable payloads all fail open the same
way. The console hides itself when the queue empties and exits once idle.

## Install

```powershell
git clone https://github.com/Everaldtah/permpilot.git
cd permpilot
.\install.ps1
```

Then restart Claude Code so it reloads `settings.json`.

Options:

```powershell
.\install.ps1 -Tools Write,Edit,MultiEdit   # file edits only, never prompt for shell commands
.\install.ps1 -TimeoutSeconds 600           # give yourself 10 minutes to answer
.\install.ps1 -NoRegister                   # install but don't touch settings.json yet
.\install.ps1 -Uninstall
```

`install.ps1` backs up `settings.json` to `settings.json.permpilot-backup` before
editing, and leaves every hook you already had in place.

## Try it

```powershell
Test-PermPilot        # queues two demo requests from two pretend sessions
```

Alt-tab away first — the console should surface on its own. Nothing is executed
whichever button you press.

## Commands

| Command | What it does |
| --- | --- |
| `Get-PermPilotStatus` | Installed? registered? console running? how many requests queued |
| `Get-PermPilotQueue` | What's waiting right now, and which session it came from |
| `Disable-PermPilot` / `Enable-PermPilot` | Toggle the window without unregistering the hook |
| `Set-PermPilotConfig` | Change tools, timeout, sound, focus behaviour |
| `Clear-PermPilotSession` | Revoke every "allow all in this session" grant |
| `Stop-PermPilotConsole` | Close the console; it relaunches on the next request |
| `Register-PermPilotHook` / `Unregister-PermPilotHook` | Manage the `settings.json` entry |
| `Get-PermPilotLog` | Tail the decision log |

## Configuration

`~/.permpilot/config.json`:

```json
{
  "enabled": true,
  "tools": ["Write", "Edit", "MultiEdit", "NotebookEdit", "Bash", "PowerShell"],
  "timeoutSeconds": 300,
  "stealFocus": true,
  "sound": true,
  "maxPreviewLines": 400,
  "cardPreviewLines": 14,
  "consoleIdleExitSeconds": 120,
  "hideConsoleWindow": true,
  "showSessionTask": true,
  "neverPrompt": ["^\\s*git\\s+(status|diff|log|show|branch)\\b"]
}
```

- **tools** — which tool calls open the console. Changing this needs a
  `Register-PermPilotHook` afterwards to sync the matcher in `settings.json`.
- **stealFocus** — pull the console to the foreground. Set `false` if you'd rather
  it appear on top without taking focus.
- **neverPrompt** — regexes matched against `Bash`/`PowerShell` commands. Matches
  skip the console and fall through to Claude Code's own rules, so read-only
  commands don't interrupt you.
- **cardPreviewLines** — how much of each diff to show per card before it's
  truncated. Long previews scroll inside the card.
- **showSessionTask** — label each card with what that session is working on,
  read from the first message in its transcript.
- **hideConsoleWindow** — hide the PowerShell window behind the console. Set
  `false` if antivirus interferes with the hidden window.
- **timeoutSeconds** — after this a request expires and the prompt returns to the
  terminal. The hook's `settings.json` timeout is kept 15s above this.

PermPilot respects the mode you set inside Claude Code: in `acceptEdits`, `plan`,
or `bypassPermissions` mode it stays out of the way entirely.

## Notes and limits

- **Windows + PowerShell 5.1 or later.** The console is WPF.
- **Exclusive-fullscreen games** can't be drawn over by any normal window. Use
  borderless/windowed-fullscreen — nearly every modern title supports it — and
  the console will surface correctly.
- **Approving bypasses Claude Code's permission rules for that call** — that is
  the point, you approved it — so treat a card the way you'd treat the terminal
  prompt. Read the diff before clicking.
- Session grants live in `%LOCALAPPDATA%\PermPilot\sessions`, keyed by Claude
  Code's session id, so they lapse naturally when you start a new session.
- Closing the console by hand doesn't auto-deny anything. Pending requests time
  out in their own hooks and reappear in their terminals.

## License

MIT
