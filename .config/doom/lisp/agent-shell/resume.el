;;; lisp/agent-shell/resume.el -*- lexical-binding: t; -*-

;; When Claude's usage limit stops a turn in an agent-shell session, this
;; submits a "continue" to that shell shortly after the limit resets, and
;; warns once when usage nears the limit. Emacs keeps the timers, so the wait
;; costs no usage. Claude Code's own autoContinueAtUsageLimit works only in an
;; interactive `claude', not through claude-agent-acp.
;;
;; M-x +agent-shell-resume-list shows the pending resumes,
;; M-x +agent-shell-resume-cancel cancels this shell's (C-u: every shell's),
;; M-x +agent-shell-resume-now resumes this shell at once.

(require 'cl-lib)
(require 'map)
(require 'subr-x)

(defvar +agent-shell-resume-warn-at 0.95
  "Usage, as a fraction of the limit, at which to warn, once per window.")

(defvar +agent-shell-resume-delay 90
  "Seconds after the reset before a shell is resumed.")

(defvar +agent-shell-resume-fallback-delay 1800
  "Seconds to wait when the reset time cannot be read.
The resumed turn shows whether the limit is still on: a refused turn
costs nothing, and waits again.")

(defvar +agent-shell-resume-max-attempts 4
  "Resumes in a row that may hit the limit again before giving up.")

(defvar +agent-shell-resume-max-wait (* 8 24 3600)
  "Seconds beyond which a reset is too far out to wait for.")

(defvar +agent-shell-resume-prompt
  "Your usage limit has reset. Continue the task you were working on when the limit was reached; do not repeat work that is already done."
  "What a resumed shell is sent.")

(defconst +agent-shell-resume--limit-re "You've \\(?:hit\\|reached\\) your"
  "The start of Claude's usage-limit messages that lift at a reset time.
Credit, seat and spend limits read differently, and waiting does not lift
them.")

(defvar-local +agent-shell-resume--limit nil
  "The latest `_claude/rateLimit' the agent reported, an alist.")

(defvar-local +agent-shell-resume--timer nil)

(defvar-local +agent-shell-resume--attempts 0
  "Resumes sent since the last turn that ended well.")

(defvar-local +agent-shell-resume--sending nil
  "Non-nil while this module submits the resume prompt.")

(defvar-local +agent-shell-resume--tokens nil
  "This shell's event subscriptions.")

(defvar +agent-shell-resume--pending nil
  "Shells waiting to resume: an alist of buffer and Lisp timestamp.")

