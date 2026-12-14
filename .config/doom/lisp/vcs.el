;;; lisp/vcs.el -*- lexical-binding: t; -*-
;;
;; Git, project management and diff indicators.

(after! diff-hl
  (setq diff-hl-update-async nil
        diff-hl-flydiff-delay 1.0))

(setq
 ;; Project manager configurations
 projectile-indexing-method 'alien
 projectile-auto-discard-cache t

 ;; Git configurations
 magit-git-executable "git"
 magit-disabled-section-inserters '(magit-insert-tags-header)
 auto-revert-check-vc-info nil
 magit-log-section-commit-count 20
 magit-refresh-status-buffer nil
 magit-submodule-list-arguments nil
 )

;; Fall back to the VCS root when projectile finds no project. Doom drops
;; project.el's own `project-try-vc' from this hook.
(add-hook 'project-find-functions #'project-try-vc t)
;; Doom's magit module adds these when magit loads; skip the stale-buffer
;; marking on every refresh and frame switch.
(after! magit
  (remove-hook 'magit-post-refresh-hook #'+magit-mark-stale-buffers-h)
  (remove-hook 'doom-switch-frame-hook #'+magit-mark-stale-buffers-h))


;;
;;; Dotfiles

;; ~/.git points at ~/.dotfiles, a bare repository, so plain git in the home
;; directory refuses to work ("must be run in a work tree"). That stays: no
;; stray git command (git clean, say) can then act on the home directory. The
;; shell has the `config' alias for the dotfiles; Magit has `SPC g d'.
;;
;; Only the Magit buffers `SPC g d' opens work on the dotfiles, with those
;; opened from them (diffs, logs, the commit message). Elsewhere in the home
;; directory, `SPC g g' says to use `SPC g d', so you can't land in the
;; dotfiles by mistake. Only Magit's own git gets told where they are: a
;; terminal or agent started from a dotfiles buffer still can't reach them.

(defvar +vcs-dotfiles-git-dir "~/.dotfiles/"
  "The bare repository that holds the dotfiles.")

(defvar +vcs-dotfiles-work-tree "~/"
  "The dotfiles' work tree. Its .git file points at `+vcs-dotfiles-git-dir'.")

(defun +vcs-dotfiles-p (&optional dir)
  "Non-nil if DIR's nearest .git is the dotfiles' .git file."
  (let ((dir (or dir default-directory)))
    (and (not (file-remote-p dir))
         (file-regular-p (expand-file-name ".git" +vcs-dotfiles-work-tree))
         (file-directory-p +vcs-dotfiles-git-dir)
         (when-let* ((top (locate-dominating-file dir ".git")))
           (file-equal-p top +vcs-dotfiles-work-tree)))))

(defvar-local +vcs-dotfiles-buffer nil
  "Non-nil in a Magit buffer that works on the dotfiles.")
;; Magit turns its mode on again each time it shows a buffer.
(put '+vcs-dotfiles-buffer 'permanent-local t)

(defvar +vcs--dotfiles-opening nil
  "Non-nil while `+vcs/magit-dotfiles' opens the dotfiles.")

