;;; lisp/workspace-project.el -*- lexical-binding: t; -*-
;;
;; A project or folder, and a scratch buffer, for each workspace.
;;
;; Doom keeps a workspace's project in its `+workspace-project' parameter, and
;; saves it with the session, but only sets it when `SPC p p' makes a new
;; workspace. Here it is also set:
;;   - by `SPC TAB n', which asks for a project or folder first,
;;   - by `SPC p p' when Doom reuses the empty workspace you were in,
;;   - in a workspace without one, by the first folder, or file in a project,
;;     that you pick in a file prompt and open: `SPC .', `SPC p .', `SPC f f',
;;     `C-x C-f', `C-x d' and the like.
;;
;; Each workspace also has its own scratch buffer, "*scratch: NAME*", which Doom
;; shows when a workspace or tab has nothing else. Its directory is the
;; workspace's project: commands take their directory from the buffer you are
;; in, so Magit, terminals and agents started from it open there. The first
;; workspace (`main') keeps `*scratch*' until it is renamed.

(defun +workspace-project-root (&optional persp)
  "Return the project or folder of PERSP (default: the current workspace)."
  (when-let* (((bound-and-true-p persp-mode))
              (root (persp-parameter '+workspace-project
                                     (or persp (get-current-persp))))
              ((file-directory-p root)))
    (file-name-as-directory root)))


;;
;;; A scratch buffer per workspace

(defvar +workspace-project--scratch-dir
  (buffer-local-value 'default-directory
                      (get-buffer-create doom-fallback-buffer-name))
  "The directory of scratch buffers in workspaces without a project.")

(defvar +workspace-project--new nil
  "The name of the workspace `+workspace-new' is setting up, while it does.")

(defun +workspace-project--scratch-name (workspace)
  "Return the name of the scratch buffer of the workspace named WORKSPACE."
  (if (or (null workspace)
          (equal workspace +workspaces-main)
          (equal workspace persp-nil-name))
      doom-fallback-buffer-name
    (format "*scratch: %s*" workspace)))

;; Doom asks `doom-fallback-buffer' for its placeholder: in new workspaces and
;; tabs, when you kill a workspace's last buffer, and so on. With Doom's
;; dashboard on, `main' would keep the dashboard.
(defun +workspace-project--fallback-a (fn)
  "Return the current workspace's own scratch buffer."
  (let* ((workspace (or +workspace-project--new
                        (and (bound-and-true-p persp-mode)
                             (+workspace-current-name))))
         (name (+workspace-project--scratch-name workspace)))
    (if (equal name doom-fallback-buffer-name)
        (funcall fn)
      (or (get-buffer name)
          (let (buffer-list-update-hook)
            (with-current-buffer (get-buffer-create name)
              (when (and (functionp initial-major-mode)
                         (not (eq initial-major-mode 'fundamental-mode)))
                (funcall initial-major-mode))
              (setq default-directory
                    (or (+workspace-project-root (+workspace-get workspace t))
                        +workspace-project--scratch-dir))
              (current-buffer)))))))

(advice-add 'doom-fallback-buffer :around #'+workspace-project--fallback-a)

(defun +workspace-project-sync-scratch ()
  "Point the current workspace's scratch buffer at its project."
  (when (bound-and-true-p persp-mode)
    (with-current-buffer (doom-fallback-buffer)
      (setq default-directory (or (+workspace-project-root)
                                  +workspace-project--scratch-dir)))))

(defun +workspace-project--sync-scratch-h ()
  ;; Wait until the command is over. `SPC p p' let-binds `default-directory'
  ;; around the switch, in what may be the scratch buffer itself, and would
  ;; undo it.
  (when (zerop (minibuffer-depth))
    (remove-hook 'post-command-hook #'+workspace-project--sync-scratch-h)
    (+workspace-project-sync-scratch)))

(defun +workspace-project--sync-scratch-later (&rest _)
  (add-hook 'post-command-hook #'+workspace-project--sync-scratch-h))

(after! persp-mode
  ;; Doom fills a new workspace's window before switching to it, so tell the
  ;; fallback buffer which workspace that is.
  (advice-add '+workspace-new :around
              (defun +workspace-project--new-a (fn name)
                (let ((+workspace-project--new name))
                  (funcall fn name))))

  (add-hook 'persp-renamed-functions
            (defun +workspace-project--rename-scratch-h (_persp old new)
              "Rename the workspace's scratch buffer with it."
              (let ((old-name (+workspace-project--scratch-name old))
                    (new-name (+workspace-project--scratch-name new)))
                (when-let* ((buffer (get-buffer old-name))
                            ((not (get-buffer new-name))))
                  (with-current-buffer buffer
                    (rename-buffer new-name))))))

  ;; Once the workspace is gone: while persp-mode kills its other buffers, Doom
  ;; asks for the fallback buffer, which would bring the scratch buffer back.
  (advice-add 'persp-kill :after
              (defun +workspace-project--kill-scratch-a (&rest _)
                "Kill the scratch buffers of workspaces that no longer exist."
                (dolist (buffer (buffer-list))
                  (let ((name (buffer-name buffer)))
                    (when (and (string-match "\\`\\*scratch: \\(.+\\)\\*\\'" name)
                               (not (+workspace-exists-p (match-string 1 name))))
                      ;; Doom refuses to kill the current fallback buffer.
                      (let ((kill-buffer-query-functions nil))
                        (kill-buffer buffer))))))))


;;
;;; Setting the project

(after! persp-mode
  (add-hook 'persp-activated-functions #'+workspace-project--sync-scratch-later)

  (defun +workspace-project--remember-a (fn &optional dir)
    "Record the project on the workspace `SPC p p' lands in.
Doom doesn't when it reuses the empty workspace you were in."
    (let* ((default-directory (or dir default-directory))
           (name (doom-project-name))
           (root (file-truename default-directory)))
      (unwind-protect (funcall fn dir)
        ;; Not if it failed before switching, nor for a renamed duplicate,
        ;; which Doom has already recorded.
        (when (equal (+workspace-current-name) name)
          (set-persp-parameter '+workspace-project root))
        (+workspace-project--sync-scratch-later))))

  (advice-add '+workspaces-switch-to-project-h
              :around #'+workspace-project--remember-a)

  (defun +workspace-project--open (dir)
    "Switch to a workspace for DIR, making it if needed, and record DIR there."
    (let ((root (file-name-as-directory (file-truename dir))))
      (if (when-let* ((project (doom-project-root root)))
            (file-equal-p project root))
          ;; A project: let Doom name the workspace, as `SPC p p' does.
          (let ((+workspaces-on-switch-project-behavior t)
                (+workspaces-switch-project-function #'ignore))
            (projectile-add-known-project root)
            (+workspaces-switch-to-project-h root))
        ;; Any other folder: name the workspace after it.
        (let* ((base (file-name-nondirectory (directory-file-name root)))
               (name base)
               (n 1))
          (while (when-let* ((ws (+workspace-get name t)))
                   (not (ignore-errors
                          (file-equal-p (persp-parameter '+workspace-project ws)
                                        root))))
            (setq name (format "%s<%d>" base (cl-incf n))))
          (+workspace-switch name t)
          (set-persp-parameter '+workspace-project root)
          (+workspace-project--sync-scratch-later)
          (+workspace-message (format "Switched to '%s'" name) 'success)))))

  (defun +workspace-project/new (&optional clone-p)
    "Make a workspace for a project or folder, or with none.
If there is one for it already, switch to that. With a prefix argument, clone
the current workspace, like Doom's `+workspace/new'."
    (interactive "P")
    (if clone-p
        (+workspace/new nil t)
      (require 'projectile)
      (let* ((other "Other folder…")
             (none "No project")
             (choices (append (mapcar #'abbreviate-file-name
                                      (projectile-known-projects))
                              (list other none)))
             (choice (completing-read
                      "New workspace for: "
                      (lambda (string pred action)
                        (if (eq action 'metadata)
                            '(metadata (display-sort-function . identity)
                                       (cycle-sort-function . identity))
                          (complete-with-action action choices string pred)))
                      nil t)))
        (cond ((member choice (list none "")) (+workspace/new))
              ((equal choice other)
               (+workspace-project--open
                (read-directory-name "Folder: " nil nil t)))
              (t (+workspace-project--open choice))))))

  ;; `SPC TAB n' and `C-t'.
  (map! [remap +workspace/new] #'+workspace-project/new)

  ;; Claiming a project: whichever command shows the prompt (`find-file',
  ;; Doom's `+default/browse-project', `dired'...), what you pick goes through
  ;; `read-file-name'. Once the command is over, if the window you are in
  ;; shows what you picked, the workspace takes it. Files that code opens
  ;; don't count, nor folders you walk through in dired, nor other uses of a
  ;; file prompt (`insert-file', copying, renaming).
  (defvar +workspace-project--picked nil
    "File names picked in a file prompt during the current command.")

  (defun +workspace-project--note-pick-a (name)
    (when (and (stringp name) (not (string-empty-p name)))
      (push (expand-file-name name) +workspace-project--picked))
    name)

  (advice-add 'read-file-name :filter-return #'+workspace-project--note-pick-a)

  (defun +workspace-project--same-file-p (a b)
    (or (equal (directory-file-name a) (directory-file-name b))
        (ignore-errors (file-equal-p a b))))

  (defun +workspace-project--claim (picked)
    "Give a workspace without a project the file or folder you opened.
That is what the selected window shows, if it is among PICKED. A folder gives
its project, or itself if it is in none. A file gives its project, if it has
one. Your home directory never counts."
    (when-let* (((get-current-persp))
                ((not (+workspace-project-root)))
                (path (with-current-buffer (window-buffer)
                        (cond (buffer-file-name)
                              ((derived-mode-p 'dired-mode) default-directory))))
                (path (expand-file-name path))
                ((seq-some (lambda (name) (+workspace-project--same-file-p name path))
                           picked)))
      (let* ((folder-p (file-directory-p path))
             (project (doom-project-root (if folder-p
                                             path
                                           (file-name-directory path))))
             ;; Not your home directory. ~/.git (the dotfiles) makes it the
             ;; project of everything under it that is in no other one.
             (project (unless (and project (file-equal-p project "~/"))
                        project))
             (root (or project
                       (and folder-p (not (file-equal-p path "~/")) path))))
        (when root
          (setq root (file-name-as-directory (file-truename root)))
          (set-persp-parameter '+workspace-project root)
          (unwind-protect
              (progn
                (when project
                  (projectile-add-known-project root))
                ;; Name a default-named workspace after the project, as
                ;; `SPC p p' does when it reuses one, so that `SPC p p' finds
                ;; it later. Names you chose (`SPC TAB N') stay.
                (let ((name (+workspace-current-name))
                      (new (if project
                               (doom-project-name root)
                             (file-name-nondirectory (directory-file-name root)))))
                  (when (and (or (equal name +workspaces-main)
                                 (string-match-p "\\`#[0-9]+\\'" name))
                             (not (+workspace-exists-p new)))
                    (+workspace-rename name new))))
            ;; After the rename, which renames the scratch buffer too. The
            ;; command is over, so nothing can undo this.
            (+workspace-project-sync-scratch))
          (message "Workspace project: %s" (abbreviate-file-name root))))))

  (defun +workspace-project--claim-h ()
    ;; Once the whole command is over, not after each key in the prompt.
    (when (and +workspace-project--picked (zerop (minibuffer-depth)))
      (let ((picked +workspace-project--picked))
        (setq +workspace-project--picked nil)
        ;; An error would get this function dropped from the hook.
        (condition-case err
            (+workspace-project--claim picked)
          (error (message "Workspace project: %s" (error-message-string err)))))))

  (add-hook 'post-command-hook #'+workspace-project--claim-h))