(defvar +agent-shell-resume--warned nil
  "The resetsAt of the window already warned about.
The limit belongs to the account, so one warning covers every shell.")

;;; Reading the limit

(defun +agent-shell-resume--limit-message-p (text)
  "Non-nil when TEXT is a usage limit that lifts at a reset time."
  (and (stringp text) (string-match-p +agent-shell-resume--limit-re text)))

(defun +agent-shell-resume--utilization (limit)
  "LIMIT's utilization, a fraction of the limit, or nil."
  (let ((u (map-elt limit 'utilization)))
    (and (numberp u) u)))

(defconst +agent-shell-resume--months
  '("jan" "feb" "mar" "apr" "may" "jun" "jul" "aug" "sep" "oct" "nov" "dec"))

(defun +agent-shell-resume--parse-reset (text &optional now)
  "The time TEXT says the limit resets, as a Lisp timestamp, or nil.
Reads \"resets 3:30pm (Asia/Kolkata)\", \"resets Dec 9, 3pm\" and
\"resets in 2h\": a time of day without a date is its next occurrence
after NOW, in the zone named, or local time."
  (let ((case-fold-search t)
        (now (or now (current-time))))
    (when (and (stringp text) (string-match "resets\\s-+\\(.*\\)" text))
      (let* ((rest (match-string 1 text))
             (zone (when (string-match "(\\([A-Za-z_]+\\(?:/[A-Za-z0-9_+-]+\\)+\\|UTC\\))" rest)
                     (match-string 1 rest))))
        (cond
         ((string-match "\\`in\\s-+\\([0-9]+\\)\\s-*\\(h\\|hr\\|hours?\\|m\\|min\\|minutes?\\)\\b" rest)
          (let ((n (string-to-number (match-string 1 rest)))
                (hours (string-prefix-p "h" (downcase (match-string 2 rest)))))
            (time-add now (* n (if hours 3600 60)))))
         ((string-match "\\b\\([0-9]\\{1,2\\}\\)\\(?::\\([0-9]\\{2\\}\\)\\)?\\s-*\\([ap]\\)\\.?m\\b" rest)
          (let* ((hour (+ (mod (string-to-number (match-string 1 rest)) 12)
                          (if (equal (downcase (match-string 3 rest)) "p") 12 0)))
                 (minute (if (match-string 2 rest) (string-to-number (match-string 2 rest)) 0))
                 (month (when (string-match (concat "\\b\\(" (string-join +agent-shell-resume--months "\\|")
                                                    "\\)[a-z]*\\.?\\s-+\\([0-9]\\{1,2\\}\\)\\b")
                                            rest)
                          (cons (1+ (cl-position (downcase (match-string 1 rest))
                                                 +agent-shell-resume--months :test #'equal))
                                (string-to-number (match-string 2 rest)))))
                 (d (decode-time now zone)))
            (setf (decoded-time-second d) 0
                  (decoded-time-minute d) minute
                  (decoded-time-hour d) hour)
            (when month
              (setf (decoded-time-month d) (car month)
                    (decoded-time-day d) (cdr month)))
            (let ((at (encode-time d)))
              (cond
               ((not (time-less-p at now)) at)
               ;; A time of day already past today means tomorrow.
               ((not month)
                (setf (decoded-time-day d) (1+ (decoded-time-day d)))
                (encode-time d))
               ;; A date well past means next year's.
               ((time-less-p at (time-subtract now 86400))
                (setf (decoded-time-year d) (1+ (decoded-time-year d)))
                (encode-time d))
               (t at))))))))))

(defun +agent-shell-resume--reset-time (text limit &optional now)
  "When the limit in TEXT lifts, as a Lisp timestamp, or nil.
The reset LIMIT reports, when it reports the limit refused, comes first;
else the time TEXT names."
  (let ((now (or now (current-time)))
        (at (map-elt limit 'resetsAt)))
    (or (and (numberp at)
             (equal (map-elt limit 'status) "rejected")
             (time-less-p now (seconds-to-time at))
             (seconds-to-time at))
        (+agent-shell-resume--parse-reset text now))))

;;; Telling the person

(defun +agent-shell-resume--notify (text)
  "Show TEXT in the echo area, and as a desktop notification."
  (message "%s" text)
  ;; Emacs' own D-Bus client, so notify-send isn't needed.
  (when (and (featurep 'dbusbind) (require 'notifications nil t))
    (condition-case nil
        (notifications-notify :title "Agent shell" :body text :app-name "Emacs")
      ;; No notification daemon, or no session bus.
      (dbus-error nil))))

(defun +agent-shell-resume--mode-line-text ()
  "\" ↻15:32\" for the earliest pending resume, or nil."
  (when-let* ((times (mapcar #'cdr +agent-shell-resume--pending)))
    (format " ↻%s" (format-time-string "%H:%M" (car (sort times #'time-less-p))))))

(defvar +agent-shell-resume--mode-line '(:eval (+agent-shell-resume--mode-line-text)))
(put '+agent-shell-resume--mode-line 'risky-local-variable t)

;;; Waiting and resuming

(defun +agent-shell-resume--cancel-timer ()
  "Drop this shell's pending resume."
  (when (timerp +agent-shell-resume--timer)
    (cancel-timer +agent-shell-resume--timer))
  (setq +agent-shell-resume--timer nil
        +agent-shell-resume--pending (assq-delete-all (current-buffer) +agent-shell-resume--pending))
  (force-mode-line-update t))

(defun +agent-shell-resume--schedule (buffer at why)
  "Resume BUFFER `+agent-shell-resume-delay' seconds after AT, saying WHY."
  (with-current-buffer buffer
    (+agent-shell-resume--cancel-timer)
    (let ((fire (time-add (if (time-less-p at nil) (current-time) at)
                          (+ +agent-shell-resume-delay (random 30)))))
      (setq +agent-shell-resume--timer (run-at-time fire nil #'+agent-shell-resume--fire buffer))
      (push (cons buffer fire) +agent-shell-resume--pending)
      (force-mode-line-update t)
      (+agent-shell-resume--notify
       (format "%s: %s; resuming at %s" (buffer-name buffer) why
               (format-time-string "%H:%M" fire))))))

(defun +agent-shell-resume--unsent-input-p ()
  "Non-nil when the shell's prompt holds text not yet submitted."
  (when-let* ((prompt (bound-and-true-p comint-last-prompt))
              (end (cdr prompt)))
    (not (string-blank-p (buffer-substring-no-properties end (point-max))))))

(defun +agent-shell-resume--fire (buffer)
  "Submit the resume prompt to BUFFER, unless it is busy or holds input."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (+agent-shell-resume--cancel-timer)
      (cond
       ((shell-maker-busy)
        nil)                            ; already going again
       ((+agent-shell-resume--unsent-input-p)
        (+agent-shell-resume--notify
         (format "%s: the usage limit has reset, but the prompt holds unsent text, so it was not resumed"
                 (buffer-name buffer))))
       (t
        (cl-incf +agent-shell-resume--attempts)
        (setq +agent-shell-resume--sending t)
        (condition-case err
            (agent-shell-insert :text +agent-shell-resume-prompt :submit t :no-focus t
                                :shell-buffer buffer)
          (error
           (setq +agent-shell-resume--sending nil)
           (+agent-shell-resume--notify
            (format "%s: could not resume: %s" (buffer-name buffer) (error-message-string err))))))))))

(defun +agent-shell-resume--on-limit (buffer message)
  "BUFFER's turn stopped on the usage limit MESSAGE: wait for the reset."
  (with-current-buffer buffer
    (let ((at (+agent-shell-resume--reset-time message +agent-shell-resume--limit)))
      (cond
       ((>= +agent-shell-resume--attempts +agent-shell-resume-max-attempts)
        (setq +agent-shell-resume--attempts 0)
        (+agent-shell-resume--notify
         (format "%s: still at the usage limit after %d resumes; not resuming again"
                 (buffer-name buffer) +agent-shell-resume-max-attempts)))
       ((null at)
        (+agent-shell-resume--schedule
         buffer (time-add nil +agent-shell-resume-fallback-delay)
         "usage limit, reset time not given"))
       ((time-less-p (time-add nil +agent-shell-resume-max-wait) at)
        (+agent-shell-resume--notify
         (format "%s: the usage limit resets %s, too far out to wait for"
                 (buffer-name buffer) (format-time-string "%F %H:%M" at))))
       (t
        (+agent-shell-resume--schedule buffer at "usage limit"))))))

(defun +agent-shell-resume--maybe-warn (limit)
  "Warn once per window when LIMIT nears its end."
  (let ((u (+agent-shell-resume--utilization limit))
        (reset (map-elt limit 'resetsAt)))
    (when (and (or (equal (map-elt limit 'status) "allowed_warning")
                   (and u (>= u +agent-shell-resume-warn-at)))
               (not (equal reset +agent-shell-resume--warned)))
      (setq +agent-shell-resume--warned reset)
      (+agent-shell-resume--notify
       (format "Claude usage is at %s of its %s limit%s"
               (if u (format "%d%%" (floor (* u 100))) "the warning level")
               (or (map-elt limit 'rateLimitType) "usage")
               (if (numberp reset)
                   (format-time-string ", which resets at %H:%M" (seconds-to-time reset))
                 ""))))))

(defun +agent-shell-resume--on-event (buffer event)
  "Handle an agent-shell EVENT of BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((data (map-elt event :data)))
        (pcase (map-elt event :event)
          ('usage-update
           (when-let* ((limit (map-nested-elt data '(:meta _claude/rateLimit))))
             (setq +agent-shell-resume--limit limit)
             (+agent-shell-resume--maybe-warn limit)))
          ('error
           (when (+agent-shell-resume--limit-message-p (map-elt data :message))
             (+agent-shell-resume--on-limit buffer (map-elt data :message))))
          ('input-submitted
           ;; Input the person sends takes over from a pending resume.
           (if +agent-shell-resume--sending
               (setq +agent-shell-resume--sending nil)
             (+agent-shell-resume--cancel-timer)
             (setq +agent-shell-resume--attempts 0)))
          ('turn-complete
           (when (equal (map-elt data :stop-reason) "end_turn")
             (setq +agent-shell-resume--attempts 0)))
          ('clean-up
           (+agent-shell-resume--cancel-timer)))))))

(defun +agent-shell-resume--subscribe (&optional buffer)
  "Watch BUFFER, the current buffer by default, for usage limits."
  (let ((buffer (or buffer (current-buffer))))
    (with-current-buffer buffer
      (unless +agent-shell-resume--tokens
        (setq +agent-shell-resume--tokens
              (mapcar (lambda (event)
                        (agent-shell-subscribe-to
                         :shell-buffer buffer :event event
                         :on-event (lambda (e) (+agent-shell-resume--on-event buffer e))))
                      '(usage-update error input-submitted turn-complete clean-up)))))))

;;; Commands

(defun +agent-shell-resume-list ()
  "Show the shells waiting to resume after the usage limit."
  (interactive)
  (message "%s"
           (if +agent-shell-resume--pending
               (mapconcat (lambda (p)
                            (format "%s at %s" (buffer-name (car p))
                                    (format-time-string "%H:%M" (cdr p))))
                          +agent-shell-resume--pending ", ")
             "No shell is waiting to resume")))

(defun +agent-shell-resume-cancel (&optional all)
  "Cancel this shell's pending resume, or with ALL (C-u), every shell's."
  (interactive "P")
  (dolist (p (if all
                 +agent-shell-resume--pending
               (list (assq (current-buffer) +agent-shell-resume--pending))))
    (when (and p (buffer-live-p (car p)))
      (with-current-buffer (car p)
        (+agent-shell-resume--cancel-timer)
        (setq +agent-shell-resume--attempts 0))))
  (+agent-shell-resume-list))

(defun +agent-shell-resume-now ()
  "Resume this shell now, without waiting for its timer."
  (interactive)
  (+agent-shell-resume--fire (current-buffer)))

;;; Setup

(after! agent-shell
  (add-hook 'agent-shell-mode-hook #'+agent-shell-resume--subscribe)
  ;; Shells already open when this loads.
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'agent-shell-mode)
        (+agent-shell-resume--subscribe buffer))))
  (add-to-list 'global-mode-string '+agent-shell-resume--mode-line t))
