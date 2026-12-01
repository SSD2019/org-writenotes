;;; org-writenotes-ocr.el --- Org-WriteNotes: Idle-time handwriting recognition -*- lexical-binding: t; -*-

;;; Commentary:

;; Queues committed sketches and runs the local TrOCR helper while Emacs
;; is idle, writing recognised text into an OCR drawer.

;;; Code:

(require 'org-writenotes-core)
(require 'org-writenotes-parse)
(require 'org-writenotes-ws)

(defun org-writenotes--remove-associated-ocr-at-point (&optional bare-filename)
  "Remove any `:WRITENOTES_OCR:' drawer or following OCR heading near point.
If BARE-FILENAME is given, also clean up child headings matching OCR for that file."
  ;; 1. Remove any :WRITENOTES_OCR: drawer immediately following point
  (save-excursion
    (skip-chars-forward " \t\n")
    (beginning-of-line)
    (let ((drawer-re "^[ \t]*:WRITENOTES_OCR:[ \t]*\n\\(?:.*\n\\)*?[ \t]*:END:[ \t]*\n?"))
      (while (looking-at drawer-re)
        (replace-match "" t t))))
  ;; 2. Remove any directly following OCR heading (e.g. "** OCR", "** OCR: ...", or "** Handwriting OCR")
  (save-excursion
    (skip-chars-forward " \t\n")
    (beginning-of-line)
    (when (looking-at "^\\*+[ \t]+\\(?:TODO[ \t]+\\|DONE[ \t]+\\)?\\(?:\\[#[A-Z]\\][ \t]+\\)?\\(?:OCR\\b\\|Handwriting OCR\\).*$")
      (let* ((h-beg (point))
             (h-end (save-excursion (org-end-of-subtree t t) (point))))
        (delete-region h-beg h-end))))
  ;; 3. If BARE-FILENAME is provided, scan the current subtree for child headings specifically named after this sketch's OCR
  (when bare-filename
    (save-excursion
      (let ((sub-end (save-excursion (org-end-of-subtree t t) (point-marker)))
            (bare-no-ext (file-name-sans-extension (file-name-nondirectory bare-filename))))
        (unwind-protect
            (while (re-search-forward
                    (format "^\\*+[ \t]+.*\\(?:OCR.*%s\\|%s.*OCR\\).*$"
                            (regexp-quote bare-no-ext)
                            (regexp-quote bare-no-ext))
                    sub-end t)
              (let* ((h-beg (line-beginning-position))
                     (h-end (save-excursion (org-end-of-subtree t t) (point))))
                (delete-region h-beg h-end)))
          (set-marker sub-end nil))))))

(defun org-writenotes--update-ocr-drawer (node-id bare-filename ocr-text &optional create)
  "Rewrite the `:WRITENOTES_OCR:' drawer under BARE-FILENAME's link in NODE-ID.
Any existing drawer is removed and, when OCR-TEXT is non-blank, replaced by a
fresh one.  A drawer is created where none existed only when CREATE or
`org-writenotes-auto-sync-ocr-drawer' is non-nil."
  (when-let* ((loc (org-writenotes--locate-node node-id)))
    (org-writenotes--with-node loc
      (let* ((end (save-excursion (org-end-of-subtree t t) (point)))
             (link-re (format "\\[\\[\\(?:file:\\|attachment:\\)?[^]\n]*?%s\\(?:\\]\\[[^]\n]*\\)?\\]\\]"
                              (regexp-quote bare-filename))))
        (when (re-search-forward link-re end t)
          (let* ((had-drawer nil)
                 (trimmed-ocr (when (and ocr-text (stringp ocr-text))
                                (string-trim ocr-text)))
                 (has-text (and trimmed-ocr (not (string-empty-p trimmed-ocr))))
                 (may-create (or create org-writenotes-auto-sync-ocr-drawer)))
            ;; Check and clean up any existing duplicate drawer(s) following the link
            (save-excursion
              (skip-chars-forward " \t\n")
              (beginning-of-line)
              (let ((drawer-re "^[ \t]*:WRITENOTES_OCR:[ \t]*\n\\(?:.*\n\\)*?[ \t]*:END:[ \t]*\n?"))
                (while (looking-at drawer-re)
                  (setq had-drawer t)
                  (replace-match "" t t))))
            ;; Insert single clean drawer only if creation is allowed OR a drawer was already present
            (when (and has-text (or may-create had-drawer))
              (end-of-line)
              (insert (format "\n:WRITENOTES_OCR:\n%s\n:END:\n" trimmed-ocr)))
            (when (or had-drawer (and may-create has-text))
              (save-buffer))))))))

(defvar org-writenotes--ocr-pending (make-hash-table :test 'equal)
  "Sketches waiting for recognition.
Maps an absolute `.svgz' path to a plist (:node-id ID :file NAME :time T),
where :time is `float-time' of the sketch's most recent commit.")

(defvar org-writenotes--ocr-done (make-hash-table :test 'equal)
  "Maps an absolute `.svgz' path to the SHA-1 of the bytes last recognised.")

(defvar org-writenotes--ocr-process nil
  "The running OCR helper process, or nil.")

(defvar org-writenotes--ocr-timer nil
  "Timer polling `org-writenotes--ocr-pending' while sketches are queued.")

(defvar org-writenotes--ocr-flush nil
  "Non-nil while `org-writenotes-ocr-run-now' drains the queue ignoring idleness.")

(defun org-writenotes--ocr-available-p ()
  "Return non-nil when OCR is enabled and the helper can be launched."
  (and org-writenotes-ocr-enabled
       (stringp org-writenotes-ocr-python)
       (file-executable-p org-writenotes-ocr-python)
       (stringp org-writenotes-ocr-script)
       (file-readable-p org-writenotes-ocr-script)))

(defun org-writenotes--idle-seconds ()
  "Return how many seconds Emacs has been idle, or nil if it is not idle."
  (let ((idle (current-idle-time)))
    (and idle (float-time idle))))

(defun org-writenotes--ocr-quiet-p (since)
  "Return non-nil if Emacs and the sketch committed at SINCE have both been quiet.
Quiet means untouched for `org-writenotes-ocr-idle-seconds'."
  (let ((idle (org-writenotes--idle-seconds))
        (wait org-writenotes-ocr-idle-seconds))
    (and idle
         (>= idle wait)
         (>= (- (float-time) since) wait))))

(defun org-writenotes--ocr-ensure-timer ()
  "Start the queue-polling timer unless it is already running."
  (unless (timerp org-writenotes--ocr-timer)
    (let ((interval (max 1 (min 30 org-writenotes-ocr-idle-seconds))))
      (setq org-writenotes--ocr-timer
            (run-with-timer interval interval #'org-writenotes--ocr-tick)))))

(defun org-writenotes--ocr-cancel-timer ()
  "Stop the queue-polling timer."
  (when (timerp org-writenotes--ocr-timer)
    (cancel-timer org-writenotes--ocr-timer)
    (setq org-writenotes--ocr-timer nil)))

(defun org-writenotes--ocr-enqueue (path node-id file)
  "Queue the sketch at PATH for recognition, restarting its quiet period.
NODE-ID and FILE identify the link whose drawer receives the result."
  (when (org-writenotes--ocr-available-p)
    ;; Resolve now: the active node may differ by the time the job runs.
    (let ((id (if (and node-id (string-match-p "\\`file:.*::\\(id:\\|line:\\)" node-id))
                  node-id
                org-writenotes--active-node-id)))
      (when id
        (puthash path (list :node-id id :file file :time (float-time))
                 org-writenotes--ocr-pending)
        (org-writenotes--ocr-ensure-timer)))))

