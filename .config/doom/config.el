;;; $DOOMDIR/config.el -*- lexical-binding: t; -*-

;; Some functionality uses this to identify you, e.g. GPG configuration, email
;; clients, file templates and snippets. It is optional.
;; (setq user-full-name "John Doe"
;;       user-mail-address "john@doe.com")

;; Doom runs on Emacs 29, but this config needs 30: on 29, `derived-mode-p'
;; never matches the mode lists that lisp/vscode-bridge.el and
;; lisp/tab-buffers.el pass it, so both quietly stop working. Distro packages
;; are often older (Ubuntu 24.04 ships 29.3).
(when (< emacs-major-version 30)
  (display-warning 'doom-config
                   (format "Emacs %s is too old for this config; it needs 30 or newer"
                           emacs-version)))

;; Each file under lisp/ holds one concern. Comment out a line to disable it.
;; `+mode' (see init.el) decides which ones load.
(load! "lisp/defaults")
(load! "lisp/vscode-bridge")
(when (+mode>= 'default)
  (load! "lisp/ui")
  (load! "lisp/workspace-project")
  (load! "lisp/tab-buffers")
  (load! "lisp/lang")
  (load! "lisp/vcs"))
(when (+mode>= 'ide)
  (load! "lisp/agent-shell"))
