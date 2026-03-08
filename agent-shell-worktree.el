;;; agent-shell-worktree.el --- Agent-shell integration for worktree-workspaces -*- lexical-binding: t; -*-
;;
;; Copyright (C) 2026 J. Aaron Farr
;;
;; Author: J. Aaron Farr <jaaron@users.noreply.github.com>
;; Maintainer: J. Aaron Farr <jaaron@users.noreply.github.com>
;; Created: March 01, 2026
;; Version: 0.1.0
;; Keywords: git, worktree, magit, ai, agents
;; Homepage: https://github.com/farra/worktree-workspaces
;; Package-Requires: ((emacs "27.1") (worktree-workspaces "0.1.0") (agent-shell "0.1.0"))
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
;; Extends `worktree-workspaces' with agent-shell integration:
;;
;; - Agent session discovery per worktree (matched by default-directory)
;; - Dashboard sub-lines showing agent status under each worktree
;; - Launch agents directly from the dashboard (`a' key)
;; - Issue-to-worktree-to-agent workflow using forge
;;   (`i' key or `aswt/issue' command)
;;
;; Install: require this package after worktree-workspaces and agent-shell,
;; then call `aswt/init'.
;;
;;; Code:

(require 'eieio)
(require 'worktree-workspaces)
(require 'seq)

;; agent-shell dependencies — required at runtime
(declare-function agent-shell-buffers "agent-shell" ())
(declare-function agent-shell-manager--get-status "agent-shell-manager" (buffer))
(declare-function agent-shell-manager--get-buffer-config "agent-shell-manager" (buffer))
(declare-function agent-shell--config-icon "agent-shell" (&key config))
(declare-function agent-shell "agent-shell" (&optional new))
(declare-function agent-shell-new-shell "agent-shell" ())
(declare-function agent-shell-start "agent-shell" t)
(declare-function agent-shell-select-config "agent-shell" t)
(defvar agent-shell-agent-configs)

;; forge dependencies — soft, only needed for issue workflow
(declare-function forge-get-repository "forge-core" (&rest demand))
(declare-function forge--list-topics "forge-topics" (spec &optional repo))
(declare-function forge--topics-spec "forge-topics" (&rest args))

;; nerd-icons — soft, for agent config icons
(declare-function nerd-icons-codicon "nerd-icons" (icon-name &rest args))
(declare-function nerd-icons-faicon "nerd-icons" (icon-name &rest args))

;;; ── Customization ──────────────────────────────────────────────────────

(defgroup agent-shell-worktree nil
  "Agent-shell integration for worktree-workspaces."
  :group 'worktree-workspaces
  :prefix "aswt-")

(defcustom aswt-agent-config-icons t
  "When non-nil, use agent-shell config icons for agents in the dashboard.
Falls back to a generic robot icon when unavailable."
  :type 'boolean
  :group 'agent-shell-worktree)

(defcustom aswt-issue-agent-config 'claude-code
  "Agent config identifier for issue worktrees.
When non-nil, automatically uses this agent without prompting.
Set to nil to be prompted each time."
  :type '(choice (const :tag "Prompt each time" nil)
                 (const :tag "Claude Code" claude-code)
                 (symbol :tag "Other agent identifier"))
  :group 'agent-shell-worktree)

(defcustom aswt-issue-branch-prefix "issue/"
  "Branch name prefix for issue-derived worktrees."
  :type 'string
  :group 'agent-shell-worktree)

;;; ── Agent Discovery ────────────────────────────────────────────────────

(defun aswt--get-agents (worktree-path)
  "Return agent-shell buffers whose default-directory is in WORKTREE-PATH.
Each entry: (:buffer BUF :name NAME :status STATUS :config CONFIG)."
  (when (fboundp 'agent-shell-buffers)
    (let ((expanded (file-name-as-directory (expand-file-name worktree-path)))
          (result '()))
      (dolist (buf (agent-shell-buffers))
        (when (buffer-live-p buf)
          (let ((buf-dir (expand-file-name
                          (buffer-local-value 'default-directory buf))))
            (when (string-prefix-p expanded buf-dir)
              (let* ((name (buffer-name buf))
                     (agent-name (if (string-match "^\\(.*?\\) Agent @ " name)
                                     (match-string 1 name)
                                   "Agent"))
                     (status (progn
                               (require 'agent-shell-manager nil t)
                               (if (fboundp 'agent-shell-manager--get-status)
                                   (agent-shell-manager--get-status buf)
                                 "unknown")))
                     (config (when (fboundp 'agent-shell-manager--get-buffer-config)
                               (agent-shell-manager--get-buffer-config buf))))
                (push (list :buffer buf :name agent-name :status status
                            :config config)
                      result))))))
      (nreverse result))))

(defun aswt--has-agents-p (worktree-path)
  "Return non-nil if WORKTREE-PATH has active agent-shell sessions."
  (ww--cached-get 'agents worktree-path #'aswt--get-agents))

;;; ── Dashboard Rendering ────────────────────────────────────────────────

(defun aswt--icon (key &optional face)
  "Return a propertized icon for KEY with optional FACE.
KEY: robot."
  (let ((icon
         (if (fboundp 'nerd-icons-faicon)
             (pcase key
               ('robot (nerd-icons-faicon "nf-fa-robot" :face face)))
           (let ((ch (pcase key ('robot ">"))))
             (if face (propertize ch 'face face) ch)))))
    (or icon "")))

(defun aswt--render-agent (agent path project branch win-width)
  "Render one agent line for AGENT plist.
PATH, PROJECT, and BRANCH identify the parent worktree.
WIN-WIDTH is the window body width for alignment."
  (let* ((config-icon
          (when aswt-agent-config-icons
            (when-let ((config (plist-get agent :config)))
              (when (fboundp 'agent-shell--config-icon)
                (let ((s (agent-shell--config-icon :config config)))
                  (unless (string-empty-p s) s))))))
         (icon (or config-icon (aswt--icon 'robot)))
         (agent-name (plist-get agent :name))
         (agent-status (plist-get agent :status))
         (status-face
          (pcase agent-status
            ("ready" 'success)
            ("working" 'font-lock-keyword-face)
            ("waiting" 'warning)
            ("killed" 'error)
            (_ 'font-lock-comment-face)))
         (colored-name (propertize agent-name 'face status-face))
         (status-str (propertize agent-status 'face status-face))
         (prefix-len (+ 6 (length icon) (length agent-name)))
         (pad-len (max 1 (- win-width prefix-len (length agent-status))))
         (line (concat "     " icon " "
                       colored-name
                       (make-string pad-len ?\s)
                       status-str)))
    (ww--insert-line
     line
     (list :type 'agent
           :buffer (plist-get agent :buffer)
           :worktree-path path
           :project project :branch branch)
     'bold t)))

(defun aswt--render-worktree-agents (wt project bare-path win-width)
  "Render agent sub-lines for worktree WT.
Called via `ww-render-worktree-functions'.
PROJECT, BARE-PATH unused except for context.  WIN-WIDTH for alignment."
  (ignore bare-path)
  (let* ((path (plist-get wt :path))
         (branch (plist-get wt :branch))
         (agents (ww--cached-get 'agents path #'aswt--get-agents)))
    (dolist (agent agents)
      (aswt--render-agent agent path project branch win-width))))