(defun org-writenotes--ocr-next-due ()
  "Return a (PATH . ENTRY) pair from the queue that may run now, or nil."
  (catch 'due
    (maphash (lambda (path entry)
               (when (or org-writenotes--ocr-flush
                         (org-writenotes--ocr-quiet-p (plist-get entry :time)))
                 (throw 'due (cons path entry))))
             org-writenotes--ocr-pending)
    nil))

(defun org-writenotes--ocr-read-bytes (path)
  "Return the raw (unibyte) contents of the file at PATH."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path)
    (buffer-string)))

(defun org-writenotes--ocr-parse-output (stdout)
  "Return the recognised text from the helper's JSON STDOUT, or nil if unparsable."
  (condition-case nil
      (let* ((line (car (last (split-string stdout "\n" t))))
             (obj (json-parse-string line :object-type 'alist :array-type 'list)))
        (string-join (alist-get 'lines obj) "\n"))
    (error nil)))

(defun org-writenotes--ocr-finish-process (proc out err callback)
  "Collect the result of the exited helper PROC and pass it to CALLBACK.
OUT and ERR are its stdout and stderr buffers.  CALLBACK gets the recognised
text, or nil if the helper failed."
  (let ((ok (and (eq (process-status proc) 'exit)
                 (zerop (process-exit-status proc))))
        (stdout (and (buffer-live-p out) (with-current-buffer out (buffer-string))))
        (stderr (and (buffer-live-p err) (with-current-buffer err (buffer-string)))))
    (dolist (buf (list out err))
      (when (buffer-live-p buf) (kill-buffer buf)))
    (setq org-writenotes--ocr-process nil)
    (unless ok
      (message "org-writenotes: OCR helper failed: %s"
               (string-trim (substring (or stderr "") (max 0 (- (length stderr) 300))))))
    (funcall callback (and ok (org-writenotes--ocr-parse-output (or stdout ""))))))

(defun org-writenotes--ocr-run-helper (bytes callback)
  "Run the OCR helper on the `.svgz' BYTES without blocking Emacs.
When it exits, CALLBACK is called with the recognised text (possibly empty),
or nil if the helper failed."
  (let* ((out (generate-new-buffer " *org-writenotes-ocr*"))
         (err (generate-new-buffer " *org-writenotes-ocr-err*"))
         (command (append (list org-writenotes-ocr-python org-writenotes-ocr-script
                                "--device" org-writenotes-ocr-device)
                          (when org-writenotes-ocr-model
                            (list "--model" org-writenotes-ocr-model))))
         (proc (make-process
                :name "org-writenotes-ocr" :buffer out :stderr err
                :command command :connection-type 'pipe :noquery t
                :coding '(utf-8 . binary)
                :sentinel (lambda (p _event)
                            (when (memq (process-status p) '(exit signal))
                              (org-writenotes--ocr-finish-process p out err callback))))))
    (process-put proc 'ocr-buffers (list out err))
    (setq org-writenotes--ocr-process proc)
    (process-send-string proc bytes)
    (process-send-eof proc)))

(defun org-writenotes--ocr-complete (path entry hash text)
  "Record the TEXT recognised for PATH (ENTRY, content HASH) and run the next job."
  (unwind-protect
      (when text
        (puthash path hash org-writenotes--ocr-done)
        ;; A newer commit is already queued; its own run will supersede this text.
        (unless (gethash path org-writenotes--ocr-pending)
          (let ((nid (plist-get entry :node-id)))
            (org-writenotes--update-ocr-drawer
             nid (plist-get entry :file) text t)
            (org-writenotes--notify-node-peers nid))))
    (run-at-time 0 nil #'org-writenotes--ocr-tick)))

(defun org-writenotes--ocr-start (path entry)
  "Begin recognising the sketch at PATH, taking it off the queue.
ENTRY is its queue plist.  Sketches whose bytes were already recognised, or
that no longer exist, are dropped without starting the helper."
  (remhash path org-writenotes--ocr-pending)
  (when (file-exists-p path)
    (let* ((bytes (org-writenotes--ocr-read-bytes path))
           (hash (secure-hash 'sha1 bytes)))
      (unless (equal hash (gethash path org-writenotes--ocr-done))
        (condition-case err
            (org-writenotes--ocr-run-helper
             bytes (lambda (text) (org-writenotes--ocr-complete path entry hash text)))
          (error (message "org-writenotes: cannot start OCR helper: %s"
                          (error-message-string err))))))))

(defun org-writenotes--ocr-tick ()
  "Start the next queued sketch that is due, if no recognition is running.
If OCR was switched off or the helper removed, drop the queue instead."
  (unless (org-writenotes--ocr-available-p)
    (clrhash org-writenotes--ocr-pending))
  (let (due)
    (while (and (not (process-live-p org-writenotes--ocr-process))
                (setq due (org-writenotes--ocr-next-due)))
      (org-writenotes--ocr-start (car due) (cdr due))))
  (when (zerop (hash-table-count org-writenotes--ocr-pending))
    (unless (process-live-p org-writenotes--ocr-process)
      (setq org-writenotes--ocr-flush nil))
    (org-writenotes--ocr-cancel-timer)))

;;;###autoload
(defun org-writenotes-ocr-run-now ()
  "Recognise all queued sketches now, without waiting for Emacs to go idle."
  (interactive)
  (let ((count (hash-table-count org-writenotes--ocr-pending)))
    (cond
     ((not org-writenotes-ocr-enabled)
      (user-error "OCR is off; enable it with (setq org-writenotes-ocr-enabled t)"))
     ((not (file-executable-p org-writenotes-ocr-python))
      (user-error "OCR Python not found: %s (see `org-writenotes-ocr-python')"
                  org-writenotes-ocr-python))
     ((not (file-readable-p org-writenotes-ocr-script))
      (user-error "OCR script not found: %s (see `org-writenotes-ocr-script')"
                  org-writenotes-ocr-script))
     ((zerop count)
      (message "org-writenotes: no sketches waiting for OCR"))
     (t
      (setq org-writenotes--ocr-flush t)
      (org-writenotes--ocr-ensure-timer)
      (org-writenotes--ocr-tick)
      (message "org-writenotes: recognising %d sketch(es)..." count)))))

(defun org-writenotes--ocr-shutdown ()
  "Cancel the OCR timer, drop the queue and kill any running helper."
  (org-writenotes--ocr-cancel-timer)
  (clrhash org-writenotes--ocr-pending)
  (setq org-writenotes--ocr-flush nil)
  (when (process-live-p org-writenotes--ocr-process)
    (set-process-sentinel org-writenotes--ocr-process #'ignore)
    (delete-process org-writenotes--ocr-process)
    (dolist (buf (process-get org-writenotes--ocr-process 'ocr-buffers))
      (when (buffer-live-p buf) (kill-buffer buf))))
  (setq org-writenotes--ocr-process nil))

(provide 'org-writenotes-ocr)
;;; org-writenotes-ocr.el ends here
