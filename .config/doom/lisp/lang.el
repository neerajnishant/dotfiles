;;; lisp/lang.el -*- lexical-binding: t; -*-
;;
;; Language tooling: tree-sitter, eglot and smartparens.

;; Build missing grammars automatically the first time a language is opened,
;; instead of prompting.
(setq treesit-auto-install-grammar 'always)

(defun +tree-sitter/install-missing-grammars ()
  "Install grammars for every tree-sitter mode enabled in init.el."
  (interactive)
  (require 'treesit)
  (let (langs)
    ;; `set-tree-sitter!' records each mode's grammars in its `+tree-sitter'
    ;; symbol property.
    (mapatoms (lambda (sym)
                (dolist (lang (cdr (get sym '+tree-sitter)))
                  (unless (or (memq lang langs) (treesit-language-available-p lang))
                    (push lang langs)))))
    (if (null langs)
        (message "All tree-sitter grammars are installed")
      (dolist (lang langs)
        (treesit-install-language-grammar lang))
      (message "Installed grammars: %s" (mapconcat #'symbol-name langs ", ")))))

(use-package! treesitter-context
  ;; Enabled per buffer by the VSCode bridge from "editor.stickyScroll.enabled".
  :defer t
  :config
  (setq treesitter-context-idle-time 0.5))

(after! eglot
  (map!
   :leader
   :prefix "c"
   :desc "Eglot show call hierarchy" "h i" #'eglot-show-call-hierarchy
   )
  (setq eglot-autoshutdown t)
  (add-to-list 'eglot-ignored-server-capabilities :documentHighlightProvider)
  (add-to-list 'eglot-ignored-server-capabilities :semanticTokensProvider)
  (add-to-list 'eglot-ignored-server-capabilities :hoverProvider)
  )

;; Nix: eglot runs nil, which formats with nixfmt ("-" reads standard input).
;; eglot's own list maps nil to nix-mode only; with +tree-sitter, Nix buffers
;; are nix-ts-mode, which does not derive from it.
(after! eglot
  (add-to-list 'eglot-server-programs '((nix-mode nix-ts-mode) . ("nil")))
  (setq-default eglot-workspace-configuration
                (plist-put (copy-tree (default-value 'eglot-workspace-configuration))
                           :nil '(:formatting (:command ["nixfmt" "-"])))))

;; Format Nix buffers on save through eglot (so nil and its nixfmt), not
;; apheleia's own nixfmt. Only Nix: other languages keep their formatters.
;; The format module, and so this function, is there in ide mode only.
(add-hook! 'eglot-managed-mode-hook
  (defun +nix-format-with-eglot-h ()
    (when (and (derived-mode-p 'nix-mode 'nix-ts-mode)
               (fboundp '+format-with-lsp-toggle-h))
      (+format-with-lsp-toggle-h))))

(after! smartparens
  (setq sp-highlight-pair-overlay nil)
  )
