;;; lisp/ui.el -*- lexical-binding: t; -*-
;;
;; Themes and modeline.

;; (setq
;;  doom-font (font-spec :family "Fira Code" :size 13 :weight 'semi-light)
;;  doom-variable-pitch-font (font-spec :family "Fira Code" :size 13 :weight 'semi-light)
;;  )

(defvar +ui-themes nil
  "Themes for the system's dark and light mode, as (DARK . LIGHT).")

(setq +ui-themes '(doom-feather-dark . doom-feather-light)
      ;; Doom picks from the pair at startup, then overwrites `doom-theme' with
      ;; the enabled theme, so `+ui-themes' keeps the pair for later switches.
      doom-theme +ui-themes
      custom-safe-themes t)

(defvar +ui--appearance nil
  "The system appearance last reported, `dark' or `light'.")

(defun +ui--set-appearance (appearance)
  "Switch to the theme for APPEARANCE if the system changed appearance.
A theme picked with `load-theme' stays until the next change."
  (unless (eq appearance +ui--appearance)
    (setq +ui--appearance appearance)
    (let ((theme (if (eq appearance 'dark) (car +ui-themes) (cdr +ui-themes))))
      (unless (custom-theme-enabled-p theme)
        (mapc #'disable-theme custom-enabled-themes)
        (if (custom-theme-p theme)
            (enable-theme theme)
          (load-theme theme t))))))

;;; macOS

(defvar +ui--appearance-process nil)

(defconst +ui--appearance-watcher
  "ObjC.import('Foundation');
const se = Application('System Events');
const report = () => console.log(se.appearancePreferences.darkMode());
$.NSDistributedNotificationCenter.defaultCenter.addObserverForNameObjectQueueUsingBlock(
  'AppleInterfaceThemeChangedNotification', $(), $.NSOperationQueue.mainQueue, report);
report();
$.NSRunLoop.currentRunLoop.run;"
  "JXA script that prints whether macOS is in dark mode, then again on each change.")

(defun +ui--watch-macos-appearance ()
  "Start an osascript that reports every macOS appearance change."
  (when-let* ((old +ui--appearance-process))
    (setq +ui--appearance-process nil)
    (delete-process old))
  (let ((pending ""))
    (setq +ui--appearance-process
          (make-process
           :name "macos-appearance"
           :command (list "osascript" "-l" "JavaScript" "-e" +ui--appearance-watcher)
           :connection-type 'pipe
           :noquery t
           :filter (lambda (_ chunk)
                     (setq pending (concat pending chunk))
                     (while (string-match "\\(.*\\)\n" pending)
                       (let ((line (match-string 1 pending)))
                         (setq pending (substring pending (match-end 0)))
                         (pcase line
                           ("true" (+ui--set-appearance 'dark))
                           ("false" (+ui--set-appearance 'light))))))
           :sentinel (lambda (proc _)
                       (when (and (eq proc +ui--appearance-process)
                                  (memq (process-status proc) '(exit signal)))
                         (run-with-timer 5 nil #'+ui--watch-macos-appearance)))))))

;;; Linux

(defvar +ui--appearance-dbus-signal nil)

(defun +ui--portal-dark-p ()
  "Return non-nil if the freedesktop settings portal reports dark mode.
Return nil without D-Bus support, a session bus or a portal (SSH, a TTY, a
window manager without xdg-desktop-portal)."
  (and (featurep 'dbusbind)
       (require 'dbus nil t)
       (condition-case nil
           (eql 1 (car (flatten-tree
                        (dbus-call-method
                         :session "org.freedesktop.portal.Desktop"
                         "/org/freedesktop/portal/desktop"
                         "org.freedesktop.portal.Settings" "Read"
                         :timeout 1000
                         "org.freedesktop.appearance" "color-scheme"))))
         (dbus-error nil))))

(defun +ui--portal-setting-changed-h (namespace key value)
  "Match the theme to the portal's color-scheme, where 1 means dark."
  (when (and (equal namespace "org.freedesktop.appearance")
             (equal key "color-scheme"))
    (+ui--set-appearance (if (eql (car (flatten-tree value)) 1) 'dark 'light))))

(defun +ui--watch-linux-appearance ()
  "Subscribe to color-scheme changes from the freedesktop settings portal."
  (when +ui--appearance-dbus-signal
    (dbus-unregister-object +ui--appearance-dbus-signal))
  (setq +ui--appearance-dbus-signal
        (condition-case nil
            ;; A nil service matches any sender, so the subscription survives
            ;; the portal restarting under a new unique bus name.
            (dbus-register-signal
             :session nil "/org/freedesktop/portal/desktop"
             "org.freedesktop.portal.Settings" "SettingChanged"
             #'+ui--portal-setting-changed-h)
          (dbus-error nil))))

;; Emacs only reports appearance changes itself on GTK and Windows builds (and
;; only from Emacs 31), so subscribe to the OS directly.
(cond ((featurep :system 'macos)
       ;; Doom picks the startup theme from the pair.
       (+ui--watch-macos-appearance))
      ((featurep :system 'linux)
       ;; Pick from the pair here: Doom's own portal lookup doesn't catch D-Bus
       ;; errors, so without a portal no theme would load at startup.
       (setq doom-theme (if (+ui--portal-dark-p) (car +ui-themes) (cdr +ui-themes)))
       (when (and (featurep 'dbusbind) (require 'dbus nil t))
         (+ui--watch-linux-appearance))))

(after! persp-mode
  (setq doom-modeline-persp-name t)    ; Displays current workspace name
  (setq doom-modeline-display-icon t)  ; Displays workspace icon if supported
  )