(defconst +vcs--dotfiles-marker "EMACS_MAGIT_DOTFILES"
  "Marks the `process-environment' of dotfiles Magit buffers.
Magit copies that variable into the temporary buffers it runs git in, so they
know. An entry without \"=\" only removes that variable from the environment of
programs Emacs starts, and none has it: unlike GIT_DIR, it changes nothing for
a terminal opened from the buffer.")

(defun +vcs--dotfiles-env ()
  (list (concat "GIT_DIR=" (expand-file-name +vcs-dotfiles-git-dir))
        (concat "GIT_WORK_TREE=" (expand-file-name +vcs-dotfiles-work-tree))))

(defun +vcs--dotfiles-work-tree-p (dir)
  (and dir
       (not (file-remote-p dir))
       (file-equal-p dir +vcs-dotfiles-work-tree)))

(defun +vcs--dotfiles-context-p ()
  "Non-nil if git, run by Magit from the current buffer, is for the dotfiles."
  (and (or +vcs--dotfiles-opening
           +vcs-dotfiles-buffer
           ;; A temporary buffer Magit runs git in, made from a dotfiles one.
           (member +vcs--dotfiles-marker process-environment)
           ;; Inside the repository: the commit message, the rebase todo list.
           (and (not (file-remote-p default-directory))
                (file-in-directory-p default-directory +vcs-dotfiles-git-dir)))
       ;; Not another repository, opened from a dotfiles buffer.
       (+vcs-dotfiles-p)))

(defun +vcs/magit-dotfiles ()
  "Show the dotfiles in Magit."
  (interactive)
  (unless (and (file-directory-p +vcs-dotfiles-git-dir)
               (file-regular-p (expand-file-name ".git" +vcs-dotfiles-work-tree)))
    (user-error "No dotfiles repository at %s" +vcs-dotfiles-git-dir))
  (require 'magit)
  (let ((+vcs--dotfiles-opening t))
    (magit-status-setup-buffer (expand-file-name +vcs-dotfiles-work-tree))))

(map! :leader :desc "Magit dotfiles" "g d" #'+vcs/magit-dotfiles)

(after! magit
  (advice-add 'magit-process-environment :filter-return
              (defun +vcs--dotfiles-environment-a (env)
                "Point Magit's git at the dotfiles repository and work tree."
                (if (and (+vcs--dotfiles-context-p)
                         (not (member (car (+vcs--dotfiles-env)) env)))
                    (append (+vcs--dotfiles-env) env)
                  env)))

  ;; Every Magit buffer is made here: the status buffer, and the diff, log,
  ;; process... buffers opened from it. Those of the dotfiles inherit.
  (advice-add 'magit-generate-new-buffer :filter-return
              (defun +vcs--dotfiles-inherit-a (buffer)
                "Mark a Magit buffer opened from a dotfiles one as one too."
                (when (and (+vcs--dotfiles-context-p)
                           (+vcs--dotfiles-work-tree-p
                            (buffer-local-value 'default-directory buffer)))
                  (with-current-buffer buffer
                    (setq +vcs-dotfiles-buffer t)))
                buffer))

  (add-hook 'magit-mode-hook
            (defun +vcs--dotfiles-setup-h ()
              ;; A status buffer from before (or from the old setup) that
              ;; `SPC g d' shows again.
              (when (and +vcs--dotfiles-opening
                         (+vcs--dotfiles-work-tree-p default-directory))
                (setq +vcs-dotfiles-buffer t))
              (when (and +vcs-dotfiles-buffer
                         (not (member +vcs--dotfiles-marker process-environment)))
                (setq-local process-environment
                            (cons +vcs--dotfiles-marker process-environment)))))

  ;; Without the dotfiles' environment, Magit would show the bare repository,
  ;; where most commands fail ("must be run in a work tree").
  (advice-add 'magit-status-setup-buffer :before
              (defun +vcs--dotfiles-hint-a (&optional directory)
                (let ((default-directory (or directory default-directory)))
                  (when (and (+vcs-dotfiles-p)
                             (not (+vcs--dotfiles-context-p)))
                    (user-error "No repository here, only the dotfiles: SPC g d shows them")))))

  (add-hook 'magit-status-mode-hook
            (defun +vcs-dotfiles-hide-untracked-h ()
              "List no untracked files: that would be the whole home directory."
              ;; Not `magit-status-show-untracked-files': Magit ignores a
              ;; local nil.
              (when +vcs-dotfiles-buffer
                (setq-local magit-status-sections-hook
                            (remove #'magit-insert-untracked-files
                                    (default-value 'magit-status-sections-hook))))))

  ;; `git init' in the home directory would make the bare repository an
  ;; ordinary one, and plain git would then work everywhere in it.
  (advice-add 'magit-init :before
              (defun +vcs--dotfiles-no-init-a (directory &rest _)
                (when (and (+vcs--dotfiles-work-tree-p (expand-file-name directory))
                           (file-regular-p (expand-file-name ".git" directory)))
                  (user-error "%s holds the dotfiles: open them with SPC g d"
                              (abbreviate-file-name directory))))))

;; doom-modeline takes any .git file for a linked worktree, so it marks every
;; dotfile as one, and its worktree icon then fails on each redisplay ("Unable
;; to find icon with name 'nf-cod-worktree'").
(after! doom-modeline
  (when (fboundp 'doom-modeline--in-git-worktree-p)
    (advice-add 'doom-modeline--in-git-worktree-p :around
                (defun +vcs--dotfiles-not-worktree-a (fn)
                  "The dotfiles' .git file doesn't make a linked worktree."
                  (and (not (+vcs-dotfiles-p))
                       (funcall fn))))))
