# CLAUDE.md

## Project Overview

`worktree-workspaces` is an Emacs package for git worktree workspace management. It provides two packages from one repository:

- **`worktree-workspaces.el`** — Core: bare clone management, worktree lifecycle (create/checkout/switch/dispose), workspace backend integration, and a live dashboard. No agent dependencies.
- **`agent-shell-worktree.el`** — Extension: hooks into worktree-workspaces to add agent-shell session discovery, dashboard agent rendering, agent launch, and issue-to-worktree-to-agent workflow (via forge).

## Architecture

### Package split

The split is clean: `worktree-workspaces.el` has zero knowledge of agent-shell. The extension hooks in via:

- `ww-active-predicates` — list of functions to determine if a worktree is "active" (not dormant)
- `ww-dispose-functions` — cleanup hooks before worktree removal
- `ww-render-worktree-functions` — render extra dashboard lines under each worktree
- `ww-dashboard-extra-keymap-setup-functions` — add keybindings to dashboard mode
- `ww-dashboard-extra-help` — add hints to the dashboard help line

### Naming conventions

| Pattern | Usage | Example |
|---------|-------|---------|
| `ww-*` | defcustoms, internal vars | `ww-bare-dir`, `ww--render-cache` |
| `ww/` | interactive commands | `ww/clone`, `ww/dashboard` |
| `ww--` | internal functions | `ww--list-bare-clones` |
| `ww-dashboard-*` | dashboard commands | `ww-dashboard-create` |
| `aswt-*` | agent-shell-worktree defcustoms/internals | `aswt-issue-agent-config` |
| `aswt/` | agent-shell-worktree interactive commands | `aswt/issue` |
| `aswt--` | agent-shell-worktree internal functions | `aswt--get-agents` |

### Workspace backends

`ww-workspace-backend` supports: `doom`, `activities`, `perspective`, `tab-bar`, `none`, or `nil` (auto-detect). The backend abstraction is in three functions: `ww--workspace-create`, `ww--workspace-switch`, `ww--workspace-kill`.

### Dependencies

**worktree-workspaces.el:**
- Hard: `magit` 4.0+, `seq`
- Soft (fboundp guarded): nerd-icons, projectile, treemacs, Doom +workspace, activities.el, perspective.el, tab-bar-mode

**agent-shell-worktree.el:**
- Hard: `worktree-workspaces`, `agent-shell`
- Soft: `agent-shell-manager`, `forge`, nerd-icons

## Development

### Origin

Forked from `cautomaton-worktree.el` in the [forge](https://github.com/farra/forge) repo. The original was a personal package with `cautomaton-` namespace, hardcoded to Doom Emacs, with agent-shell integration inline via `fboundp` guards. This fork:

1. Dropped the `cautomaton-core` dependency (was unused)
2. Renamed namespace to `ww-` / `aswt-`
3. Split agent-shell into a separate extension file
4. Added workspace backend abstraction (doom/activities/perspective/tab-bar/none)
5. Replaced `fboundp` inline checks with hook-based extension points
6. Made all path defaults generic (no `~/dev/me/jmt/ref` assumptions)
7. Added autoload cookies to entry points
8. Made keymap prefix configurable (`ww-keymap-prefix`)

### Testing

Tests are not yet written. When adding ERT tests, focus on:

- URL normalization (`ww--normalize-url`)
- Workspace naming (`ww--workspace-name`)
- Branch-to-dirname flattening (`ww--branch-to-dirname`)
- Group resolution (`ww--find-group`)
- Worktree directory computation (`ww--worktree-dir`)

These are pure functions that don't need git repos. Integration tests for clone/create/dispose need a temporary bare repo fixture.

### CI

GitHub Actions runs byte-compile (Emacs 27.1, 28.2, 29.4) and checkdoc. `agent-shell-worktree.el` byte-compile is `continue-on-error` since agent-shell isn't on MELPA yet.

### MELPA target

Two MELPA recipes from one repo:

```elisp
;; worktree-workspaces
(worktree-workspaces :fetcher github :repo "farra/worktree-workspaces"
                     :files ("worktree-workspaces.el"))

;; agent-shell-worktree
(agent-shell-worktree :fetcher github :repo "farra/worktree-workspaces"
                      :files ("agent-shell-worktree.el"))
```

## Common tasks

### Byte-compile locally

```bash
emacs --batch -L . -f batch-byte-compile worktree-workspaces.el
```

### Test in isolated Emacs (no Doom config)

```bash
emacs -Q --batch \
  --eval "(add-to-list 'load-path \".\")" \
  --eval "(add-to-list 'load-path \"$(find ~/.emacs.d/elpa -name 'magit-*' -type d | head -1)\")" \
  -l worktree-workspaces \
  --eval "(message \"Loaded: %s\" (featurep 'worktree-workspaces))"
```

For interactive testing without Doom:

```bash
emacs -Q -L . \
  --eval "(package-initialize)" \
  --eval "(require 'worktree-workspaces)" \
  --eval "(setq ww-bare-dir \"/tmp/test-worktrees\")" \
  --eval "(setq ww-groups '((\"test\" . \"/tmp/test-wt\")))" \
  --eval "(ww/init)"
```
