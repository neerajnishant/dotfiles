;;; lisp/agent-shell/notify.el -*- lexical-binding: t; -*-

;; A desktop notification when an agent-shell session has been waiting on you
;; for `agent-shell-idle-timeout' seconds (30 by default): it finished a turn,
;; it wants permission, or it asked a question. Nothing is sent while the
;; shell is on screen in a focused frame. Clicking the notification shows the
;; shell; answering the agent, or killing the shell, takes it down.
;;
;; Uses Emacs' own D-Bus client (notifications.el), so notify-send isn't needed.

(require 'map)
(require 'subr-x)

(defvar-local +agent-shell-notify--id nil
  "Id of this shell's notification on screen, if any.")

(defvar-local +agent-shell-notify--tokens nil
  "This shell's event subscriptions.")

(defun +agent-shell-notify--available-p ()
  "Return non-nil if desktop notifications can be sent."
  (and (featurep 'dbusbind) (require 'notifications nil t)))

(defun +agent-shell-notify--watching-p (buffer)
  "Return non-nil if BUFFER is on screen in a frame that has focus.
A frame whose focus Emacs can't tell (`unknown') counts as focused."
  (when-let* ((window (get-buffer-window buffer 'visible)))
    (frame-focus-state (window-frame window))))

(defun +agent-shell-notify--body (data)
  "Return what to say for an `idle' event's DATA, or nil to stay quiet."
  (pcase (map-elt data :idle-event)
    ('turn-complete
     (pcase (map-elt data :stop-reason)
       ("cancelled" nil)                ; you stopped it yourself
       ((or "end_turn" 'nil) "Finished")
       (reason (format "Stopped: %s" reason))))
    ('permission-request
     (string-join (delq nil (list "Waiting for permission"
                                  (map-nested-elt data '(:tool-call :title))))
                  ": "))
    ('elicitation-request
     (string-join (delq nil (list "Has a question" (map-elt data :message)))
                  ": "))))

(defun +agent-shell-notify--show (buffer)
  "Bring Emacs forward and show BUFFER."
  (when (buffer-live-p buffer)
    (select-frame-set-input-focus (selected-frame))
    (pop-to-buffer buffer)))

(defun +agent-shell-notify--send (buffer body)
  "Notify about BUFFER with BODY, replacing BUFFER's previous notification."
  (when (+agent-shell-notify--available-p)
    (with-current-buffer buffer
      (setq +agent-shell-notify--id
            (condition-case nil
                (notifications-notify
                 :title (buffer-name buffer)
                 :body body
                 :app-name "Emacs"
                 :replaces-id +agent-shell-notify--id
                 :actions '("default" "Show")
                 :on-action (lambda (_id _key) (+agent-shell-notify--show buffer)))
              ;; No notification daemon, or no session bus.
              (dbus-error nil))))))

(defun +agent-shell-notify--close (buffer)
  "Take down BUFFER's notification, if it has one on screen."
  (with-current-buffer buffer
    (when +agent-shell-notify--id
      (ignore-errors (notifications-close-notification +agent-shell-notify--id))
      (setq +agent-shell-notify--id nil))))

(defun +agent-shell-notify--on-event (buffer event)
  "Handle agent-shell EVENT from BUFFER."
  (pcase (map-elt event :event)
    ('idle
     (when-let* ((body (+agent-shell-notify--body (map-elt event :data))))
       (unless (+agent-shell-notify--watching-p buffer)
         (+agent-shell-notify--send buffer body))))
    ;; You answered the agent, or the shell is going away.
    ((or 'input-submitted 'permission-response 'elicitation-response 'clean-up)
     (+agent-shell-notify--close buffer))))

(defun +agent-shell-notify--subscribe (&optional buffer)
  "Watch BUFFER, the current buffer by default, for times it waits on you."
  (let ((buffer (or buffer (current-buffer))))
    (with-current-buffer buffer
      (unless +agent-shell-notify--tokens
        (setq +agent-shell-notify--tokens
              (mapcar (lambda (event)
                        (agent-shell-subscribe-to
                         :shell-buffer buffer :event event
                         :on-event (lambda (e) (+agent-shell-notify--on-event buffer e))))
                      '(idle input-submitted permission-response
                        elicitation-response clean-up)))))))

;;; Setup

(after! agent-shell
  (add-hook 'agent-shell-mode-hook #'+agent-shell-notify--subscribe)
  ;; Shells already open when this loads.
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'agent-shell-mode)
        (+agent-shell-notify--subscribe buffer)))))
