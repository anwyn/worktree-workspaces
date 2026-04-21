;;; worktree-workspaces.el --- Git worktree workspace management -*- lexical-binding: t; -*-
;;
;; Copyright (C) 2026 J. Aaron Farr
;;
;; Author: J. Aaron Farr <jaaron@users.noreply.github.com>
;; Maintainer: J. Aaron Farr <jaaron@users.noreply.github.com>
;; Created: March 01, 2026
;; Version: 0.1.0
;; Keywords: git, worktree, magit, productivity
;; Homepage: https://github.com/farra/worktree-workspaces
;; Package-Requires: ((emacs "27.1") (magit "4.0"))
;;
;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at
;;
;;     http://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.
;;
;;; Commentary:
;;
;; Manages git worktrees as first-class Emacs workspace primitives.
;; Bare clones live in a configurable directory (default ~/.worktrees/),
;; with worktrees checked out into group directories.
;;
;; Provides:
;; - Clone, create, checkout, switch, and dispose worktree operations
;; - Automatic workspace creation per worktree (Doom, perspective.el, tab-bar)
;; - A dashboard showing worktrees grouped by project with git status
;;
;; Extension packages (e.g. `agent-shell-worktree') can hook into the
;; dashboard rendering, active-worktree detection, and dispose lifecycle
;; via the extension variables documented below.
;;
;; Interactive commands use the ww/ prefix.
;; Dashboard: M-x ww/dashboard
;;
;;; Code:

(require 'cl-lib)
(require 'magit)
(require 'magit-clone)
(require 'seq)

;; Soft dependencies — declared for byte-compiler, checked at runtime
(declare-function +workspace/new "ext:+workspace" (name))
(declare-function +workspace/switch-to "ext:+workspace" (name))
(declare-function +workspace/delete "ext:+workspace" (name))
(declare-function +workspace/kill "ext:+workspace" (name))
(declare-function +workspace-list-names "ext:+workspace" ())
(declare-function perspective-names "perspective" ())
(declare-function persp-switch "perspective" (name &optional norecord))
(declare-function persp-kill "perspective" (name))
(declare-function projectile-remove-known-project "projectile" (project-root))
(declare-function nerd-icons-codicon "nerd-icons" (icon-name &rest args))
(declare-function nerd-icons-devicon "nerd-icons" (icon-name &rest args))
(declare-function nerd-icons-faicon "nerd-icons" (icon-name &rest args))
(declare-function treemacs-add-and-display-current-project-exclusively "treemacs" ())
(declare-function tab-bar-new-tab "tab-bar" ())
(declare-function tab-bar-rename-tab "tab-bar" (name &optional tab-number))
(declare-function tab-bar-switch-to-tab "tab-bar" (name-or-index))
(declare-function tab-bar-close-tab-by-name "tab-bar" (name))
(declare-function tab-bar-tabs "tab-bar" (&optional frame))
(declare-function activities-discard "activities" (activity))
(declare-function activities-named "activities" (name))
(declare-function activities-new "activities" (name))
(declare-function activities-resume "activities" (activity &rest unused))

;;; ── Customization ──────────────────────────────────────────────────────

(defgroup worktree-workspaces nil
  "Git worktree workspace management."
  :group 'magit
  :prefix "ww-")

(defcustom ww-bare-dir "~/.worktrees"
  "Directory containing bare git clones."
  :type 'directory
  :group 'worktree-workspaces)

(defcustom ww-groups
  '(("default" . "~/dev"))
  "Alist mapping group names to directories for worktree checkout.
Each entry is (GROUP-NAME . DIRECTORY).  Worktrees are created as
subdirectories of the group directory, named PROJECT-BRANCH."
  :type '(alist :key-type string :value-type directory)
  :group 'worktree-workspaces)

(defcustom ww-default-group "default"
  "Default group for new worktrees."
  :type 'string
  :group 'worktree-workspaces)

(defcustom ww-workspace-format "%p/%b"
  "Format for workspace names.
%p is replaced with the project name, %b with the branch name."
  :type 'string
  :group 'worktree-workspaces)

(defcustom ww-workspace-backend nil
  "Workspace backend for managing per-worktree workspaces.
When nil, auto-detect: try Doom +workspace, then perspective.el,
then tab-bar-mode.  Set explicitly to override.

Supported values:
  nil          - auto-detect
  \\='doom        - Doom Emacs +workspace module
  \\='activities  - activities.el
  \\='perspective - perspective.el
  \\='tab-bar     - built-in tab-bar-mode (Emacs 27+)
  \\='none        - disable workspace management"
  :type '(choice (const :tag "Auto-detect" nil)
                 (const :tag "Doom +workspace" doom)
                 (const :tag "activities.el" activities)
                 (const :tag "perspective.el" perspective)
                 (const :tag "tab-bar-mode" tab-bar)
                 (const :tag "None" none))
  :group 'worktree-workspaces)

(defcustom ww-dashboard-buffer "*Worktree Dashboard*"
  "Buffer name for the worktree dashboard."
  :type 'string
  :group 'worktree-workspaces)

(defcustom ww-dashboard-side 'right
  "Side of the frame for the dashboard window.
Can be left, right, top, bottom, or nil for user-controlled display."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right)
                 (const :tag "Top" top)
                 (const :tag "Bottom" bottom)
                 (const :tag "User-controlled" nil))
  :group 'worktree-workspaces)

(defcustom ww-refresh-interval 5
  "Auto-refresh interval in seconds for the dashboard.  0 to disable."
  :type 'integer
  :group 'worktree-workspaces)

;;; ── Extension Points ───────────────────────────────────────────────────

(defvar ww-active-predicates nil
  "List of functions called with WORKTREE-PATH.
If any returns non-nil, the worktree is considered active (not dormant).
The base package checks for dirty/ahead status; extensions can add
additional criteria (e.g. running agent sessions).")

(defvar ww-dispose-functions nil
  "Hook functions called with PATH before workspace teardown.
Extensions use this to clean up their resources (e.g. agent buffers).
Called in order before workspace kill and worktree removal.")

(defvar ww-render-worktree-functions nil
  "Hook functions called after rendering a worktree line in the dashboard.
Each function receives (WORKTREE-PLIST PROJECT BARE-PATH WIN-WIDTH)
and may insert additional lines (e.g. agent session sub-lines).
Functions should use `ww--insert-line' for consistent formatting.")

(defvar ww-dashboard-extra-keymap-setup-functions nil
  "Hook functions called with the dashboard keymap during mode setup.
Extensions use this to bind additional keys (e.g. `a' for agent launch).")

(defvar ww-dashboard-extra-help nil
  "List of help text strings to append to the dashboard help line.
Each entry is a bracketed hint like \"[a]gent\".")

;;; ── Icons ──────────────────────────────────────────────────────────────

(defun ww--icon (key &optional face)
  "Return a propertized icon string for KEY with optional FACE.
Uses `nerd-icons.el' when available, falls back to ASCII.
KEY is one of: chevron-down, chevron-right, git-branch, dot."
  (let ((icon
         (if (fboundp 'nerd-icons-codicon)
             (pcase key
               ('chevron-down
                (nerd-icons-codicon "nf-cod-chevron_down" :face face))
               ('chevron-right
                (nerd-icons-codicon "nf-cod-chevron_right" :face face))
               ('git-branch
                (nerd-icons-devicon "nf-dev-git_branch" :face face))
               ('dot
                (nerd-icons-codicon "nf-cod-circle_filled" :face face)))
           ;; ASCII fallback
           (let ((ch (pcase key
                       ('chevron-down "v")
                       ('chevron-right ">")
                       ('git-branch "@")
                       ('dot "*"))))
             (if face (propertize ch 'face face) ch)))))
    (or icon "")))

;;; ── Status Helpers ─────────────────────────────────────────────────────

(defun ww--status-dot (status-plist)
  "Return a colored dot icon for STATUS-PLIST.
Green (success) when clean, yellow (warning) when dirty,
blue (keyword) when ahead (unpushed commits).
Dirty takes priority over ahead."
  (let ((face (cond
               ((plist-get status-plist :dirty)
                'warning)
               ((and (plist-get status-plist :ahead)
                     (> (plist-get status-plist :ahead) 0))
                'font-lock-keyword-face)
               (t 'success))))
    (ww--icon 'dot face)))

;;; ── Internal State ─────────────────────────────────────────────────────

(defvar ww--group-show-dormant (make-hash-table :test 'equal)
  "Hash table mapping group name to boolean.
When non-nil for a group, dormant worktrees are shown.")

(defvar-local ww--refresh-timer nil
  "Timer for auto-refreshing the dashboard.")

(defvar ww--render-cache nil
  "When non-nil, a hash table caching expensive lookups during render.
Dynamically bound in `ww--render' to avoid redundant git subprocess
calls across active-p checks, filtering, and rendering.")

;;; ── Workspace Backend ──────────────────────────────────────────────────

(defun ww--resolve-backend ()
  "Return the effective workspace backend symbol.
Auto-detects if `ww-workspace-backend' is nil."
  (or ww-workspace-backend
      (cond
       ((fboundp '+workspace/new) 'doom)
       ((fboundp 'activities-new) 'activities)
       ((fboundp 'persp-switch) 'perspective)
       ((fboundp 'tab-bar-new-tab) 'tab-bar)
       (t 'none))))

(defun ww--workspace-create (name)
  "Create a new workspace named NAME using the active backend."
  (pcase (ww--resolve-backend)
    ('doom (when (fboundp '+workspace/new) (+workspace/new name)))
    ('activities (when (and (fboundp 'activities-new)
                            (fboundp 'activities-resume)
                            (fboundp 'activities-named))
                   (if-let ((activity (activities-named name)))
                       (activities-resume activity)
                     (activities-new name))))
    ('perspective (when (fboundp 'persp-switch) (persp-switch name)))
    ('tab-bar (tab-bar-new-tab)
              (tab-bar-rename-tab name))
    ('none nil)))

(defun ww--workspace-switch (name)
  "Switch to workspace NAME.  Return non-nil on success."
  (pcase (ww--resolve-backend)
    ('doom
     (when (and (fboundp '+workspace/switch-to)
                (fboundp '+workspace-list-names)
                (member name (+workspace-list-names)))
       (+workspace/switch-to name) t))
    ('activities
     (when (and (fboundp 'activities-resume)
                (fboundp 'activities-named))
       (when-let ((activity (activities-named name)))
         (activities-resume activity) t)))
    ('perspective
     (when (and (fboundp 'persp-switch)
                (fboundp 'perspective-names)
                (member name (perspective-names)))
       (persp-switch name) t))
    ('tab-bar
     (let ((tabs (mapcar (lambda (tab) (alist-get 'name tab))
                         (tab-bar-tabs))))
       (when (member name tabs)
         (tab-bar-switch-to-tab name) t)))
    ('none nil)))

(defun ww--workspace-kill (name)
  "Kill workspace NAME if it exists."
  (pcase (ww--resolve-backend)
    ('doom
     (when (and (fboundp '+workspace/kill)
                (fboundp '+workspace-list-names)
                (member name (+workspace-list-names)))
       (+workspace/kill name)))
    ('activities
     (when (and (fboundp 'activities-discard)
                (fboundp 'activities-named))
       (when-let ((activity (activities-named name)))
         (activities-discard activity))))
    ('perspective
     (when (and (fboundp 'persp-kill)
                (fboundp 'perspective-names)
                (member name (perspective-names)))
       (persp-kill name)))
    ('tab-bar
     (let ((tabs (mapcar (lambda (tab) (alist-get 'name tab))
                         (tab-bar-tabs))))
       (when (member name tabs)
         (tab-bar-close-tab-by-name name))))
    ('none nil)))

;;; ── Discovery ──────────────────────────────────────────────────────────

(defun ww--list-bare-clones ()
  "Return list of bare clones as plists (:name :path).
Scans `ww-bare-dir' for *.git directories."
  (let ((dir (expand-file-name ww-bare-dir)))
    (when (file-directory-p dir)
      (let ((entries (directory-files dir t "\\.git\\'" t)))
        (sort
         (mapcar (lambda (path)
                   (list :name (file-name-sans-extension
                                (file-name-nondirectory path))
                         :path path))
                 (seq-filter #'file-directory-p entries))
         (lambda (a b)
           (string< (plist-get a :name) (plist-get b :name))))))))

(defun ww--list-worktrees (bare-path)
  "Return list of worktrees for the bare clone at BARE-PATH.
Filters out the bare repo entry itself."
  (let ((default-directory bare-path))
    (seq-filter
     (lambda (wt) (not (nth 3 wt)))
     (magit-list-worktrees))))

(defun ww--find-group (worktree-path)
  "Return the group name for WORKTREE-PATH, or nil if not in any group."
  (let ((expanded (expand-file-name worktree-path)))
    (seq-some (lambda (entry)
                (let ((group-dir (file-name-as-directory
                                  (expand-file-name (cdr entry)))))
                  (when (string-prefix-p group-dir expanded)
                    (car entry))))
              ww-groups)))

(defun ww--all-projects ()
  "Return all projects with their worktrees.
Returns list of plists:
  ((:project NAME :bare-path PATH :worktrees
    ((:path PATH :branch BRANCH :group GROUP :commit COMMIT) ...))
   ...)"
  (mapcar
   (lambda (clone)
     (let* ((bare-path (plist-get clone :path))
            (project (plist-get clone :name))
            (raw-wts (ww--list-worktrees bare-path))
            (worktrees
             (mapcar (lambda (wt)
                       (list :path (nth 0 wt)
                             :branch (or (nth 2 wt) "detached")
                             :group (ww--find-group (nth 0 wt))
                             :commit (nth 1 wt)))
                     raw-wts)))
       (list :project project
             :bare-path bare-path
             :worktrees worktrees)))
   (ww--list-bare-clones)))

(defun ww--cached-get (type path func)
  "Return cached result for TYPE and PATH, or call FUNC.
Uses `ww--render-cache' when bound, otherwise calls FUNC directly."
  (if ww--render-cache
      (let* ((key (cons type path))
             (hit (gethash key ww--render-cache '--miss)))
        (if (eq hit '--miss)
            (puthash key (funcall func path)
                     ww--render-cache)
          hit))
    (funcall func path)))

(defun ww--worktree-active-p (worktree-path)
  "Return non-nil if WORKTREE-PATH is active (dirty, ahead, or extension).
Checks git status first, then consults `ww-active-predicates'."
  (let ((status (ww--cached-get
                 'status worktree-path
                 #'ww--get-status)))
    (or (plist-get status :dirty)
        (and (plist-get status :ahead) (> (plist-get status :ahead) 0))
        (seq-some (lambda (pred) (funcall pred worktree-path))
                  ww-active-predicates))))

(defun ww--projects-by-group ()
  "Return projects organized by group as an alist.
Each entry is (GROUP-NAME . (PROJECT-PLIST ...)).
Order follows `ww-groups'."
  (let* ((all-projects (ww--all-projects))
         (group-names (mapcar #'car ww-groups))
         (result (mapcar (lambda (g) (cons g nil)) group-names)))
    (dolist (proj all-projects)
      (let ((worktrees (plist-get proj :worktrees)))
        (when worktrees
          (let ((wts-by-group (make-hash-table :test 'equal)))
            (dolist (wt worktrees)
              (let ((group (plist-get wt :group)))
                (when group
                  (puthash group
                           (cons wt (gethash group wts-by-group))
                           wts-by-group))))
            (maphash
             (lambda (group wts)
               (let ((entry (assoc group result)))
                 (when entry
                   (setcdr entry
                           (cons (list :project (plist-get proj :project)
                                       :bare-path (plist-get proj :bare-path)
                                       :worktrees (nreverse wts))
                                 (cdr entry))))))
             wts-by-group)))))
    ;; Reverse project lists to restore original order
    (dolist (entry result)
      (setcdr entry (nreverse (cdr entry))))
    ;; Bare group: ALL projects as a complete index
    (when all-projects
      (setq result (append result (list (cons "bare" all-projects)))))
    ;; Filter out empty groups
    (seq-filter #'cdr result)))

;;; ── Workspace Naming ───────────────────────────────────────────────────

(defun ww--workspace-name (project branch)
  "Format a workspace name for PROJECT and BRANCH.
Uses `ww-workspace-format'."
  (let ((name ww-workspace-format))
    (setq name (replace-regexp-in-string "%p" project name t t))
    (setq name (replace-regexp-in-string "%b" branch name t t))
    name))

(defun ww--branch-to-dirname (branch)
  "Flatten BRANCH slashes to dashes for directory naming."
  (replace-regexp-in-string "/" "-" branch))

(defun ww--worktree-dir (project branch group)
  "Compute the worktree directory for PROJECT, BRANCH, and GROUP."
  (let* ((group-dir (or (cdr (assoc group ww-groups))
                        (error "Unknown group: %s" group)))
         (flat-branch (ww--branch-to-dirname branch)))
    (expand-file-name (format "%s-%s" project flat-branch) group-dir)))

;;; ── Git Status ─────────────────────────────────────────────────────────

(defun ww--get-status (worktree-path)
  "Get git status plist for WORKTREE-PATH."
  (let ((default-directory worktree-path))
    (list :path worktree-path
          :name (file-name-nondirectory (directory-file-name worktree-path))
          :branch (or (magit-git-string "branch" "--show-current") "")
          :dirty (not (string-empty-p
                       (or (magit-git-string "status" "--porcelain") "")))
          :ahead (string-to-number
                  (or (magit-git-string "rev-list" "--count"
                                        "@{u}..HEAD")
                      "0"))
          :behind (string-to-number
                   (or (magit-git-string "rev-list" "--count"
                                         "HEAD..@{u}")
                       "0")))))

(defun ww--format-status (status)
  "Format STATUS plist into a colorized flag string."
  (let* ((parts '()))
    (when (plist-get status :dirty)
      (push "M" parts))
    (when (> (or (plist-get status :ahead) 0) 0)
      (push (format "^%d" (plist-get status :ahead)) parts))
    (when (> (or (plist-get status :behind) 0) 0)
      (push (format "v%d" (plist-get status :behind)) parts))
    (let ((raw (if parts (string-join (nreverse parts) " ") "clean")))
      (cond
       ((string-match-p "M" raw)
        (propertize raw 'face 'warning))
       ((string-match-p "\\^[0-9]" raw)
        (propertize raw 'face 'font-lock-keyword-face))
       (t
        (propertize raw 'face 'success))))))

;;; ── Core Operations ────────────────────────────────────────────────────

(defun ww--open-workspace (worktree-path project branch)
  "Open a workspace for WORKTREE-PATH with PROJECT and BRANCH."
  (let ((ws-name (ww--workspace-name project branch))
        (default-directory (file-name-as-directory worktree-path)))
    (ww--workspace-create ws-name)
    ;; Visit a file so projectile/project.el detects the right root.
    (let* ((readmes '("README.md" "README.org" "README.rst" "README"))
           (file (seq-find (lambda (f)
                             (file-exists-p (expand-file-name f worktree-path)))
                           readmes)))
      (if file
          (find-file (expand-file-name file worktree-path))
        (dired worktree-path)))
    ;; Show treemacs if available
    (when (fboundp 'treemacs-add-and-display-current-project-exclusively)
      (treemacs-add-and-display-current-project-exclusively)
      (other-window 1))))

(defun ww--dispose-workspace (path project branch bare-path)
  "Tear down workspace and worktree for PATH (PROJECT/BRANCH).
BARE-PATH is the bare clone directory.  Runs `ww-dispose-functions',
then kills the workspace and removes the worktree from disk."
  ;; 1. Run extension dispose hooks (e.g. kill agent buffers)
  (dolist (fn ww-dispose-functions)
    (funcall fn path))
  ;; 2. Remove from Projectile's known project list
  (when (fboundp 'projectile-remove-known-project)
    (projectile-remove-known-project (file-name-as-directory path)))
  ;; 3. Kill the workspace
  (ww--workspace-kill
   (ww--workspace-name project branch))
  ;; 4. Remove worktree from disk via direct git call.
  ;; Force is used because the caller already warned about dirty state.
  (let ((default-directory bare-path))
    (magit-call-git "worktree" "remove" "--force" path)))

(defun ww--ensure-fetch-refspec (bare-path)
  "Ensure BARE-PATH has a fetch refspec for origin."
  (let ((default-directory bare-path))
    (unless (magit-git-string "config" "remote.origin.fetch")
      (magit-call-git "config" "remote.origin.fetch"
                      "+refs/heads/*:refs/remotes/origin/*"))))

(defun ww--normalize-url (input)
  "Normalize INPUT to a git clone URL.
Accepts full URLs, magit shorthand (gh:user/repo), or bare user/repo
which is assumed to be GitHub."
  (cond
   ((string-match-p "\\`\\(?:https?://\\|git@\\|ssh://\\)" input)
    input)
   ((string-match-p ":" input)
    (magit-clone--name-to-url input))
   ((string-match-p "\\`[^/]+/[^/]+\\'" input)
    (format "git@github.com:%s.git" input))
   (t (user-error "Can't parse repository: %s" input))))

;;;###autoload
(defun ww/clone (url)
  "Bare-clone a repo from URL into the worktree bare clone directory.
Supports full URLs, magit shorthand (gh:user/repo), or bare user/repo."
  (interactive
   (list (magit-clone-read-repository)))
  (let* ((url (ww--normalize-url url))
         (name (file-name-sans-extension
                (file-name-nondirectory
                 (directory-file-name url))))
         (name (replace-regexp-in-string "\\.git\\'" "" name))
         (dest (expand-file-name (concat name ".git") ww-bare-dir)))
    (when (file-exists-p dest)
      (user-error "Bare clone already exists: %s" dest))
    (mkdir (file-name-directory dest) t)
    (message "Cloning %s..." name)
    (magit-call-git "clone" "--bare" url dest)
    (let ((default-directory dest))
      (magit-call-git "config" "remote.origin.fetch"
                      "+refs/heads/*:refs/remotes/origin/*")
      (magit-call-git "fetch" "origin")
      (magit-call-git "remote" "set-head" "origin" "--auto"))
    (message "Cloned and configured: %s" dest)))

;;;###autoload
(defun ww/create (project branch &optional group)
  "Create a new worktree for PROJECT on a new BRANCH in GROUP."
  (interactive
   (let* ((clones (ww--list-bare-clones))
          (names (mapcar (lambda (c) (plist-get c :name)) clones))
          (project (completing-read "Project: " names nil t))
          (branch (read-string "New branch: "))
          (group-names (mapcar #'car ww-groups))
          (group (completing-read
                  (format "Group [%s]: " ww-default-group)
                  group-names nil t nil nil
                  ww-default-group)))
     (list project branch group)))
  (let* ((group (or group ww-default-group))
         (clone (seq-find (lambda (c) (string= (plist-get c :name) project))
                          (ww--list-bare-clones)))
         (bare-path (plist-get clone :path))
         (dest (ww--worktree-dir project branch group)))
    (unless clone
      (user-error "No bare clone found for: %s" project))
    (when (file-exists-p dest)
      (user-error "Worktree directory already exists: %s" dest))
    (ww--ensure-fetch-refspec bare-path)
    (let* ((default-directory bare-path)
           (_ (progn (message "Fetching %s..." project)
                     (magit-call-git "fetch" "origin")))
           (start-point
            (or (magit-git-string "symbolic-ref" "--short"
                                  "refs/remotes/origin/HEAD")
                (and (magit-rev-verify "origin/main") "origin/main")
                (and (magit-rev-verify "origin/master") "origin/master")
                "HEAD")))
      (magit-worktree-branch dest branch start-point))
    (ww--open-workspace dest project branch)
    (message "Created worktree: %s (branch: %s)" dest branch)))

;;;###autoload
(defun ww/checkout (project branch &optional group)
  "Checkout an existing BRANCH as a worktree for PROJECT in GROUP."
  (interactive
   (let* ((clones (ww--list-bare-clones))
          (names (mapcar (lambda (c) (plist-get c :name)) clones))
          (project (completing-read "Project: " names nil t))
          (clone (seq-find (lambda (c) (string= (plist-get c :name) project))
                           clones))
          (bare-path (plist-get clone :path))
          (_refspec (ww--ensure-fetch-refspec bare-path))
          (_fetch (let ((default-directory bare-path))
                    (magit-call-git "fetch" "origin")))
          (branches (let ((default-directory bare-path))
                      (magit-list-remote-branch-names)))
          (branches (mapcar (lambda (b)
                              (replace-regexp-in-string "^origin/" "" b))
                            branches))
          (branch (completing-read "Branch: " branches nil t))
          (group-names (mapcar #'car ww-groups))
          (group (completing-read
                  (format "Group [%s]: " ww-default-group)
                  group-names nil t nil nil
                  ww-default-group)))
     (list project branch group)))
  (let* ((group (or group ww-default-group))
         (clone (seq-find (lambda (c) (string= (plist-get c :name) project))
                          (ww--list-bare-clones)))
         (bare-path (plist-get clone :path))
         (dest (ww--worktree-dir project branch group)))
    (unless clone
      (user-error "No bare clone found for: %s" project))
    (when (file-exists-p dest)
      (user-error "Worktree directory already exists: %s" dest))
    (let ((default-directory bare-path))
      (if (magit-local-branch-p branch)
          (magit-worktree-checkout dest branch)
        (magit-worktree-branch dest branch (concat "origin/" branch))))
    (ww--open-workspace dest project branch)
    (message "Checked out worktree: %s (branch: %s)" dest branch)))

;;;###autoload
(defun ww/switch ()
  "Switch to an existing worktree's workspace."
  (interactive)
  (let* ((projects (ww--all-projects))
         (choices '()))
    (dolist (proj projects)
      (dolist (wt (plist-get proj :worktrees))
        (let* ((project (plist-get proj :project))
               (branch (plist-get wt :branch))
               (ws-name (ww--workspace-name project branch))
               (path (plist-get wt :path)))
          (push (cons (format "%s  (%s)" ws-name (abbreviate-file-name path))
                      (list :project project :branch branch :path path))
                choices))))
    (unless choices
      (user-error "No active worktrees"))
    (let* ((choice (completing-read "Switch to worktree: "
                                    (mapcar #'car choices) nil t))
           (data (cdr (assoc choice choices)))
           (project (plist-get data :project))
           (branch (plist-get data :branch))
           (path (plist-get data :path))
           (ws-name (ww--workspace-name project branch)))
      (unless (ww--workspace-switch ws-name)
        (ww--open-workspace path project branch)))))

;;;###autoload
(defun ww/dispose ()
  "Dispose of a worktree with safety checks."
  (interactive)
  (let* ((projects (ww--all-projects))
         (choices '()))
    (dolist (proj projects)
      (dolist (wt (plist-get proj :worktrees))
        (let* ((project (plist-get proj :project))
               (branch (plist-get wt :branch))
               (path (plist-get wt :path)))
          (push (cons (format "%s/%s  (%s)" project branch
                              (abbreviate-file-name path))
                      (list :project project :branch branch
                            :path path :bare-path (plist-get proj :bare-path)))
                choices))))
    (unless choices
      (user-error "No active worktrees"))
    (let* ((choice (completing-read "Dispose worktree: "
                                    (mapcar #'car choices) nil t))
           (data (cdr (assoc choice choices)))
           (path (plist-get data :path))
           (project (plist-get data :project))
           (branch (plist-get data :branch))
           (bare-path (plist-get data :bare-path))
           (warnings '()))
      (let ((default-directory path))
        (when (magit-anything-modified-p)
          (push "Worktree has uncommitted changes" warnings))
        (condition-case nil
            (let ((ahead (string-to-number
                          (or (magit-git-string "rev-list" "--count"
                                                "@{u}..HEAD")
                              "0"))))
              (when (> ahead 0)
                (push (format "%d unpushed commit(s)" ahead) warnings)))
          (error nil)))
      (let ((prompt (if warnings
                        (format "Dispose %s/%s? Warnings:\n  - %s\n"
                                project branch
                                (string-join warnings "\n  - "))
                      (format "Dispose %s/%s? " project branch))))
        (when (yes-or-no-p prompt)
          (ww--dispose-workspace path project branch bare-path)
          (message "Disposed worktree: %s/%s" project branch))))))

;;; ── Dashboard Mode ─────────────────────────────────────────────────────

(defvar ww-dashboard-mode-map (make-sparse-keymap)
  "Keymap for `ww-dashboard-mode'.")
(set-keymap-parent ww-dashboard-mode-map special-mode-map)
(define-key ww-dashboard-mode-map (kbd "RET") #'ww-dashboard-action)
(define-key ww-dashboard-mode-map (kbd "c") #'ww-dashboard-create)
(define-key ww-dashboard-mode-map (kbd "C") #'ww/clone)
(define-key ww-dashboard-mode-map (kbd "o") #'ww-dashboard-checkout)
(define-key ww-dashboard-mode-map (kbd "d") #'ww-dashboard-dispose)
(define-key ww-dashboard-mode-map (kbd "m") #'ww-dashboard-magit)
(define-key ww-dashboard-mode-map (kbd "B") #'ww-dashboard-toggle-all-dormant)
(define-key ww-dashboard-mode-map (kbd "D") #'ww-dashboard-toggle-all-dormant)
(define-key ww-dashboard-mode-map (kbd "TAB") #'ww-dashboard-toggle-group)
(define-key ww-dashboard-mode-map (kbd "g") #'ww-dashboard-refresh)
(define-key ww-dashboard-mode-map (kbd "q") #'quit-window)
(define-key ww-dashboard-mode-map [mouse-1] #'ww-dashboard-mouse-action)

(defun ww--start-refresh-timer ()
  "Start the auto-refresh timer for the dashboard buffer."
  (when (and (> ww-refresh-interval 0)
             (not ww--refresh-timer))
    (setq ww--refresh-timer
          (run-with-timer ww-refresh-interval
                          ww-refresh-interval
                          #'ww-dashboard-refresh))))

(defun ww--stop-refresh-timer ()
  "Stop the auto-refresh timer for the dashboard buffer."
  (when ww--refresh-timer
    (cancel-timer ww--refresh-timer)
    (setq ww--refresh-timer nil)))

(define-derived-mode ww-dashboard-mode special-mode
  "Worktrees"
  "Major mode for the worktree dashboard.

\\{ww-dashboard-mode-map}"
  (setq buffer-read-only t
        truncate-lines t)
  ;; Let extensions add keybindings
  (dolist (fn ww-dashboard-extra-keymap-setup-functions)
    (funcall fn ww-dashboard-mode-map))
  (ww--start-refresh-timer)
  (add-hook 'kill-buffer-hook #'ww--stop-refresh-timer nil t))

(defun ww--entry-at-point ()
  "Return the dashboard entry plist at point."
  (get-text-property (line-beginning-position) 'ww-entry))

(defun ww--insert-line (text entry &optional face append-face)
  "Insert TEXT as a dashboard line with ENTRY plist and optional FACE.
When APPEND-FACE is non-nil, add FACE to existing faces instead of replacing."
  (let ((start (point)))
    (insert text)
    (put-text-property start (point) 'ww-entry entry)
    (when entry
      (put-text-property start (point) 'mouse-face 'highlight))
    (when face
      (if append-face
          (add-face-text-property start (point) face t)
        (put-text-property start (point) 'face face)))
    (insert "\n")))

(defun ww--render-worktree (wt project bare-path win-width)
  "Render one worktree line for WT.
PROJECT and BARE-PATH identify the parent project.
WIN-WIDTH is the window body width."
  (let* ((path (plist-get wt :path))
         (branch (plist-get wt :branch))
         (active-p (ww--worktree-active-p path))
         (status (ww--cached-get
                  'status path #'ww--get-status))
         (dot (ww--status-dot status))
         (wt-face (unless active-p 'font-lock-comment-face)))
    (ww--insert-line
     (format "   %s %s" dot branch)
     (list :type 'worktree :path path :project project
           :branch branch :bare-path bare-path)
     wt-face t)
    ;; Let extensions render sub-lines (e.g. agent sessions)
    (dolist (fn ww-render-worktree-functions)
      (funcall fn wt project bare-path win-width))))

(defun ww--render-group (group-name projects win-width)
  "Render one group section for GROUP-NAME with PROJECTS.
WIN-WIDTH is the window body width."
  (let* ((bare-group-p (string= group-name "bare"))
         (show-dormant (gethash group-name ww--group-show-dormant))
         (active-count 0)
         (dormant-count 0))
    (dolist (proj projects)
      (dolist (wt (plist-get proj :worktrees))
        (if (ww--worktree-active-p (plist-get wt :path))
            (cl-incf active-count)
          (cl-incf dormant-count))))
    (let* ((collapsed-p (if bare-group-p
                            (not show-dormant)
                          (and (= active-count 0) (not show-dormant))))
           (chevron (ww--icon
                     (if collapsed-p 'chevron-right 'chevron-down)
                     'font-lock-keyword-face))
           (stats (if bare-group-p
                      (format "%d repos" (length projects))
                    (let ((parts (list (format "%d active" active-count))))
                      (when (and (> dormant-count 0) (not show-dormant))
                        (nconc parts (list (format "+%d" dormant-count))))
                      (string-join parts "  "))))
           (header-text (format "%s %s" chevron group-name))
           (stats-text (format "  %s" stats))
           (fill-len (max 1 (- win-width (length header-text)
                              (length stats-text))))
           (header-line (concat header-text " "
                                (make-string fill-len ?─)
                                stats-text)))
      (ww--insert-line
       header-line
       (list :type 'group :group group-name)
       'font-lock-keyword-face)
      (unless collapsed-p
        (if bare-group-p
            (dolist (proj projects)
              (let* ((name (plist-get proj :project))
                     (wt-count (length (plist-get proj :worktrees)))
                     (count-str (if (> wt-count 0)
                                    (propertize (format " (%d)" wt-count)
                                                'face 'font-lock-type-face)
                                  ""))
                     (line (concat "  " name count-str)))
                (ww--insert-line
                 line
                 (list :type 'project
                       :project name
                       :bare-path (plist-get proj :bare-path))
                 'font-lock-comment-face)))
          (dolist (proj projects)
            (let* ((project (plist-get proj :project))
                   (bare-path (plist-get proj :bare-path))
                   (visible-wts
                    (seq-filter
                     (lambda (wt)
                       (or show-dormant
                           (ww--worktree-active-p (plist-get wt :path))))
                     (plist-get proj :worktrees))))
              (when visible-wts
                (let ((git-icon (ww--icon 'git-branch 'bold)))
                  (ww--insert-line
                   (if (string-empty-p git-icon)
                       (format " %s" project)
                     (format " %s %s" git-icon project))
                   (list :type 'project :project project :bare-path bare-path)
                   'bold))
                (dolist (wt visible-wts)
                  (ww--render-worktree
                   wt project bare-path win-width))))))))))

(defun ww--render ()
  "Render the worktree dashboard contents."
  (let ((inhibit-read-only t)
        (pos (point))
        (ww--render-cache (make-hash-table :test 'equal))
        (grouped (ww--projects-by-group))
        (win-width (- (if-let ((win (get-buffer-window (current-buffer))))
                          (window-body-width win)
                        50)
                      2)))
    (erase-buffer)
    (if (null grouped)
        (insert "No bare clones found in "
                (abbreviate-file-name (expand-file-name ww-bare-dir))
                "\nUse C to clone a repository.\n")
      (let ((last-group (car (last grouped))))
        (dolist (entry grouped)
          (ww--render-group (car entry) (cdr entry) win-width)
          (unless (eq entry last-group)
            (insert "\n"))))
      ;; Command help line
      (insert "\n")
      (let ((help-parts (list "[C]lone [c]reate check[o]ut [d]ispose [m]agit [g]refresh [D]ormant")))
        (when ww-dashboard-extra-help
          (setq help-parts (append help-parts ww-dashboard-extra-help)))
        (ww--insert-line
         (string-join help-parts " ")
         nil 'font-lock-comment-face)))
    (goto-char (min pos (point-max)))))

(defun ww-dashboard-refresh ()
  "Refresh the worktree dashboard."
  (interactive)
  (when-let ((buf (get-buffer ww-dashboard-buffer)))
    (when (or (called-interactively-p 'any)
              (get-buffer-window buf t))
      (with-current-buffer buf
        (ww--render)))))

(defun ww-dashboard-action ()
  "Dispatch RET action based on the entry at point."
  (interactive)
  (let ((entry (ww--entry-at-point)))
    (pcase (plist-get entry :type)
      ('worktree
       (let* ((project (plist-get entry :project))
              (branch (plist-get entry :branch))
              (path (plist-get entry :path))
              (ws-name (ww--workspace-name project branch)))
         (unless (ww--workspace-switch ws-name)
           (ww--open-workspace path project branch))))
      ('group
       (ww-dashboard-toggle-group))
      ('project nil)
      (_ nil))))

(defun ww-dashboard-mouse-action (event)
  "Handle mouse click EVENT in the dashboard."
  (interactive "e")
  (let ((pos (posn-point (event-end event))))
    (when (and pos (get-text-property pos 'ww-entry))
      (goto-char pos)
      (ww-dashboard-action))))

(defun ww--find-group-at-point ()
  "Return the group name for the entry at point."
  (let ((entry (ww--entry-at-point)))
    (if (eq (plist-get entry :type) 'group)
        (plist-get entry :group)
      (save-excursion
        (while (and (not (bobp))
                    (let ((e (ww--entry-at-point)))
                      (not (eq (plist-get e :type) 'group))))
          (forward-line -1))
        (let ((e (ww--entry-at-point)))
          (when (eq (plist-get e :type) 'group)
            (plist-get e :group)))))))

(defun ww-dashboard-toggle-group ()
  "Toggle dormant worktree visibility for the group at point."
  (interactive)
  (when-let ((group (ww--find-group-at-point)))
    (puthash group
             (not (gethash group ww--group-show-dormant))
             ww--group-show-dormant)
    (ww-dashboard-refresh)))

(defun ww-dashboard-toggle-all-dormant ()
  "Toggle dormant worktree visibility for all groups."
  (interactive)
  (let* ((grouped (ww--projects-by-group))
         (all-group-names (mapcar #'car grouped))
         (any-shown (seq-some
                     (lambda (g)
                       (gethash g ww--group-show-dormant))
                     all-group-names))
         (new-val (not any-shown)))
    (dolist (g all-group-names)
      (puthash g new-val ww--group-show-dormant))
    (ww-dashboard-refresh)))

(defun ww-dashboard-create ()
  "Create a new worktree from the project at point."
  (interactive)
  (let ((entry (ww--entry-at-point)))
    (if-let ((project (plist-get entry :project)))
        (let* ((branch (read-string (format "New branch for %s: " project)))
               (group-names (mapcar #'car ww-groups))
               (group (completing-read
                       (format "Group [%s]: " ww-default-group)
                       group-names nil t nil nil
                       ww-default-group)))
          (ww/create project branch group)
          (ww-dashboard-refresh))
      (call-interactively #'ww/create))))

(defun ww-dashboard-checkout ()
  "Checkout an existing branch from the project at point."
  (interactive)
  (let ((entry (ww--entry-at-point)))
    (if-let ((project (plist-get entry :project)))
        (let* ((clone (seq-find
                       (lambda (c) (string= (plist-get c :name) project))
                       (ww--list-bare-clones)))
               (bare-path (plist-get clone :path)))
          (when bare-path
            (ww--ensure-fetch-refspec bare-path)
            (let ((default-directory bare-path))
              (magit-call-git "fetch" "origin"))
            (let* ((branches (let ((default-directory bare-path))
                               (magit-list-remote-branch-names)))
                   (branches (mapcar (lambda (b)
                                       (replace-regexp-in-string
                                        "^origin/" "" b))
                                     branches))
                   (branch (completing-read "Branch: " branches nil t))
                   (group-names (mapcar #'car ww-groups))
                   (group (completing-read
                           (format "Group [%s]: " ww-default-group)
                           group-names nil t nil nil
                           ww-default-group)))
              (ww/checkout project branch group)
              (ww-dashboard-refresh))))
      (call-interactively #'ww/checkout))))

(defun ww-dashboard-dispose ()
  "Dispose the worktree at point."
  (interactive)
  (let ((entry (ww--entry-at-point)))
    (unless (eq (plist-get entry :type) 'worktree)
      (user-error "Not on a worktree line"))
    (let* ((path (plist-get entry :path))
           (project (plist-get entry :project))
           (branch (plist-get entry :branch))
           (bare-path (plist-get entry :bare-path))
           (warnings '()))
      (let ((default-directory path))
        (when (magit-anything-modified-p)
          (push "Worktree has uncommitted changes" warnings))
        (condition-case nil
            (let ((ahead (string-to-number
                          (or (magit-git-string "rev-list" "--count"
                                                "@{u}..HEAD")
                              "0"))))
              (when (> ahead 0)
                (push (format "%d unpushed commit(s)" ahead) warnings)))
          (error nil)))
      (let ((prompt (if warnings
                        (format "Dispose %s/%s? Warnings:\n  - %s\n"
                                project branch
                                (string-join warnings "\n  - "))
                      (format "Dispose %s/%s? " project branch))))
        (when (yes-or-no-p prompt)
          (ww--dispose-workspace path project branch bare-path)
          (ww-dashboard-refresh)
          (message "Disposed worktree: %s/%s" project branch))))))

(defun ww-dashboard-magit ()
  "Open magit-status for the worktree or project at point."
  (interactive)
  (let ((entry (ww--entry-at-point)))
    (pcase (plist-get entry :type)
      ('worktree
       (ww--workspace-switch
        (ww--workspace-name
         (plist-get entry :project) (plist-get entry :branch)))
       (magit-status-setup-buffer (plist-get entry :path)))
      ('project
       (magit-status-setup-buffer (plist-get entry :bare-path)))
      (_ (user-error "Not on a project or worktree line")))))

;;;###autoload
(defun ww/dashboard ()
  "Toggle the worktree dashboard window."
  (interactive)
  (let* ((buffer (get-buffer-create ww-dashboard-buffer))
         (window (get-buffer-window buffer)))
    (if (and window (window-live-p window))
        (progn
          (with-current-buffer buffer
            (ww--stop-refresh-timer))
          (delete-window window))
      (let ((window
             (if ww-dashboard-side
                 (let* ((lateral-p (memq ww-dashboard-side '(left right)))
                        (size-param (if lateral-p 'window-width 'window-height))
                        (size-val (if lateral-p 50 0.35)))
                   (display-buffer-in-side-window
                    buffer
                    `((side . ,ww-dashboard-side)
                      (slot . 1)
                      (,size-param . ,size-val)
                      (preserve-size . ,(if lateral-p
                                            '(t . nil)
                                          '(nil . t)))
                      (window-parameters . ((no-delete-other-windows . t))))))
               (display-buffer buffer))))
        (with-current-buffer buffer
          (unless (eq major-mode 'ww-dashboard-mode)
            (ww-dashboard-mode))
          (ww--start-refresh-timer)
          (ww--render))
        (set-window-dedicated-p window t)
        (select-window window)))))

;;; ── Init ───────────────────────────────────────────────────────────────

(defcustom ww-keymap-prefix "C-c w"
  "Key prefix for worktree-workspaces global bindings.
Set to nil to disable automatic keybinding setup."
  :type '(choice (string :tag "Key prefix")
                 (const :tag "None" nil))
  :group 'worktree-workspaces)

;;;###autoload
(defun ww/setup-keybindings (&optional prefix)
  "Set up global keybindings for worktree commands.
Uses PREFIX or `ww-keymap-prefix'."
  (interactive)
  (let ((prefix (or prefix ww-keymap-prefix)))
    (when prefix
      (global-set-key (kbd (concat prefix " w")) #'ww/dashboard)
      (global-set-key (kbd (concat prefix " c")) #'ww/create)
      (global-set-key (kbd (concat prefix " C")) #'ww/clone)
      (global-set-key (kbd (concat prefix " s")) #'ww/switch)
      (global-set-key (kbd (concat prefix " d")) #'ww/dispose)
      (global-set-key (kbd (concat prefix " o")) #'ww/checkout))))

;;;###autoload
(defun ww/init ()
  "Initialize the worktree workspace system."
  (interactive)
  (ww/setup-keybindings)
  ;; Register dashboard as persp-common if applicable
  (when (boundp 'persp-common-buffer-filter-functions)
    (add-to-list 'persp-common-buffer-filter-functions
                 (lambda (buf)
                   (string-match-p (regexp-quote ww-dashboard-buffer)
                                   (buffer-name buf)))))
  (message "Worktree workspaces initialized"))

(provide 'worktree-workspaces)
;;; worktree-workspaces.el ends here
