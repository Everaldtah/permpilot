# PermPilot

Approve Claude Code's permission prompts from anywhere on your desktop.

Claude Code asks before it writes a file or runs a command — but that prompt only
exists inside the terminal. If you alt-tabbed into a game, a browser or your IDE,
the session just sits there waiting and you don't know it.

PermPilot moves that prompt onto your desktop. When Claude Code is about to touch
something, a topmost window pulls itself to the front, shows you the exact diff or
command, and waits. Pick an answer and it vanishes; Claude Code continues in the
same instant, from whatever window you were in.

```
╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
 PERMPILOT   src/models/modelProfile.ts                       04:58 left

 Do you want to create modelProfile.ts?

 ┌──────────────────────────────────────────────────────────────────┐
 │ New contents                                                     │
 │ + export interface ModelProfile {                                │
 │ +   id: string;                                                  │
 │ +   displayName: string;                                         │
 │ + }                                                              │
 └──────────────────────────────────────────────────────────────────┘

 ❯ 1.  Yes
   2.  Yes, allow all edits during this session
   3.  No, tell Claude what to do differently
```

## How it works

PermPilot registers a [`PreToolUse` hook](https://docs.claude.com/en/docs/claude-code/hooks)
in `~/.claude/settings.json`. Claude Code pipes the pending tool call to the hook
on stdin and **blocks until the hook exits** — so the approval is genuinely
synchronous, not a notification you acknowledge after the fact.

The hook renders the call, waits for you, and answers on stdout:

| You pick | Hook returns | Effect |
| --- | --- | --- |
| 1. Yes | `permissionDecision: allow` | The single call runs |
| 2. Yes, allow all | `allow` + a session flag | Every later call in the same session is auto-approved |
| 3. No | `permissionDecision: deny` | Claude is told you rejected it and asks what to do instead |
| *timeout* | nothing | Falls back to the normal terminal prompt |

It fails open: a crash, a bad payload, or an expired timer never blocks your
session — the prompt just reappears in the terminal where it always was.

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
editing it, and leaves every hook you already had in place.

## Try it

```powershell
Test-PermPilot        # demo prompt in 3 seconds - alt-tab away and watch it surface
```

## Commands

| Command | What it does |
| --- | --- |
| `Get-PermPilotStatus` | Installed? registered? enabled? how many session grants are live |
| `Disable-PermPilot` / `Enable-PermPilot` | Toggle the window without unregistering the hook |
| `Set-PermPilotConfig` | Change tools, timeout, sound, focus behaviour |
| `Clear-PermPilotSession` | Revoke every "allow all this session" grant |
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
  "neverPrompt": ["^\\s*git\\s+(status|diff|log|show|branch)\\b"]
}
```

- **tools** — which tool calls open the window. Changing this needs a
  `Register-PermPilotHook` afterwards to sync the matcher in `settings.json`.
- **stealFocus** — pull the window to the foreground. Set `false` if you'd rather
  it appear on top without taking focus (you then click it yourself).
- **neverPrompt** — regexes matched against `Bash`/`PowerShell` commands. Matches
  skip the window entirely and fall through to Claude Code's own rules, so
  read-only commands don't interrupt you.
- **timeoutSeconds** — after this the window closes and the prompt returns to the
  terminal. The hook's `settings.json` timeout is kept 15s above this.

PermPilot respects the mode you set inside Claude Code: in `acceptEdits`,
`plan`, or `bypassPermissions` mode it stays out of the way entirely.

## Notes and limits

- **Windows + PowerShell 5.1 or later.** The window is WPF.
- **Exclusive-fullscreen games** can't be drawn over by any normal window. Use
  borderless/windowed-fullscreen — nearly every modern title supports it — and
  the prompt will surface correctly.
- **Choosing "Yes" bypasses Claude Code's permission rules for that call** — that
  is the point, you approved it — so treat the window with the same care you'd
  treat the terminal prompt. Read the diff before clicking.
- Session grants live in `%LOCALAPPDATA%\PermPilot\sessions` and are keyed by
  Claude Code's session id, so they expire naturally when you start a new session.

## License

MIT
