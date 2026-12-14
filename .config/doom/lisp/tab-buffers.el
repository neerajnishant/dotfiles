;;; lisp/tab-buffers.el -*- lexical-binding: t; -*-
;;
;; A buffer list per tab-bar tab (C-x t 2), inside each workspace.
;;
;; Emacs already records the buffers you select in a tab (the frame's
;; `buffer-list' parameter) and saves them with the tab when you switch away.
;; This file fills the gaps:
;;   - a new tab starts with an empty list instead of a copy of the old one,
;;   - each workspace keeps its current tab's list when you switch workspaces
;;     (Doom saves the tabs, but not the current tab's buffers),
;;   - `SPC ,' shows only the current tab's buffers while tabs are on. Type
;;     `w SPC' in that prompt for the whole workspace. `SPC b b' stays Doom's
;;     workspace buffer switcher.
;;   - `SPC b t' removes a buffer from the current tab, leaving it open.
;;
;; It also gives some kinds of buffer a home tab (see `+tab-buffers-home-tabs'):
;; terminals open in the "Terminal" tab, agent-shell in "Agent", Magit in
;; "Git". The tab is created on first use, or reused if you made and named it
;; yourself (C-x t r). Files and folders opened from one of those tabs go back
;; to the last ordinary tab you used.
;;
;; Every workspace starts with the tabs in `+tab-buffers-workspace-tabs'. They
;; show the workspace's scratch buffer, whose directory is its project (see
;; lisp/workspace-project.el).

(defun +tab-buffers-list ()
  "Return the live buffers of the selected tab.
That is every buffer selected in the tab, plus the ones its windows show."
  (seq-filter #'buffer-live-p
              (delete-dups
               (append (mapcar #'window-buffer (window-list nil 'no-minibuf))
                       (frame-parameter nil 'buffer-list)
                       (frame-parameter nil 'buried-buffer-list)))))

(defun +tab-buffers-reset-h (&rest _)
  "Give a new tab an empty buffer list, unless it duplicates another tab."
  ;; This hook also runs when Emacs makes a frame's first tab. That tab keeps
  ;; its buffers, so only reset when there is more than one tab.
  (when (and (cdr (funcall tab-bar-tabs-function))
             (not (eq tab-bar-new-tab-choice 'clone)))
    (set-frame-parameter nil 'buffer-list nil)
    (set-frame-parameter nil 'buried-buffer-list nil)))

(add-hook 'tab-bar-tab-post-open-functions #'+tab-buffers-reset-h)

(when (< emacs-major-version 31)
  ;; Emacs 30 only restores a tab's buffer list when it is non-empty, so a tab
  ;; emptied by `+tab-buffers-reset-h' would pick up the previous tab's list.
  (add-hook 'tab-bar-tab-post-select-functions
            (defun +tab-buffers-restore-empty-lists-h (_from to)
              (when (window-configuration-p (alist-get 'wc to))
                (unless (seq-some #'buffer-live-p (alist-get 'wc-bl to))
                  (set-frame-parameter nil 'buffer-list nil))
                (unless (seq-some #'buffer-live-p (alist-get 'wc-bbl to))
                  (set-frame-parameter nil 'buried-buffer-list nil))))))

(after! persp-mode
  ;; Kept out of persp parameters: those are written to the session file, and
  ;; buffer objects can't be.
  (defvar +tab-buffers--saved (make-hash-table :test #'eq :weakness 'key)
    "Each workspace's current-tab buffer lists, keyed by perspective.")

  (defun +tab-buffers-save-h (&rest _)
    (when-let* ((persp (get-current-persp)))
      (puthash persp
               (cons (frame-parameter nil 'buffer-list)
                     (frame-parameter nil 'buried-buffer-list))
               +tab-buffers--saved)))

  (defun +tab-buffers-restore-h (&rest _)
    (let ((saved (gethash (get-current-persp) +tab-buffers--saved)))
      (set-frame-parameter nil 'buffer-list
                           (seq-filter #'buffer-live-p (car saved)))
      (set-frame-parameter nil 'buried-buffer-list
                           (seq-filter #'buffer-live-p (cdr saved)))))

  (add-hook 'persp-before-deactivate-functions #'+tab-buffers-save-h)
  ;; Run last, after persp-mode and Doom have rebuilt the windows and tabs.
  (add-hook 'persp-activated-functions #'+tab-buffers-restore-h 90))

(defun +tab-buffers--in-workspace-p (buffer)
  (or (not (bound-and-true-p persp-mode))
      (+workspace-contains-buffer-p buffer)))

(defvar +tab-buffers-source
  `( :name     "Tab"
     :narrow   ?t
     :category buffer
     :face     consult-buffer
     :history  buffer-name-history
     :state    ,#'consult--buffer-state
     :default  t
     :items
     ,(lambda ()
        (let ((tab-buffers (+tab-buffers-list)))
          (consult--buffer-query
           :sort 'visibility
           :as #'consult--buffer-pair
           :predicate (lambda (buffer)
                        (and (memq buffer tab-buffers)
                             (+tab-buffers--in-workspace-p buffer)))))))
  "Consult source for the current tab's buffers.")

(defvar +tab-buffers-workspace-source
  `( :name     "Workspace"
     :narrow   ?w
     :hidden   t
     :category buffer
     :face     consult-buffer
     :history  buffer-name-history
     :state    ,#'consult--buffer-state
     :items
     ,(lambda ()
        (consult--buffer-query
         :sort 'visibility
         :as #'consult--buffer-pair
         :predicate #'+tab-buffers--in-workspace-p)))
  "Consult source for every buffer in the current workspace.")

(defun +tab-buffers/switch-to-buffer ()
  "Switch to a buffer in the current tab.
Type `w SPC' to pick from the whole workspace instead. Without tabs, this
is Doom's usual workspace buffer switcher."
  (interactive)
  (if (bound-and-true-p tab-bar-mode)
      (consult-buffer '(+tab-buffers-source +tab-buffers-workspace-source))
    (call-interactively #'+vertico/switch-workspace-buffer)))

;; Bound to the key, not as a remap of `persp-switch-to-buffer': that command
;; is `SPC b b' too, which keeps Doom's switcher.
(map! :leader :desc "Switch tab buffer" "," #'+tab-buffers/switch-to-buffer)

(defun +tab-buffers/remove-buffer (buffer)
  "Remove BUFFER from the current tab's buffers, leaving it open.
Windows in this tab that show it go back to what they showed before. Other
tabs keep it."
  (interactive
   (list (get-buffer
          (completing-read
           "Remove from tab: "
           (seq-keep (lambda (buffer)
                       (let ((name (buffer-name buffer)))
                         (unless (string-prefix-p " " name) name)))
                     (+tab-buffers-list))
           nil t nil nil (buffer-name)))))
  (+tab-buffers--leave buffer)
  (+tab-buffers--refresh-centaur)
  (if (memq buffer (+tab-buffers-list))
      ;; Only possible for `*scratch*', when the tab has nothing else to show.
      (message "%s is all this tab has left" (buffer-name buffer))
    (message "Removed %s from this tab" (buffer-name buffer))))

(map! :leader :desc "Remove buffer from tab" "b t" #'+tab-buffers/remove-buffer)

;; Doom's tab line (`:ui tabs', centaur-tabs) shows the workspace's buffers.
;; While tab-bar tabs are on, show only the current tab's.
(after! centaur-tabs
  (advice-add '+tabs-buffer-list :filter-return
              (defun +tab-buffers--centaur-list-a (buffers)
                (if (bound-and-true-p tab-bar-mode)
                    (let ((tab-buffers (+tab-buffers-list)))
                      (seq-filter (lambda (buffer)
                                    (or (eq buffer (current-buffer))
                                        (memq buffer tab-buffers)))
                                  buffers))
                  buffers))))

(defun +tab-buffers--refresh-centaur (&rest _)
  "Redraw the tab line: centaur-tabs only notices changes to windows."
  (when (bound-and-true-p centaur-tabs-mode)
    (ignore-errors
      (centaur-tabs-buffer-update-groups)
      (centaur-tabs-display-update))))

;; After the Emacs 30 fix above has set the tab's lists.
(add-hook 'tab-bar-tab-post-select-functions #'+tab-buffers--refresh-centaur 90)


;;
;;; Home tabs

(defvar +tab-buffers-home-tabs
  '(("Agent"    . +tab-buffers-agent-p)
    ("Git"      . +tab-buffers-git-p)
    ("Terminal" . +tab-buffers-terminal-p))
  "Tabs that own a kind of buffer, as (TAB-NAME . PREDICATE).
PREDICATE is called with no arguments in the buffer. The first match wins.")

(defun +tab-buffers-agent-p ()
  ;; Also matches agent-shell's diff and viewport buffers. Comes before the
  ;; terminals because agent-shell is built on comint, like `shell-mode'.
  (string-prefix-p "agent-shell" (symbol-name major-mode)))

(defun +tab-buffers-git-p ()
  (or (derived-mode-p '(magit-mode git-rebase-mode))
      (bound-and-true-p git-commit-mode)))

(defun +tab-buffers-terminal-p ()
  (and (or (derived-mode-p '(vterm-mode eat-mode eshell-mode term-mode shell-mode))
           ;; `eshell' and `shell' show their buffer before turning on their
           ;; mode, so recognise them by name too.
           (string-match-p "\\`\\*e?shell\\*\\(?:<[0-9]+>\\)?\\'" (buffer-name)))
       ;; Leave Doom's popup terminals (SPC o t) as popups.
       (not (string-prefix-p "*doom:" (buffer-name)))))

(defun +tab-buffers--home (buffer)
  "Return the name of BUFFER's home tab, or nil."
  (with-current-buffer buffer
    (car (seq-find (lambda (rule) (funcall (cdr rule)))
                   +tab-buffers-home-tabs))))

(defun +tab-buffers--home-tab-p (tab)
  (and (alist-get 'explicit-name tab)
       (assoc (alist-get 'name tab) +tab-buffers-home-tabs)))

(defun +tab-buffers--tab-index (name)
  "Return the index of the tab the user or this file named NAME."
  (seq-position (funcall tab-bar-tabs-function) name
                (lambda (tab name)
                  (and (alist-get 'explicit-name tab)
                       (equal (alist-get 'name tab) name)))))

(defun +tab-buffers--last-ordinary-tab ()
  "Return the index of the most recently used tab that isn't a home tab."
  (let (best best-time)
    (seq-do-indexed
     (lambda (tab i)
       (unless (or (eq (car tab) 'current-tab) (+tab-buffers--home-tab-p tab))
         (let ((time (or (alist-get 'time tab) 0)))
           (when (or (null best) (> time best-time))
             (setq best i best-time time)))))
     (funcall tab-bar-tabs-function))
    best))

(defun +tab-buffers--target (buffer)
  "Return where BUFFER should go: a home tab name, `ordinary', or nil.
nil means show it in the current tab as usual."
  (when (and (buffer-live-p buffer)
             (not (frame-parent))
             (not (window-minibuffer-p)))
    (let ((home (+tab-buffers--home buffer))
          (current (assq 'current-tab (funcall tab-bar-tabs-function))))
      (cond
       (home
        (unless (and (alist-get 'explicit-name current)
                     (equal (alist-get 'name current) home))
          home))
       ;; A file or folder opened from a home tab, e.g. from Magit or by the
       ;; agent.
       ((and (or (buffer-local-value 'buffer-file-name buffer)
                 (with-current-buffer buffer (derived-mode-p 'dired-mode)))
             (+tab-buffers--home-tab-p current))
        'ordinary)))))

(defun +tab-buffers--leave (buffer)
  "Take BUFFER out of the selected tab: out of its list and window history.
Windows showing BUFFER go back to what they showed before, else `*scratch*'.
Used before BUFFER moves to another tab, since something may already have
shown it here: in Doom, persp-mode switches the window to a newly visited
file before `find-file' displays it."
  (dolist (window (window-list nil 'nomini))
    (when (and (eq (window-buffer window) buffer)
               (not (window-dedicated-p window)))
      ;; Not `switch-to-prev-buffer': Doom's workspace filter makes it skip
      ;; `*scratch*' and pick some other file of the workspace.
      (if-let* ((prev (seq-find (lambda (entry)
                                  (and (buffer-live-p (car entry))
                                       (not (eq (car entry) buffer))))
                                (window-prev-buffers window))))
          (apply #'set-window-buffer-start-and-point window prev)
        (set-window-buffer window (doom-fallback-buffer))))
    (unrecord-window-buffer window buffer))
  (dolist (param '(buffer-list buried-buffer-list))
    (set-frame-parameter nil param (delq buffer (frame-parameter nil param)))))

(defun +tab-buffers--usable-window-p (window)
  (and (not (window-minibuffer-p window))
       (not (window-dedicated-p window))
       (not (window-parameter window 'window-side))))

(defun +tab-buffers--show-here (buffer alist)
  "Show BUFFER in the selected tab and return its window, or nil."
  (when-let* ((window (or (get-buffer-window buffer)
                          (and (+tab-buffers--usable-window-p (selected-window))
                               (selected-window))
                          (get-largest-window nil nil t))))
    (window--display-buffer buffer window 'reuse alist)))

(defun +tab-buffers-display-in-home-tab (buffer alist)
  "Display action: show BUFFER in the tab it belongs to.
Return nil, so the usual display rules apply, when BUFFER stays put."
  (with-demoted-errors "Home tab: %S"
    (when-let* ((target (+tab-buffers--target buffer)))
      (+tab-buffers--leave buffer)
      (if-let* ((index (if (eq target 'ordinary)
                           (+tab-buffers--last-ordinary-tab)
                         (+tab-buffers--tab-index target))))
          (progn (tab-bar-select-tab (1+ index))
                 (+tab-buffers--show-here buffer alist))
        (display-buffer-in-new-tab
         buffer (if (stringp target) `((tab-name . ,target) ,@alist) alist))))))

;; This runs ahead of `display-buffer-alist', which Doom's popup system
;; rewrites and `SPC o T' turns off. The action returns nil for every buffer
;; that has nowhere else to go, so other display rules are untouched.
(unless (memq #'+tab-buffers-display-in-home-tab
              (car display-buffer-overriding-action))
  (push #'+tab-buffers-display-in-home-tab
        (car display-buffer-overriding-action)))

(defun +tab-buffers--go-home-a (buffer &optional norecord)
  "Before a buffer picked with consult is shown, move to its tab."
  (unless norecord
    (when-let* ((buffer (get-buffer buffer))
                (target (+tab-buffers--target buffer)))
      (+tab-buffers--leave buffer)
      (if-let* ((index (if (eq target 'ordinary)
                           (+tab-buffers--last-ordinary-tab)
                         (+tab-buffers--tab-index target))))
          (tab-bar-select-tab (1+ index))
        (tab-bar-new-tab)
        (when (stringp target)
          (tab-bar-rename-tab target)))
      (when-let* ((window (get-buffer-window buffer)))
        (select-window window)))))

;; `SPC b b', `SPC b B' and other consult buffer pickers switch buffers
;; directly rather than through `display-buffer'.
(advice-add 'consult--buffer-action :before #'+tab-buffers--go-home-a)


;;
;;; Starting tabs

(defvar +tab-buffers-workspace-tabs '("Code" "Git" "Agent" "Terminal")
  "Tabs every workspace starts with, left to right.
You land on the first one. Set this to nil to start with a single tab.")

(after! persp-mode
  (defun +tab-buffers-create-workspace-tabs-h (&rest _)
    "Give a workspace its starting tabs the first time it is shown.
A new workspace's tabs can only be made once it is the active one, which in
Doom is right after it is created. Workspaces restored from a session that
already have tabs are left alone."
    (when-let* ((persp (get-current-persp)))
      (unless (or (null +tab-buffers-workspace-tabs)
                  (persp-parameter '+tab-buffers-tabs-created persp)
                  (persp-parameter 'tab-bar-tabs persp)
                  ;; The daemon's hidden startup frame; wait for a real one.
                  (and (daemonp) (eq (selected-frame) terminal-frame)))
        (set-persp-parameter '+tab-buffers-tabs-created t persp)
        ;; Renaming a tab while the tab bar is hidden echoes a message.
        (let ((inhibit-message t))
          (tab-bar-rename-tab (car +tab-buffers-workspace-tabs))
          (dolist (name (cdr +tab-buffers-workspace-tabs))
            (tab-bar-new-tab)
            (tab-bar-rename-tab name)))
        (tab-bar-select-tab 1))))

  ;; After Doom has loaded the workspace's (empty) tab list.
  (add-hook 'persp-activated-functions #'+tab-buffers-create-workspace-tabs-h 95))
