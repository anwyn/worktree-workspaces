# worktree-workspaces

Git worktree workspace management for Emacs. Bare clones + worktrees as
first-class workspace primitives with a live dashboard.

## What it does

Manages a directory of bare git clones, creates worktrees from them
into configurable group directories, and optionally creates an Emacs
workspace (Doom, activities.el, perspective.el, or tab-bar) for each
worktree. A dashboard shows all projects grouped by worktree location
with git status at a glance.

```
~/.worktrees/                    Bare clones
├── myproject.git
└── another.git

~/dev/                           Worktrees (group: "default")
├── myproject-main
├── myproject-fix-auth
└── another-feature-x
```

## Installation

### From source

Clone and add to your `load-path`:

```elisp
(add-to-list 'load-path "/path/to/worktree-workspaces")
(require 'worktree-workspaces)
(ww/init)
```

### Doom Emacs

In `packages.el`:

```elisp
(package! worktree-workspaces
  :recipe (:host github :repo "farra/worktree-workspaces"
           :files ("worktree-workspaces.el")))

;; Optional: agent-shell integration
(package! agent-shell-worktree
  :recipe (:host github :repo "farra/worktree-workspaces"
           :files ("agent-shell-worktree.el")))
```

In `config.el`:

```elisp
(after! magit
  (require 'worktree-workspaces)
  (ww/init))

;; Optional
(after! (worktree-workspaces agent-shell)
  (require 'agent-shell-worktree)
  (aswt/init))
```

## Configuration

All settings are customizable via `M-x customize-group RET worktree-workspaces`.

```elisp
;; Where bare clones live (default: ~/.worktrees)
(setq ww-bare-dir "~/dev/.worktrees")

;; Worktree group directories
(setq ww-groups
      '(("work" . "~/dev/work")
        ("personal" . "~/dev/personal")
        ("reference" . "~/dev/ref")))

;; Default group for new worktrees
(setq ww-default-group "work")

;; Workspace naming format (%p = project, %b = branch)
(setq ww-workspace-format "%p/%b")

;; Workspace backend: nil (auto-detect), doom, activities, 
;;                    perspective, tab-bar, none
(setq ww-workspace-backend nil)

;; Dashboard position: left, right, top, bottom, nil
(setq ww-dashboard-side 'right)

;; Key prefix (default: "C-c w")
(setq ww-keymap-prefix "C-c w")
```

## Usage

### Commands

| Command | Default binding | Description |
|---------|----------------|-------------|
| `ww/dashboard` | `C-c w w` | Toggle the dashboard side-window |
| `ww/clone` | `C-c w C` | Bare-clone a repository |
| `ww/create` | `C-c w c` | Create worktree with new branch |
| `ww/checkout` | `C-c w o` | Checkout existing branch as worktree |
| `ww/switch` | `C-c w s` | Switch to a worktree's workspace |
| `ww/dispose` | `C-c w d` | Remove worktree with safety checks |

### Dashboard keys

| Key | Action |
|-----|--------|
| `RET` | Switch to worktree workspace |
| `c` | Create worktree (from project at point) |
| `C` | Clone a new repository |
| `o` | Checkout existing branch |
| `d` | Dispose worktree (with warnings) |
| `m` | Open magit-status |
| `TAB` | Toggle group collapse |
| `D` | Toggle all dormant worktrees |
| `g` | Refresh |
| `q` | Quit |

### Clone URL formats

`ww/clone` accepts multiple formats:

- Full URL: `git@github.com:user/repo.git`
- Magit shorthand: `gh:user/repo`
- Bare slug: `user/repo` (assumes GitHub)

## Extension: agent-shell-worktree

If you use [agent-shell](https://github.com/farra/agent-shell), the
`agent-shell-worktree` package adds:

- Agent session sub-lines in the dashboard (showing status per worktree)
- `a` key to launch an agent in a worktree
- `i` key for the issue-to-worktree-to-agent workflow (requires [forge](https://github.com/magit/forge))
- Automatic agent cleanup on worktree dispose

```elisp
;; Additional config for agent-shell-worktree
(setq aswt-issue-agent-config 'claude-code)  ; or nil to prompt
(setq aswt-issue-branch-prefix "issue/")
```

## Writing extensions

`worktree-workspaces` exposes extension points for packages that want to
add functionality to the dashboard or worktree lifecycle:

```elisp
;; Add custom "active" criteria (prevents worktree from being hidden as dormant)
(add-to-list 'ww-active-predicates #'my-active-check-fn)

;; Run cleanup before worktree disposal
(add-to-list 'ww-dispose-functions #'my-cleanup-fn)

;; Render extra lines under each worktree in the dashboard
(add-to-list 'ww-render-worktree-functions #'my-render-fn)

;; Add keybindings to the dashboard
(add-to-list 'ww-dashboard-extra-keymap-setup-functions
             (lambda (map) (define-key map (kbd "x") #'my-action)))

;; Add hints to the dashboard help line
(add-to-list 'ww-dashboard-extra-help "[x]tra")
```

## Requirements

- Emacs 27.1+
- [magit](https://magit.vc/) 4.0+
- Optional: [nerd-icons](https://github.com/rainstormstudio/nerd-icons.el) for dashboard icons
- Optional: [agent-shell](https://github.com/farra/agent-shell) for agent integration
- Optional: [forge](https://github.com/magit/forge) for issue workflow
- Optional: [activities.el](https://github.com/alphapapa/activities.el) for persistent workspaces

## License

Apache License 2.0