;;; ── Dashboard Actions ──────────────────────────────────────────────────

(defun aswt-dashboard-agent ()
  "Launch a new agent-shell session in the worktree at point."
  (interactive)
  (let ((entry (ww--entry-at-point)))
    (unless (eq (plist-get entry :type) 'worktree)
      (user-error "Not on a worktree line"))
    (let ((project (plist-get entry :project))
          (branch (plist-get entry :branch))
          (path (plist-get entry :path)))
      (let ((ws-name (ww--workspace-name project branch)))
        (unless (ww--workspace-switch ws-name)
          (ww--open-workspace path project branch)))
      (let ((default-directory (file-name-as-directory path)))
        (cond
         ((fboundp 'agent-shell-new-shell) (agent-shell-new-shell))
         ((fboundp 'agent-shell) (agent-shell t))
         (t (user-error "agent-shell not available")))))))

(defun aswt-dashboard-action-agent ()
  "Handle RET on an agent line — switch workspace and show agent buffer."
  (let ((entry (ww--entry-at-point)))
    (when (eq (plist-get entry :type) 'agent)
      (let ((buf (plist-get entry :buffer))
            (project (plist-get entry :project))
            (branch (plist-get entry :branch)))
        (when (buffer-live-p buf)
          (ww--workspace-switch
           (ww--workspace-name project branch))
          (pop-to-buffer buf)))
      t)))

(defun aswt--dispose-agents (path)
  "Kill agent-shell buffers associated with PATH.
Called via `ww-dispose-functions'."
  (dolist (agent (aswt--get-agents path))
    (when-let ((buf (plist-get agent :buffer)))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

;;; ── Issue → Worktree → Agent ──────────────────────────────────────────

(defun aswt--issue-branch (number)
  "Derive a branch name for issue NUMBER."
  (format "%s%d" aswt-issue-branch-prefix number))

(defun aswt--format-issue-context (issue)
  "Format ISSUE (a forge-issue object) as a prompt string for an agent."
  (let* ((number (oref issue number))
         (title (oref issue title))
         (body (or (oref issue body) ""))
         (author (or (oref issue author) "unknown"))
         (labels (when (slot-boundp issue 'labels)
                   (mapcar #'cadr (oref issue labels))))
         (posts (when (slot-boundp issue 'posts)
                  (oref issue posts)))
         (parts (list (format "This worktree was created to investigate and solve the following GitHub issue:\n")
                      (format "## Issue #%d: %s\n" number title)
                      (format "**Author:** @%s" author)
                      (when labels
                        (format "\n**Labels:** %s" (string-join labels ", ")))
                      (format "\n\n%s" body))))
    (when posts
      (setq parts (append parts (list "\n\n### Comments\n")))
      (dolist (post posts)
        (let ((post-author (or (oref post author) "unknown"))
              (post-date (or (oref post created) ""))
              (post-body (or (oref post body) "")))
          (setq parts (append parts
                              (list (format "\n**@%s** (%s):\n%s\n"
                                            post-author post-date post-body)))))))
    (string-join (delq nil parts))))

(defun aswt--forge-repo (project)
  "Get the forge repository object for PROJECT."
  (unless (require 'forge nil t)
    (user-error "forge is not available"))
  (let* ((clone (seq-find (lambda (c) (string= (plist-get c :name) project))
                          (ww--list-bare-clones)))
         (bare-path (and clone (plist-get clone :path)))
         (worktrees (and bare-path (ww--list-worktrees bare-path)))
         (context-dir (or (and worktrees (nth 0 (car worktrees)))
                          bare-path)))
    (unless context-dir
      (user-error "No bare clone found for: %s" project))
    (let ((default-directory (file-name-as-directory context-dir)))
      (or (forge-get-repository :tracked?)
          (user-error "No forge data for %s. Run forge-pull from a worktree first"
                      project)))))

;; NOTE: forge--list-topics and forge--topics-spec are internal APIs.
;; These may break between forge versions; no public alternative exists.
(defun aswt--list-forge-issues (repo)
  "Return open issues from forge REPO's local database."
  (let ((issues (forge--list-topics
                 (forge--topics-spec :type 'issue :state 'open :active nil :limit nil)
                 repo)))
    (sort issues (lambda (a b) (< (oref a number) (oref b number))))))

(defun aswt--issue-completion-table (candidates)
  "Build a completion table from CANDIDATES that preserves order."
  (let ((strings (mapcar #'car candidates)))
    (lambda (input predicate action)
      (if (eq action 'metadata)
          '(metadata (display-sort-function . identity)
                     (cycle-sort-function . identity))
        (complete-with-action action strings input predicate)))))

(defun aswt--select-issue (repo)
  "Prompt to select a single issue from REPO."
  (let* ((issues (aswt--list-forge-issues repo))
         (_ (unless issues (user-error "No open issues found")))
         (candidates (mapcar (lambda (issue)
                               (cons (format "#%-5d %s"
                                             (oref issue number)
                                             (oref issue title))
                                     issue))
                             issues))
         (table (aswt--issue-completion-table candidates))
         (choice (completing-read "Issue: " table nil t)))
    (cdr (assoc choice candidates))))

(defun aswt--select-issues (repo)
  "Prompt to select multiple issues from REPO."
  (let* ((issues (aswt--list-forge-issues repo))
         (_ (unless issues (user-error "No open issues found")))
         (candidates (mapcar (lambda (issue)
                               (cons (format "#%-5d %s"
                                             (oref issue number)
                                             (oref issue title))
                                     issue))
                             issues))
         (table (aswt--issue-completion-table candidates))
         (choices (completing-read-multiple "Issues: " table nil t)))
    (mapcar (lambda (choice) (cdr (assoc choice candidates))) choices)))

(defun aswt--resolve-agent-config ()
  "Resolve the agent config for issue worktrees."
  (or (and aswt-issue-agent-config
           (require 'agent-shell nil t)
           (seq-find (lambda (c)
                       (eq (map-elt c :identifier)
                           aswt-issue-agent-config))
                     agent-shell-agent-configs))
      (and (fboundp 'agent-shell-select-config)
           (agent-shell-select-config :prompt "Agent for issue: "))
      (user-error "agent-shell not available")))

(defun aswt--create-issue-worktree (project issue &optional group)
  "Create a worktree for ISSUE in PROJECT.
GROUP defaults to `ww-default-group'.  Returns the worktree path."
  (let* ((group (or group ww-default-group))
         (number (oref issue number))
         (branch (aswt--issue-branch number))
         (dest (ww--worktree-dir project branch group)))
    (if (file-exists-p dest)
        (progn
          (message "Worktree already exists for #%d, switching to it" number)
          (let ((ws-name (ww--workspace-name project branch)))
            (unless (ww--workspace-switch ws-name)
              (ww--open-workspace dest project branch)))
          dest)
      (ww/create project branch group)
      dest)))

;;;###autoload
(defun aswt/issue (project issue &optional group)
  "Create a worktree for a GitHub ISSUE and launch an agent.
PROJECT is a bare clone name, ISSUE is a forge-issue object."
  (interactive
   (let* ((clones (ww--list-bare-clones))
          (names (mapcar (lambda (c) (plist-get c :name)) clones))
          (project (completing-read "Project: " names nil t))
          (repo (aswt--forge-repo project))
          (issue (aswt--select-issue repo))
          (group-names (mapcar #'car ww-groups))
          (group (completing-read
                  (format "Group [%s]: " ww-default-group)
                  group-names nil t nil nil
                  ww-default-group)))
     (list project issue group)))
  (let* ((group (or group ww-default-group))
         (dest (aswt--create-issue-worktree project issue group))
         (config (aswt--resolve-agent-config))
         (context (aswt--format-issue-context issue)))
    (let ((default-directory (file-name-as-directory dest)))
      (require 'agent-shell nil t)
      (if (fboundp 'agent-shell-start)
          (let ((shell-buffer (agent-shell-start :config config)))
            (when (and shell-buffer (buffer-live-p shell-buffer))
              (with-current-buffer shell-buffer
                (goto-char (point-max))
                (insert context))
              (kill-new context)
              (pop-to-buffer shell-buffer)))
        (user-error "agent-shell not available")))
    ;; Ensure dashboard is visible
    (let* ((buffer (get-buffer ww-dashboard-buffer))
           (window (and buffer (get-buffer-window buffer))))
      (unless (and window (window-live-p window))
        (ww/dashboard)))
    (message "Created worktree + agent for issue #%d: %s"
             (oref issue number) (oref issue title))))

;;;###autoload
(defun aswt/issue-batch (project issues &optional group)
  "Create worktrees and agents for multiple GitHub ISSUES in PROJECT."
  (interactive
   (let* ((clones (ww--list-bare-clones))
          (names (mapcar (lambda (c) (plist-get c :name)) clones))
          (project (completing-read "Project: " names nil t))
          (repo (aswt--forge-repo project))
          (issues (aswt--select-issues repo))
          (group-names (mapcar #'car ww-groups))
          (group (completing-read
                  (format "Group [%s]: " ww-default-group)
                  group-names nil t nil nil
                  ww-default-group)))
     (list project issues group)))
  (let* ((group (or group ww-default-group))
         (config (aswt--resolve-agent-config))
         (created 0))
    (require 'agent-shell nil t)
    (unless (fboundp 'agent-shell-start)
      (user-error "agent-shell not available"))
    (dolist (issue issues)
      (let* ((dest (aswt--create-issue-worktree project issue group))
             (context (aswt--format-issue-context issue))
             (default-directory (file-name-as-directory dest)))
        (let ((shell-buffer (agent-shell-start :config config)))
          (when (and shell-buffer (buffer-live-p shell-buffer))
            (with-current-buffer shell-buffer
              (goto-char (point-max))
              (insert context))))
        (cl-incf created)))
    (let* ((buffer (get-buffer ww-dashboard-buffer))
           (window (and buffer (get-buffer-window buffer))))
      (unless (and window (window-live-p window))
        (ww/dashboard)))
    (message "Created %d worktree(s) with agents for: %s"
             created
             (mapconcat (lambda (i) (format "#%d" (oref i number)))
                        issues ", "))))

(defun aswt-dashboard-issue ()
  "Create issue worktree(s) from the project at point in the dashboard."
  (interactive)
  (let ((entry (ww--entry-at-point)))
    (if-let ((project (plist-get entry :project)))
        (let* ((repo (aswt--forge-repo project))
               (issues (aswt--select-issues repo))
               (group-names (mapcar #'car ww-groups))
               (group (completing-read
                       (format "Group [%s]: " ww-default-group)
                       group-names nil t nil nil
                       ww-default-group)))
          (if (= (length issues) 1)
              (aswt/issue project (car issues) group)
            (aswt/issue-batch project issues group))
          (ww-dashboard-refresh))
      (call-interactively #'aswt/issue))))

;;; ── Dashboard RET Override ─────────────────────────────────────────────

(defun aswt--dashboard-action-advice (orig-fn)
  "Around advice for `ww-dashboard-action' to handle agent entries.
If the entry at point is an agent, handle it; otherwise call ORIG-FN."
  (let ((entry (ww--entry-at-point)))
    (if (eq (plist-get entry :type) 'agent)
        (aswt-dashboard-action-agent)
      (funcall orig-fn))))

;;; ── Init ───────────────────────────────────────────────────────────────

;;;###autoload
(defun aswt/init ()
  "Initialize agent-shell-worktree integration.
Hooks into worktree-workspaces extension points."
  (interactive)
  ;; Active predicate: worktrees with agents are active
  (add-to-list 'ww-active-predicates #'aswt--has-agents-p)
  ;; Dispose hook: kill agent buffers before workspace teardown
  (add-to-list 'ww-dispose-functions #'aswt--dispose-agents)
  ;; Dashboard rendering: agent sub-lines under worktrees
  (add-to-list 'ww-render-worktree-functions #'aswt--render-worktree-agents)
  ;; Dashboard keybindings
  (add-to-list 'ww-dashboard-extra-keymap-setup-functions
               (lambda (map)
                 (define-key map (kbd "a") #'aswt-dashboard-agent)
                 (define-key map (kbd "i") #'aswt-dashboard-issue)))
  ;; Dashboard help text
  (add-to-list 'ww-dashboard-extra-help "[a]gent [i]ssue")
  ;; RET on agent lines
  (advice-add 'ww-dashboard-action :around #'aswt--dashboard-action-advice)
  (message "agent-shell-worktree initialized"))

(provide 'agent-shell-worktree)
;;; agent-shell-worktree.el ends here
