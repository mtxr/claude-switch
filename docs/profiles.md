# Profiles in several terminals and directories

`csw use` changes the account for every terminal. To use different accounts in different terminals at once, csw points `CLAUDE_CONFIG_DIR` at the profile directory, because Claude Code keeps its login per config directory.

- `csw run work [-- <claude args>]` runs `claude` for that profile in this terminal only.
- `csw login work` does the same and reports whether a login is needed.
- `eval "$(csw env work)"` exports `CLAUDE_CONFIG_DIR` (and the profile's [environment variables](#profile-environment-variables)) in the current shell.

The first time a profile is used this way, csw seeds its Keychain entry from the live login if the profile is the active one and that token has not expired. Otherwise run `/login` inside claude once; Claude Code remembers it for that profile.

## Profile environment variables

A profile can carry environment variables that every Claude Code session of that profile gets, similar to direnv:

```bash
csw var set work ANTHROPIC_BASE_URL=https://gateway.example.com CLAUDE_CODE_USE_BEDROCK=1
csw var list work
csw var unset work CLAUDE_CODE_USE_BEDROCK
```

They are applied wherever csw starts or exports the profile:

- `csw run` and `csw login` set them before starting `claude`.
- `eval "$(csw env work)"` exports them with `CLAUDE_CONFIG_DIR`.
- The shell hook exports the variables of the profile it picks (from `.csw` or the active one) on every prompt, picks up changes made with `csw var`, and unsets them again when the shell leaves the profile or switches to another one.

Rules:

- Names must match `[A-Za-z_][A-Za-z0-9_]*`. `CLAUDE_CONFIG_DIR` and `__CSW_*` are reserved, since csw manages them. Values are a single line.
- A variable you already set yourself in the shell is never overwritten or removed by the hook; the hook only takes back what it exported (it tracks those names in `__CSW_VARS`). A variable the hook exported stays the hook's even if you change it by hand, so it is unset when the shell leaves the profile, as with direnv. `csw run` always applies the profile's value.
- When you export `CLAUDE_CONFIG_DIR` by hand, the hook stays out of the way and exports no profile variables either.
- `csw use` does not change running shells by itself; with the hook, the next prompt picks up the new active profile and its variables.
- The variables are stored in plain text in `~/.claude.<name>/csw.env` with mode `0600`, so they move with `rename` and go away with `delete`. Treat secrets there the way you would in a `.envrc`.

Claude Code also reads an `env` block from `settings.json` in the config directory (`~/.claude.<name>/settings.json`), which applies even when Claude Code is started without csw, for example by an IDE. Use that instead when you need the variable inside Claude Code only and not in your shell.

## Claude Desktop for several accounts at once

`csw use <name> --desktop` swaps the single main Claude Desktop between profiles. To keep two Desktops open, run:

```bash
csw desktop work
csw desktop personal
```

Each one is a separate instance started with `--user-data-dir` pointing at that profile's own data directory (`~/Library/Application Support/Claude.<name>`), so it keeps its own login. Nothing is quit, swapped or made active. macOS only.

- The first time for a profile its window is signed out. Sign in there; login links open in your main Desktop, so copy the code from the browser and paste it into the new window.
- The profile that currently owns the main Desktop is refused, because its data lives in the main directory. Open Claude normally, or switch the main Desktop to another profile first.
- While a profile's own Desktop is open, `use --desktop`, `delete --desktop` and `rename --desktop` refuse to touch its data. Quit it first.

## Per-directory profiles

Bind a directory to a profile and let the shell switch for you:

```sh
cd ~/work/project && csw bind work      # writes .csw containing "work"
eval "$(csw hook zsh)"                  # add to ~/.zshrc (bash: ~/.bashrc; fish: csw hook fish | source in config.fish)
```

On every prompt the hook finds the nearest `.csw` walking up from the current directory and exports `CLAUDE_CONFIG_DIR=~/.claude.<name>`. With no `.csw`, it exports the active profile (the one set by `csw use`). Leaving a bound tree goes back to the active profile, or unsets what the hook set when there is none. A `CLAUDE_CONFIG_DIR` you exported yourself is never overwritten or removed.

- `.csw` holds one profile name. Only names matching `[A-Za-z0-9._-]` (up to 64 characters) that belong to an existing profile are honoured, so an untrusted repository cannot inject shell through it.
- If `.csw` names a profile that does not exist, the hook falls back to the active profile and prints one warning on stderr. It warns again only when the directory or name changes.
- The first export of a profile in a shell seeds its Keychain entry and reports the result on stderr, so stdout stays safe to `eval`.
- Inside a Claude Code session the profile is pinned: a shell that Claude Code starts (it sets `CLAUDECODE`) keeps the profile the hook exported before the session started, even when it runs in another directory. A `cd` made by Claude therefore never moves the session, or a `claude` started from it, to the profile of the new directory or to the active one. Profile variables are still refreshed from the pinned profile.
- `csw unbind` removes the `.csw` in the current directory.

### Binding a whole tree

The search walks up through every parent directory, so one `.csw` covers everything below it, and the closest one to where you start wins:

```
~/Code/work/.csw             # work
~/Code/work/api/             # work (inherited)
~/Code/work/side-project/.csw  # personal (overrides work for this tree)
~/Code/personal/.csw         # personal
```

Git worktrees follow the same rule, so where they live matters:

- A worktree created inside the repository (for example `repo/.claude/worktrees/feature`) inherits the repository's `.csw`.
- A worktree created next to the repository (for example `repo-worktrees/feature`) is not below it, so the repository's `.csw` does not apply there. Git does not copy untracked files into a new worktree either, although some tools do (Claude Code copies what a `.worktreeinclude` file lists). Put the `.csw` in a parent folder that holds both, such as `~/Code/work`.

## Shell completions

`eval "$(csw hook zsh)"` (or `bash`; in fish, `csw hook fish | source`) also registers completions, so no extra file or `fpath` change is needed. If you only want completions, use `csw completion zsh`, `csw completion bash` or `csw completion fish`; for fish you can also save the output to `~/.config/fish/completions/csw.fish`, and for zsh you can also save the output as `_csw` in a directory on your `fpath`. Completions cover commands, the flags valid for each command, saved profile names and shell names, and are generated from the same command table as `--help`.

## Man page

`csw man` prints a man page generated from the same command table. View it with `csw man | man -l -` (Linux) or `csw man | mandoc | less` (macOS), or save it with `csw man > csw.1`.
