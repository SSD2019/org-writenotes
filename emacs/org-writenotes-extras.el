;;; org-writenotes-extras.el --- Extended roadmap features for Org-WriteNotes -*- lexical-binding: t; -*-

;; Author: Org-WriteNotes Contributors
;; Version: 0.2.0
;; Package-Requires: ((emacs "28.1") (org "9.5") (org-writenotes "0.1.0"))
;; Keywords: outlines, hypermedia, tools
;; URL: https://github.com/styluslabs/Write

;;; Commentary:
;; Implements items from docs/roadmap-extended.md without touching the core
;; dispatch code, by advising core functions:
;;   A1 atomic writes, A2 sketch history + ink.history/ink.revert,
;;   A3 etag conflict copies, A4 protocol version/capabilities,
;;   A5 unchanged-commit dedupe, A6 auth rate limiting,
;;   C1 minor mode + transient menu, C4 link repair, C7 ox-html inlining.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'json)
(require 'org-writenotes)

;;; A4: Protocol versioning ---------------------------------------------------

(defconst org-writenotes-protocol-version 2
  "Wire protocol version spoken by this Emacs server.")

(defconst org-writenotes--capabilities
  ["ink.commit.etag" "ink.commit.dedupe" "ink.history" "ink.revert"
   "ink.resolveConflict" "auth.ratelimit" "ink.get" "ink.recognizeSvg"
   "ink.saveAudio" "node.insertParagraph" "node.insertChecklist"
   "mutation.dedupe" "checklist.itemText" "ink.commit.strictEtag"
   "ink.commit.conflictFile"]
  "Capabilities advertised to clients in `session.hello'.")

(defcustom org-writenotes-max-auth-failures 5
  "Failed `session.hello' token attempts allowed before a client is dropped."
  :type 'integer :group 'org-writenotes)

(defcustom org-writenotes-sketch-history-min-interval 30
  "Minimum seconds between history snapshots of the same sketch."
  :type 'integer :group 'org-writenotes)

(defcustom org-writenotes-sketch-history-depth 20
  "Number of historical snapshots kept per sketch in `.history/'.  0 disables."
  :type 'integer :group 'org-writenotes)

;;; A1: Atomic writes ---------------------------------------------------------

(defun org-writenotes--write-raw-bytes-atomic (filepath raw-bytes)
  "Atomically write unibyte RAW-BYTES to FILEPATH (temp file + rename)."
  (remhash (expand-file-name filepath) org-writenotes--svgz-cache)
  (let ((file-name-handler-alist nil)
        (coding-system-for-write 'no-conversion)
        (write-region-inhibit-fsync nil)
        (tmp (make-temp-name (concat filepath ".tmp-"))))
    (make-directory (file-name-directory filepath) t)
    (unwind-protect
        (progn
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert (if (multibyte-string-p raw-bytes)
                        (encode-coding-string raw-bytes 'utf-8)
                      raw-bytes))
            (write-region (point-min) (point-max) tmp nil 'silent))
          (rename-file tmp filepath t))
      (when (file-exists-p tmp) (ignore-errors (delete-file tmp))))))

(advice-add 'org-writenotes--write-raw-bytes :override
            #'org-writenotes--write-raw-bytes-atomic)

;;; A2: Sketch version history ------------------------------------------------

(defun org-writenotes--history-dir (abs-path)
  "Return the history directory for sketch ABS-PATH."
  (expand-file-name ".history" (file-name-directory abs-path)))

(defun org-writenotes--list-snapshots (abs-path)
  "Return snapshot paths for ABS-PATH, newest first."
  (let ((dir (org-writenotes--history-dir abs-path)))
    (when (file-directory-p dir)
      (sort (directory-files
             dir t (concat "\\`" (regexp-quote (file-name-nondirectory abs-path))
                           "\\.[0-9T]+\\'"))
            #'string>))))

(defun org-writenotes--snapshot-sketch (abs-path &optional force)
  "Copy existing ABS-PATH into history and prune to the configured depth.
If FORCE is non-nil, create a snapshot regardless of interval."
  (when (and (> org-writenotes-sketch-history-depth 0)
             (file-exists-p abs-path)
             (let ((newest (car (org-writenotes--list-snapshots abs-path))))
               (or force (null newest)
                   (>= (float-time (time-since (file-attribute-modification-time
                                                (file-attributes newest))))
                       org-writenotes-sketch-history-min-interval))))
    (let* ((dir (org-writenotes--history-dir abs-path))
           (dest (expand-file-name
                  (format "%s.%s" (file-name-nondirectory abs-path)
                          (format-time-string "%Y%m%dT%H%M%S%3N"))
                  dir))
           (file-name-handler-alist nil))
      (make-directory dir t)
      (copy-file abs-path dest t)
      (dolist (old (nthcdr org-writenotes-sketch-history-depth
                           (org-writenotes--list-snapshots abs-path)))
        (ignore-errors (delete-file old))))))

(defun org-writenotes--file-etag (abs-path)
  "Return sha1 of raw bytes at ABS-PATH, or nil if missing."
  (when (file-exists-p abs-path)
    (let* ((abs (expand-file-name abs-path))
           (cached (org-writenotes--svgz-cache-get abs)))
      (or (and cached (nth 3 cached))
          (secure-hash 'sha1 (org-writenotes--read-raw-bytes abs))))))

(defun org-writenotes--resolve-sketch-path (params)
  "Resolve absolute sketch path from nodeId and fileName in PARAMS."
  (let* ((bare (org-writenotes--require-svgz-filename
                (alist-get 'fileName params)))
         (loc (org-writenotes--locate-node (alist-get 'nodeId params)))
         (org-file (unwind-protect
                       (when loc (buffer-file-name (car loc)))
                     (org-writenotes--release-loc loc)))
         (org-writenotes--resolve-image-dir-no-create t))
    (expand-file-name bare (org-writenotes--resolve-image-dir org-file))))

(defun org-writenotes--handle-ink-history (params)
  "Return snapshot names for the sketch in PARAMS."
  (let ((abs (org-writenotes--resolve-sketch-path params)))
    `(:snapshots ,(vconcat (mapcar #'file-name-nondirectory
                                   (org-writenotes--list-snapshots abs))))))

(defun org-writenotes--restore-snapshot (abs snap)
  "Restore snapshot file SNAP over sketch ABS; return restored bytes."
  (unless (file-exists-p snap) (error "Snapshot not found: %s" snap))
  (let ((bytes (org-writenotes--read-raw-bytes snap)))
    (org-writenotes--snapshot-sketch abs t)
    (remhash abs org-writenotes--live-svg-cache)
    (org-writenotes--write-raw-bytes abs bytes)
    (org-writenotes--refresh-inline-image abs)
    bytes))

(defun org-writenotes--handle-ink-revert (params)
  "Restore the `snapshot' in PARAMS over its sketch; return new bytes + etag."
  (let* ((abs (org-writenotes--resolve-sketch-path params))
         (snap (expand-file-name (file-name-nondirectory (alist-get 'snapshot params))
                                 (org-writenotes--history-dir abs)))
         (bytes (org-writenotes--restore-snapshot abs snap)))
    (org-writenotes--notify-node-peers
     (alist-get 'nodeId params) org-writenotes--in-rpc-client)
    `(:svgzBase64 ,(base64-encode-string bytes t)
      :etag ,(secure-hash 'sha1 bytes))))

;;; A3: conflict resolution from the tablet -------------------------------------

(defun org-writenotes--conflict-copies (abs)
  "Return the `*.conflict-*.svgz' copies of sketch ABS, newest first."
  (let ((dir (file-name-directory abs))
        (base (file-name-nondirectory (file-name-sans-extension abs))))
    (when (file-directory-p dir)
      (sort (directory-files
             dir t (concat "\\`" (regexp-quote base) "\\.conflict-[0-9T-]+\\.svgz\\'"))
            #'string>))))

(defun org-writenotes--conflict-copy-path (abs params)
  "Return the conflict copy of ABS named by `conflictFile' in PARAMS.
Defaults to the newest copy."
  (let* ((copies (org-writenotes--conflict-copies abs))
         (wanted (alist-get 'conflictFile params))
         (hit (if wanted
                  (cl-find (file-name-nondirectory wanted) copies
                           :key #'file-name-nondirectory :test #'equal)
                (car copies))))
    (or hit (error "No conflict copy for %s" (file-name-nondirectory abs)))))

(defun org-writenotes--handle-ink-conflict-info (params)
  "Return both versions of the conflicted sketch in PARAMS for side-by-side review."
  (let* ((abs (org-writenotes--resolve-sketch-path params))
         (copy (org-writenotes--conflict-copy-path abs params)))
    (unless (file-exists-p abs) (error "Sketch not found: %s" (file-name-nondirectory abs)))
    `(:fileName ,(file-name-nondirectory abs)
      :conflictFile ,(file-name-nondirectory copy)
      :conflictCount ,(length (org-writenotes--conflict-copies abs))
      :emacsSvgzBase64 ,(base64-encode-string (org-writenotes--read-raw-bytes abs) t)
      :tabletSvgzBase64 ,(base64-encode-string (org-writenotes--read-raw-bytes copy) t)
      :etag ,(org-writenotes--file-etag abs))))

(defun org-writenotes--retire-conflict-copy (abs copy)
  "Move conflict COPY of ABS into its `.history/' directory instead of deleting it."
  (let ((dir (org-writenotes--history-dir abs))
        (file-name-handler-alist nil))
    (make-directory dir t)
    (rename-file copy (expand-file-name (file-name-nondirectory copy) dir) t)))

(defun org-writenotes--handle-ink-resolve-conflict (params)
  "Resolve a sketch conflict: `choice' is \"emacs\", \"tablet\" or \"merged\".
\"merged\" writes the `svgzBase64' in PARAMS (the tablet's stroke union).  The
previous file is snapshotted and the conflict copy moved into `.history/'."
  (let* ((abs (org-writenotes--resolve-sketch-path params))
         (copy (org-writenotes--conflict-copy-path abs params))
         (choice (alist-get 'choice params))
         (bytes (pcase choice
                  ("emacs" nil)
                  ("tablet" (org-writenotes--read-raw-bytes copy))
                  ("merged" (base64-decode-string
                             (or (alist-get 'svgzBase64 params) (error "Missing svgzBase64"))))
                  (_ (error "Unknown choice: %s" choice)))))
    (when bytes
      (org-writenotes--snapshot-sketch abs t)
      (remhash abs org-writenotes--live-svg-cache)
      (org-writenotes--write-raw-bytes abs bytes)
      (org-writenotes--refresh-inline-image abs)
      (org-writenotes--notify-node-peers
       (alist-get 'nodeId params) org-writenotes--in-rpc-client))
    (org-writenotes--retire-conflict-copy abs copy)
    (let ((final (org-writenotes--read-raw-bytes abs)))
      `(:svgzBase64 ,(base64-encode-string final t)
        :etag ,(secure-hash 'sha1 final)
        :remainingConflicts ,(length (org-writenotes--conflict-copies abs))))))

(defun org-writenotes--svgz-link-at-point ()
  "Return absolute path of the `.svgz' file link at point, or nil."
  (let ((ctx (org-element-context)))
    (when (eq (org-element-type ctx) 'link)
      (let ((p (org-element-property :path ctx)))
        (when (and p (string-suffix-p ".svgz" p))
          (expand-file-name p))))))

;;;###autoload
(defun org-writenotes-revert-sketch-at-point ()
  "Restore a historical snapshot of the `.svgz' link at point."
  (interactive)
  (let* ((path (or (org-writenotes--svgz-link-at-point)
                   (user-error "No .svgz link at point")))
         (snaps (or (org-writenotes--list-snapshots path)
                    (user-error "No history for %s" (file-name-nondirectory path))))
         (choice (completing-read "Revert to: " (mapcar #'file-name-nondirectory snaps) nil t)))
    (org-writenotes--restore-snapshot
     path (expand-file-name choice (org-writenotes--history-dir path)))
    (save-excursion
      (when (and (derived-mode-p 'org-mode)
                 (ignore-errors (org-back-to-heading t)))
        (org-writenotes--notify-node-peers (org-writenotes--node-id-at-point t))))
    (message "Reverted %s to %s" (file-name-nondirectory path) choice)))

;;; A3 / A5: etag-aware ink.commit -----------------------------------------------

(defun org-writenotes--ink-commit-around (orig params)
  "Wrap ORIG `ink.commit' handler with dedupe, conflict detection and history.
PARAMS is the RPC parameter alist."
  (org-writenotes--require-svgz-filename
   (alist-get 'fileName params) "ink.commit")
  (let* ((b64 (alist-get 'svgzBase64 params))
         (abs (and (alist-get 'fileName params) b64
                   (org-writenotes--resolve-sketch-path params)))
         (bare (and abs (file-name-nondirectory abs)))
         (new-bytes (and abs (base64-decode-string b64)))
         (new-etag (and new-bytes (secure-hash 'sha1 new-bytes)))
         (disk-etag (and abs (org-writenotes--file-etag abs)))
         (base-etag (alist-get 'baseEtag params))
         (proc org-writenotes--in-rpc-client)
         (pushed-etag (and (processp proc) bare
                           (let ((ht (process-get proc 'pushed-etags)))
                             (and (hash-table-p ht) (gethash bare ht)))))
         ;; A client that tracks etags exactly asks not to be excused for a version
         ;; it was sent but may not have shown.
         (strict (org-writenotes--json-truthy-p (alist-get 'strictEtag params)))
         (open-conflict (alist-get 'conflictFile params))
         (open-copy (and abs (stringp open-conflict)
                         (cl-find (file-name-nondirectory open-conflict)
                                  (org-writenotes--conflict-copies abs)
                                  :key #'file-name-nondirectory :test #'equal))))
    (cond
     ((null abs) (funcall orig params))
     ;; The client is still drawing on an unresolved conflict: update its own copy and
     ;; leave the Emacs version alone until the user picks one.
     (open-copy
      (org-writenotes--write-raw-bytes open-copy new-bytes)
      `(:savedPath ,open-copy :conflict t :etag ,disk-etag
        :bytesWritten ,(length new-bytes)))
     ;; A5: identical bytes -> no-op (OCR drawer still updated by orig if text given)
     ((and disk-etag (equal disk-etag new-etag) (not (alist-get 'ocrText params)))
      `(:savedPath ,abs :bytesWritten 0 :etag ,new-etag :unchanged t))
     ;; A3: file changed since the client last saw it (and we haven't pushed disk-etag live) -> keep both copies
     ((and disk-etag
           (or (stringp open-conflict)  ; its copy was resolved elsewhere meanwhile
               (and (stringp base-etag)
                    (not (equal base-etag disk-etag))
                    (or strict (not (equal pushed-etag disk-etag))))))
      (let ((conflict (format "%s.conflict-%s.svgz" (file-name-sans-extension abs)
                              (format-time-string "%Y%m%dT%H%M%S-%3N"))))
        (org-writenotes--write-raw-bytes conflict new-bytes)
        (message "org-writenotes: conflict on %s, tablet copy saved as %s"
                 (file-name-nondirectory abs) (file-name-nondirectory conflict))
        `(:savedPath ,conflict :conflict t :etag ,disk-etag
          :bytesWritten ,(length new-bytes))))
     (t
      (unless (equal disk-etag new-etag) (org-writenotes--snapshot-sketch abs))
      (when (and (processp proc) bare new-etag)
        (let ((ht (or (process-get proc 'pushed-etags)
                      (let ((new-ht (make-hash-table :test 'equal)))
                        (process-put proc 'pushed-etags new-ht)
                        new-ht))))
          (puthash bare new-etag ht)))
      (append (let ((org-writenotes--decoded-b64 (cons b64 new-bytes)))
                (funcall orig params))
              `(:etag ,new-etag))))))

(advice-add 'org-writenotes--handle-ink-commit :around
            #'org-writenotes--ink-commit-around)

;;; A4 / A6: extra RPC methods and session.hello extensions ---------------------

(defun org-writenotes--handle-save-audio (params)
  "Save `.m4a' or `.wav' audio and optional sessions JSON from PARAMS atomically."
  (let* ((node-id (alist-get 'nodeId params))
         (raw-audio (or (alist-get 'audioFileName params)
                        (let ((fn (alist-get 'fileName params)))
                          (and (stringp fn)
                               (string-match-p "\\.\\(?:m4a\\|wav\\)\\'" (downcase fn))
                               fn))))
         (bare-audio (and (stringp raw-audio)
                          (file-name-nondirectory raw-audio)))
         (_ (unless (and (stringp bare-audio)
                         (not (string-empty-p bare-audio))
                         (equal raw-audio bare-audio)
                         (not (string-match-p "\\.\\." bare-audio))
                         (string-match-p "\\.\\(?:m4a\\|wav\\)\\'"
                                         (downcase bare-audio)))
              (org-writenotes--rpc-invalid-params
               "Invalid audioFileName (must be a bare .m4a or .wav name): %s"
               raw-audio)))
         (audio-b64 (or (alist-get 'audioBase64 params)
                        (alist-get 'dataBase64 params)
                        (alist-get 'base64 params)))
         (_ (unless (and (stringp audio-b64) (not (string-empty-p audio-b64)))
              (org-writenotes--rpc-invalid-params
               "Missing audioBase64 payload in ink.saveAudio")))
         (audio-bytes
          (condition-case nil
              (base64-decode-string audio-b64)
            (error
             (org-writenotes--rpc-invalid-params
              "Malformed base64 payload in ink.saveAudio"))))
         (loc (when (and (stringp node-id) (not (string-empty-p node-id)))
                (org-writenotes--locate-node node-id)))
         (org-file (unwind-protect
                       (when loc (buffer-file-name (car loc)))
                     (org-writenotes--release-loc loc)))
         (img-dir (org-writenotes--resolve-image-dir org-file))
         (audio-dir (expand-file-name ".audio" img-dir))
         (saved-path (expand-file-name bare-audio audio-dir))
         (has-sessions (or (assq 'sessionsJson params)
                           (assq 'sessions params)))
         (sessions-raw (or (alist-get 'sessionsJson params)
                           (alist-get 'sessions params))))
    (org-writenotes--write-raw-bytes-atomic saved-path audio-bytes)
    (when (and has-sessions sessions-raw)
      (let* ((raw-sketch (or (alist-get 'sketchFileName params)
                             (let ((fn (alist-get 'fileName params)))
                               (and (stringp fn)
                                    (not (equal fn raw-audio))
                                    fn))
                             bare-audio))
             (sketch-base (file-name-sans-extension
                           (file-name-nondirectory raw-sketch)))
             (_ (unless (and (stringp sketch-base)
                             (not (string-empty-p sketch-base))
                             (not (string-match-p "[/\\\\]\\|\\.\\." sketch-base)))
                  (org-writenotes--rpc-invalid-params
                   "Invalid sketch base name for sessions JSON: %s"
                   raw-sketch)))
             (sessions-str (if (stringp sessions-raw)
                               sessions-raw
                             (json-encode sessions-raw)))
             (sessions-path (expand-file-name
                             (concat sketch-base ".sessions.json")
                             audio-dir)))
        (org-writenotes--write-raw-bytes-atomic
         sessions-path (encode-coding-string sessions-str 'utf-8))))
    `(:ok t :savedPath ,saved-path)))

(defconst org-writenotes--extra-rpc-methods
  `(("ink.history" . org-writenotes--handle-ink-history)
    ("ink.revert"  . org-writenotes--handle-ink-revert)
    ("ink.conflictInfo" . org-writenotes--handle-ink-conflict-info)
    ("ink.resolveConflict" . org-writenotes--handle-ink-resolve-conflict)
    ("ink.saveAudio" . org-writenotes--handle-save-audio)
    ("node.flagFlashcard" . org-writenotes--handle-flag-flashcard)
    ("presence.list" . org-writenotes--handle-presence-list))
  "Additional JSON-RPC methods handled by this module.")

(dolist (entry org-writenotes--extra-rpc-methods)
  (org-writenotes-register-rpc-method (car entry) (cdr entry)))

(defun org-writenotes--dispatch-rpc-around (orig proc msg-text)
  "Extend `session.hello' before calling ORIG.
PROC is the client process and MSG-TEXT the raw message.  Adds the
protocol version and capabilities to the hello reply, and disconnects a
client after `org-writenotes-max-auth-failures' failed hellos."
  (let* ((req (ignore-errors (org-writenotes--read-rpc-json msg-text)))
         (id (alist-get 'id req))
         (method (alist-get 'method req))
         (params (alist-get 'params req)))
    (cond
     ((not (equal method "session.hello"))
      (funcall orig proc msg-text))
     ((>= (or (process-get proc 'auth-failures) 0) org-writenotes-max-auth-failures)
      (when id
        (org-writenotes--ws-send-json
         proc `(:jsonrpc "2.0" :id ,id
                :error (:code ,org-writenotes-rpc-unauthenticated
                        :message "Too many failed authentication attempts"))))
      (when (processp proc)
        (delete-process proc)))
     (t
      (when (processp proc)
        (process-put proc 'client-protocol (alist-get 'protocolVersion params)))
      (cl-letf* ((send (symbol-function 'org-writenotes--ws-send-json))
                 ((symbol-function 'org-writenotes--ws-send-json)
                  (lambda (p payload)
                    (let ((res (plist-get payload :result)))
                      (when res
                        (setq payload
                              (plist-put payload :result
                                         (append res
                                                 `(:protocolVersion ,org-writenotes-protocol-version
                                                   :capabilities ,org-writenotes--capabilities))))))
                    (funcall send p payload))))
        (funcall orig proc msg-text))
      (when (and (processp proc) (not (process-get proc :authed)))
        (let ((fails (1+ (or (process-get proc 'auth-failures) 0))))
          (process-put proc 'auth-failures fails)
          (when (>= fails org-writenotes-max-auth-failures)
            (delete-process proc))))))))

(advice-add 'org-writenotes--dispatch-rpc :around
            #'org-writenotes--dispatch-rpc-around)

;;; C4: Link repair ---------------------------------------------------------------

;;;###autoload
(defun org-writenotes-repair-links ()
  "Repair broken `.svgz' links in the current buffer by searching the image dir.
A link is repaired when exactly one file with the same basename exists."
  (interactive)
  (let* ((dir (org-writenotes--resolve-image-dir (buffer-file-name)))
         (files (when (file-directory-p dir)
                  (directory-files-recursively dir "\\.svgz\\'")))
         (fixed 0))
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "\\[\\[file:\\([^]\n]+\\.svgz\\)\\]" nil t)
        (let* ((target (match-string 1))
               (abs (expand-file-name target)))
          (unless (file-exists-p abs)
            (let ((cands (cl-remove-if-not
                          (lambda (f) (and (equal (file-name-nondirectory f)
                                                  (file-name-nondirectory target))
                                           (not (string-match-p "/\\.history/" f))))
                          files)))
              (when (= (length cands) 1)
                (replace-match (file-relative-name (car cands)) t t nil 1)
                (cl-incf fixed)))))))
    (message "org-writenotes: repaired %d link(s)" fixed)
    fixed))

;;; C7: ox-html inlining -----------------------------------------------------------

(defcustom org-writenotes-html-inline-svgz t
  "When non-nil, HTML export inlines `.svgz' sketches as `<svg>' elements."
  :type 'boolean :group 'org-writenotes)

(defun org-writenotes--html-link-filter (text backend _info)
  "Replace `<img src=\"*.svgz\">' in TEXT with inline SVG for html BACKEND."
  (if (and org-writenotes-html-inline-svgz
           (org-export-derived-backend-p backend 'html)
           (string-match "<img src=\"\\([^\"]+\\.svgz\\)\"" text))
      (let ((path (expand-file-name (match-string 1 text))))
        (or (ignore-errors
              (let* ((res (org-writenotes--read-and-repair-svgz path))
                     (xml (if (consp res) (cdr res) res)))
                (when (stringp xml)
                  (replace-regexp-in-string "\\`<\\?xml[^>]*>\\s-*" "" xml))))
            text))
    text))

(defvar org-export-filter-link-functions)
(with-eval-after-load 'ox
  (add-to-list 'org-export-filter-link-functions #'org-writenotes--html-link-filter))

;;; E4: Flashcard & Spaced-Repetition Support (org-drill / Anki) ------------

(defcustom org-writenotes-drill-tag "drill"
  "Tag added to Org headings flagged for spaced repetition review."
  :type 'string :group 'org-writenotes)

;;;###autoload
(defun org-writenotes-flag-as-flashcard ()
  "Flag the current Org heading or active tablet node as an `org-drill' card."
  (interactive)
  (let* ((loc (or (when (derived-mode-p 'org-mode)
                    (cons (current-buffer) (point-marker)))
                  (and org-writenotes--active-node-id
                       (org-writenotes--locate-node org-writenotes--active-node-id)))))
    (unless loc
      (user-error "No Org node found at point or active on tablet"))
    (unwind-protect
        (with-current-buffer (car loc)
          (save-restriction
            (widen)
            (save-excursion
              (goto-char (cdr loc))
              (org-back-to-heading t)
              (org-toggle-tag org-writenotes-drill-tag 'on)
              (org-set-property "DRILL_CARD_TYPE" "simple")
              (let ((snapshot (org-writenotes--parse-subtree-at-point)))
                (org-writenotes--broadcast-to-node-peers
                 "emacs.nodeModified" snapshot (plist-get snapshot :nodeId)))
              (message "[Org-WriteNotes] Node flagged for flashcard review (:%s:)."
                       org-writenotes-drill-tag))))
      (org-writenotes--release-loc loc))))

(defun org-writenotes--handle-flag-flashcard (params)
  "Handle the `node.flagFlashcard' RPC with PARAMS from the tablet companion.
When `flagged' is present in PARAMS, enable or disable the flashcard tag
explicitly; when omitted, toggle the tag."
  (let* ((node-id (alist-get 'nodeId params))
         (has-flagged (assq 'flagged params))
         (tag-arg (cond
                   ((not has-flagged) nil)
                   ((org-writenotes--json-truthy-p (cdr has-flagged)) 'on)
                   (t 'off)))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (unwind-protect
        (with-current-buffer (car loc)
          (save-restriction
            (widen)
            (save-excursion
              (goto-char (cdr loc))
              (org-back-to-heading t)
              (org-toggle-tag org-writenotes-drill-tag tag-arg)
              (let ((now-flagged (not (null (member org-writenotes-drill-tag
                                                    (org-get-tags nil t))))))
                (if now-flagged
                    (org-set-property "DRILL_CARD_TYPE" "simple")
                  (when (equal (org-entry-get (point) "DRILL_CARD_TYPE") "simple")
                    (org-delete-property "DRILL_CARD_TYPE")))
                (save-buffer)
                (let ((snapshot (org-writenotes--parse-subtree-at-point)))
                  (org-writenotes--broadcast-to-node-peers
                   "emacs.nodeModified" snapshot (plist-get snapshot :nodeId))
                  `(:success t
                    :flagged ,(if now-flagged t :false)
                    :nodeId ,node-id
                    :tag ,org-writenotes-drill-tag))))))
      (org-writenotes--release-loc loc))))

;;; C5: Inline preview cache keyed by file mtime + size ---------------------

(defvar org-writenotes--mtime-image-cache (make-hash-table :test 'equal)
  "Cache of rendered SVG XML keyed by filepath -> `((MTIME . SIZE) . SVG-XML)'.")

(defun org-writenotes--cached-svg-for-file (filepath)
  "Return cached SVG XML string for FILEPATH if mtime and size match, else nil."
  (when (file-exists-p filepath)
    (let* ((stat (org-writenotes--file-stat filepath))
           (cached (gethash filepath org-writenotes--mtime-image-cache)))
      (when (and stat cached (equal (car cached) stat))
        (cdr cached)))))

(defun org-writenotes--put-cached-svg-for-file (filepath svg-xml)
  "Store SVG-XML in mtime/size cache for FILEPATH (bounded to 64 entries)."
  (when (file-exists-p filepath)
    (when (>= (hash-table-count org-writenotes--mtime-image-cache) 64)
      (clrhash org-writenotes--mtime-image-cache))
    (when-let* ((stat (org-writenotes--file-stat filepath)))
      (puthash filepath (cons stat svg-xml) org-writenotes--mtime-image-cache))))

;;; A6: Transport hardening (Tailscale IP detection & bind) ------------------

(defcustom org-writenotes-tailscale-only nil
  "When non-nil, automatically discover and bind to Tailscale IP (100.x.y.z)."
  :type 'boolean :group 'org-writenotes)

(defun org-writenotes--get-tailscale-ip ()
  "Return Tailscale IPv4 address if available, or nil."
  (let ((ts (executable-find "tailscale")))
    (when ts
      (let ((ip (string-trim (shell-command-to-string (format "%s ip -4 2>/dev/null" ts)))))
        (when (and (not (string-empty-p ip)) (string-match-p "^100\\." ip))
          ip)))))

(defun org-writenotes-pair-tailscale ()
  "Start server on Tailscale IP and generate pairing QR code."
  (interactive)
  (let ((ts-ip (org-writenotes--get-tailscale-ip)))
    (unless ts-ip
      (user-error "Tailscale IPv4 address not found; ensure Tailscale is running"))
    (unless (and (stringp org-writenotes--session-token)
                 (not (string-empty-p org-writenotes--session-token)))
      (setq org-writenotes--session-token (org-writenotes--generate-token)))
    (setq org-writenotes-host ts-ip)
    (when (and org-writenotes--server-proc (process-live-p org-writenotes--server-proc))
      (org-writenotes-stop-server))
    (org-writenotes-start-server)
    (let* ((ws-url (format "ws://%s:%d" ts-ip org-writenotes-port))
           (qr-json (json-serialize
                     `(:v 1 :url ,ws-url :token ,(or org-writenotes--session-token ""))))
           (buf (get-buffer-create "*Org-WriteNotes Tailscale Pairing*")))
      (with-current-buffer buf
        (read-only-mode -1)
        (erase-buffer)
        (insert "=== Org-WriteNotes Tailscale Wireless Pairing ===\n\n")
        (insert (format "Tailscale IP   : %s\n" ts-ip))
        (insert (format "WebSocket URL  : %s\n" ws-url))
        (insert (format "Session Token  : %s\n" (or org-writenotes--session-token "")))
        (insert (format "QR Payload     : %s\n\n" qr-json))
        (when (executable-find "qrencode")
          (insert (shell-command-to-string
                   (format "qrencode -t UTF8 %s" (shell-quote-argument qr-json))))
          (insert "\n"))
        (read-only-mode 1))
      (pop-to-buffer buf))))

;;; C1: Minor mode + transient menu ------------------------------------------------

(defvar org-writenotes-command-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "p") #'org-writenotes-push-node)
    (define-key m (kbd "q") #'org-writenotes-pair-qr)
    (define-key m (kbd "t") #'org-writenotes-pair-tailscale)
    (define-key m (kbd "r") #'org-writenotes-revert-sketch-at-point)
    (define-key m (kbd "l") #'org-writenotes-repair-links)
    (define-key m (kbd "f") #'org-writenotes-flag-as-flashcard)
    (define-key m (kbd "w") #'org-writenotes-menu)
    m)
  "Prefix keymap for Org-WriteNotes commands.")

(defvar org-writenotes-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "C-c w") org-writenotes-command-map)
    m)
  "Keymap for `org-writenotes-mode'.")

;;;###autoload
(define-minor-mode org-writenotes-mode
  "Minor mode providing `C-c w' Org-WriteNotes bindings."
  :lighter " WN" :keymap org-writenotes-mode-map)

(if (require 'transient nil t)
    (transient-define-prefix org-writenotes-menu ()
      "Org-WriteNotes commands."
      ["Org-WriteNotes"
       ["Tablet & Companion"
        ("p" "Push node" org-writenotes-push-node)
        ("c" "Connected clients & status" org-writenotes-status)
        ("q" "Pair via LAN QR" org-writenotes-pair-qr)
        ("t" "Pair via Tailscale" org-writenotes-pair-tailscale)
        ("d" "Connect Linux desktop" org-writenotes-connect-linux)
        ("i" "Connect iPadOS" org-writenotes-connect-ipad)]
       ["Sketches"
        ("s" "Popup sketch at point" org-writenotes-popup-sketch-at-point)
        ("r" "Revert sketch at point" org-writenotes-revert-sketch-at-point)
        ("l" "Repair broken links" org-writenotes-repair-links)
        ("b" "Sketch backlinks" org-writenotes-show-sketch-backlinks)
        ("f" "Flag as flashcard" org-writenotes-flag-as-flashcard)]])
  (defun org-writenotes-menu ()
    "Fallback menu when `transient' is unavailable."
    (interactive)
    (call-interactively
     (intern (completing-read "Org-WriteNotes: "
                              '("org-writenotes-push-node" "org-writenotes-status"
                                "org-writenotes-pair-qr"
                                "org-writenotes-connect-linux" "org-writenotes-connect-ipad"
                                "org-writenotes-popup-sketch-at-point"
                                "org-writenotes-revert-sketch-at-point"
                                "org-writenotes-repair-links")
                              nil t)))))

;;; E5: Multi-client presence ---------------------------------------------------

(defvar org-writenotes--last-presence nil
  "Last presence list broadcast to clients, used to suppress duplicates.")

(defun org-writenotes--presence-list ()
  "Return a list of plists describing connected, authenticated clients."
  (cl-loop for proc in org-writenotes--clients
           when (and (process-live-p proc) (process-get proc 'presence-ok))
           collect (list :id (process-name proc)
                         :name (or (process-get proc 'client-name) "client")
                         :node (or (process-get proc 'active-node) :null))))

(defun org-writenotes--broadcast-presence (&optional force)
  "Broadcast `presence.update' to all clients when it changed (or FORCE)."
  (let ((now (org-writenotes--presence-list)))
    (when (or force (not (equal now org-writenotes--last-presence)))
      (setq org-writenotes--last-presence now)
      (org-writenotes--broadcast-notification
       "presence.update" `(:clients ,(vconcat now))))))

(defun org-writenotes--handle-presence-list (_params)
  "RPC handler for `presence.list'."
  `(:clients ,(vconcat (org-writenotes--presence-list))))

(defun org-writenotes--presence-around (orig proc msg-text)
  "Track which client is on which node, then call ORIG.
PROC is the client process and MSG-TEXT the raw JSON-RPC message."
  (let* ((req (ignore-errors (org-writenotes--read-rpc-json msg-text)))
         (method (alist-get 'method req))
         (params (alist-get 'params req))
         (node (and (listp params) (alist-get 'nodeId params)))
         (prev-node (and (processp proc) (process-get proc 'active-node))))
    (when (and (stringp node) (processp proc) (process-get proc :authed))
      (process-put proc 'active-node node))
    (let ((result (funcall orig proc msg-text)))
      (when (and (processp proc) (process-get proc :authed))
        (when (stringp node)
          (process-put proc 'active-node node))
        (when (and (equal method "session.hello")
                   (process-live-p proc))
          (process-put proc 'client-name (alist-get 'clientName params))
          (process-put proc 'presence-ok t))
        (when (or (equal method "session.hello")
                  (not (equal prev-node (process-get proc 'active-node))))
          (org-writenotes--broadcast-presence)))
      result)))

(advice-add 'org-writenotes--dispatch-rpc :around #'org-writenotes--presence-around)

(defun org-writenotes--presence-sentinel (proc _event)
  "Update presence after a state change of client process PROC."
  (unless (process-live-p proc)
    (process-put proc 'presence-ok nil)
    (run-at-time 0 nil #'org-writenotes--broadcast-presence)))

(advice-add 'org-writenotes--client-sentinel :after #'org-writenotes--presence-sentinel)

(defun org-writenotes--render-status-buffer (&optional _ignore-auto _noconfirm)
  "Populate the current buffer with Org-WriteNotes server and client sync status."
  (setq org-writenotes--clients
        (cl-remove-if-not #'process-live-p org-writenotes--clients))
  (let ((inhibit-read-only t)
        (server-live (and org-writenotes--server-proc
                          (process-live-p org-writenotes--server-proc))))
    (erase-buffer)
    (insert "=== Org-WriteNotes Server & Multi-Client Sync Status ===\n\n")
    (insert (format "Server Status   : %s\n"
                    (if server-live
                        (format "RUNNING on ws://%s:%d (protocol v%d)"
                                (or org-writenotes--bound-host org-writenotes-host)
                                org-writenotes-port
                                org-writenotes-protocol-version)
                      "STOPPED")))
    (insert (format "Follow Mode     : %s\n"
                    (if org-writenotes-follow-mode "ENABLED" "disabled")))
    (insert (format "Emacs Focus Node: %s\n"
                    (or org-writenotes--active-node-id "(none)")))
    (insert (format "Connected Peers : %d\n\n" (length org-writenotes--clients)))
    (if (null org-writenotes--clients)
        (insert "No clients currently connected.\n")
      (let ((idx 0))
        (dolist (proc org-writenotes--clients)
          (cl-incf idx)
          (let* ((name (or (process-get proc 'client-name) "client"))
                 (contact (ignore-errors (process-contact proc)))
                 (addr (if (and (listp contact) (>= (length contact) 2))
                           (format "%s:%s" (nth 0 contact) (nth 1 contact))
                         (process-name proc)))
                 (authed (if (process-get proc :authed) "authenticated" "unauthenticated"))
                 (proto (or (process-get proc 'client-protocol) 1))
                 (nid (or (process-get proc 'active-node)
                          org-writenotes--active-node-id))
                 (loc (and (stringp nid) (org-writenotes--locate-node nid)))
                 (has-loc (not (null loc)))
                 (title (unwind-protect
                            (when loc
                              (with-current-buffer (car loc)
                                (save-restriction
                                  (widen)
                                  (save-excursion
                                    (goto-char (cdr loc))
                                    (ignore-errors
                                      (org-back-to-heading t)
                                      (org-get-heading t t t t))))))
                          (org-writenotes--release-loc loc)))
                 (etag (and (stringp nid)
                            (or (gethash nid org-writenotes--node-etags)
                                (and (equal nid org-writenotes--active-node-id)
                                     org-writenotes--last-active-etag))))
                 (peers (and (stringp nid)
                             (length (org-writenotes--peers-for-node nid proc)))))
            (insert (format "%d. %s  [%s] (%s, protocol v%s)\n"
                            idx name addr authed proto))
            (insert "   Active Node : ")
            (if (stringp nid)
                (if has-loc
                    (insert-text-button
                     (if title (format "%s  (%s)" title nid) nid)
                     'action (lambda (_)
                               (when-let* ((l (org-writenotes--locate-node nid)))
                                 (unwind-protect
                                     (progn
                                       (pop-to-buffer (car l))
                                       (goto-char (cdr l)))
                                   (org-writenotes--release-loc l)))))
                  (insert nid " (unlocated)"))
              (insert "(none)"))
            (insert "\n")
            (insert (format "   Sync Status : %s%s\n\n"
                            (if etag (format "synced (%s)" etag) "ready")
                            (if (and peers (> peers 0))
                                (format ", co-viewing with %d other client(s)" peers)
                              "")))))))
    (insert "Press `g' to refresh, `q' to quit.\n")))

;;;###autoload
(defun org-writenotes-status ()
  "Display connected clients and their current Org node sync status."
  (interactive)
  (let ((buf (get-buffer-create "*Org-WriteNotes Status*")))
    (with-current-buffer buf
      (special-mode)
      (setq-local revert-buffer-function #'org-writenotes--render-status-buffer)
      (org-writenotes--render-status-buffer))
    (pop-to-buffer buf)
    (org-writenotes--presence-list)))

;;;###autoload
(defalias 'org-writenotes-list-clients #'org-writenotes-status)

(define-key org-writenotes-command-map (kbd "c") #'org-writenotes-status)

;;; C2: Multi-file node routing ----------------------------------------------------

(defcustom org-writenotes-extra-files nil
  "Additional Org files searched for nodes, besides open buffers and the agenda."
  :type '(repeat file) :group 'org-writenotes)

(defun org-writenotes--locate-node-around (orig node-id)
  "Fall back to the global ID database when ORIG cannot find NODE-ID.
This keeps tablet nodes addressable after their Org file is moved or renamed."
  (or (funcall orig node-id)
      (when (and (stringp node-id)
                 (string-match "::id:\\(.+\\)\\'" node-id)
                 (fboundp 'org-id-find))
        (let ((marker (ignore-errors (org-id-find (match-string 1 node-id) 'marker))))
          (when (markerp marker)
            (cons (marker-buffer marker) marker))))))

(advice-add 'org-writenotes--locate-node :around #'org-writenotes--locate-node-around)

(defun org-writenotes--candidate-buffers-extra (bufs)
  "Add buffers visiting `org-writenotes-extra-files' to BUFS."
  (dolist (f org-writenotes-extra-files)
    (when (and (stringp f) (file-exists-p f))
      (cl-pushnew (find-file-noselect f) bufs)))
  bufs)

(advice-add 'org-writenotes--candidate-org-buffers :filter-return
            #'org-writenotes--candidate-buffers-extra)

;;; C3: Sketch backlinks (works with org-roam when available) ----------------------

(defvar org-roam-directory)

(defun org-writenotes--backlink-files ()
  "Return Org files to scan for sketch links."
  (let ((files (mapcar #'buffer-file-name (org-writenotes--candidate-org-buffers))))
    (when (and (boundp 'org-roam-directory) (stringp org-roam-directory)
               (file-directory-p org-roam-directory))
      (setq files (append files (directory-files-recursively org-roam-directory "\\.org\\'"))))
    (delete-dups (delq nil files))))

(defun org-writenotes-sketch-backlinks (sketch-name)
  "Return a list of (FILE LINE HEADING) for Org entries linking to SKETCH-NAME.
SKETCH-NAME is compared by file name, so moved sketches still match."
  (let* ((bare (file-name-nondirectory sketch-name))
         (needle (regexp-quote bare))
         results)
    (dolist (file (org-writenotes--backlink-files))
      (when (file-readable-p file)
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (when (search-forward bare nil t)
            (delay-mode-hooks (org-mode))
            (goto-char (point-min))
            (while (re-search-forward (concat "\\[\\[[^]\n]*" needle "\\]") nil t)
              (let ((line (line-number-at-pos))
                    (heading (save-excursion
                               (and (ignore-errors (org-back-to-heading t))
                                    (org-get-heading t t t t)))))
                (push (list file line (or heading "(before first heading)")) results)))))))
    (nreverse results)))

;;;###autoload
(defun org-writenotes-show-sketch-backlinks ()
  "Show Org entries that link to the sketch at point."
  (interactive)
  (let ((link (org-writenotes--svgz-link-at-point)))
    (unless link (user-error "No sketch link at point"))
    (let ((hits (org-writenotes-sketch-backlinks link))
          (buf (get-buffer-create "*Org-WriteNotes Backlinks*")))
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (format "Backlinks for %s\n\n" (file-name-nondirectory link)))
          (if (null hits)
              (insert "No references found.\n")
            (dolist (h hits)
              (insert-text-button
               (format "%s:%d  %s" (abbreviate-file-name (nth 0 h)) (nth 1 h) (nth 2 h))
               'action (lambda (_)
                         (find-file (nth 0 h))
                         (goto-char (point-min))
                         (forward-line (1- (nth 1 h)))))
              (insert "\n"))))
        (special-mode))
      (pop-to-buffer buf)
      hits)))

(define-key org-writenotes-command-map (kbd "b") #'org-writenotes-show-sketch-backlinks)

;;; F1: Linux Desktop Companion & Quick Single-Sketch Popup ---------------------

(defcustom org-writenotes-linux-command
  (let ((apps-cmd (expand-file-name "~/dev/org-writenotes-apps/linux/org-writenotes-linux"))
        (local-cmd (expand-file-name "../linux/org-writenotes-linux"
                                    (file-name-directory (or load-file-name buffer-file-name
                                                             default-directory)))))
    (if (file-exists-p apps-cmd)
        apps-cmd
      local-cmd))
  "Path to the `org-writenotes-linux' launcher for Linux Desktop."
  :type 'file
  :group 'org-writenotes)

(defvar org-writenotes--linux-companion-proc nil
  "Process handle for the local Linux Org-WriteNotes companion window.")

;;;###autoload
(defun org-writenotes-connect-linux ()
  "Start the server and launch the local Linux Org-WriteNotes companion app."
  (interactive)
  (unless (and org-writenotes--server-proc
               (process-live-p org-writenotes--server-proc))
    (org-writenotes-start-server))
  (if (and org-writenotes--linux-companion-proc
           (process-live-p org-writenotes--linux-companion-proc))
      (message "[Org-WriteNotes] Linux companion app is already running.")
    (let ((cmd org-writenotes-linux-command)
          (url (format "ws://127.0.0.1:%d" org-writenotes-port)))
      (unless (file-executable-p cmd)
        (user-error "Linux launcher not found or not executable: %s" cmd))
      (setq org-writenotes--linux-companion-proc
            (start-process "org-writenotes-linux" "*Org-WriteNotes Linux*"
                           cmd "--url" url))
      (message "[Org-WriteNotes] Launched Linux companion app (%s)." url))))

;;;###autoload
(defun org-writenotes-popup-sketch-at-point ()
  "Open the `.svgz' sketch at point in a Linux single-sketch popup window.
When the popup saves or exits, the inline `.svgz' image in Emacs is refreshed."
  (interactive)
  (let ((path (org-writenotes--svgz-link-at-point)))
    (unless path
      (let* ((line-str (buffer-substring-no-properties
                        (line-beginning-position) (line-end-position)))
             (matched (string-match
                       "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)"
                       line-str)))
        (when matched
          (setq path (expand-file-name
                      (file-name-nondirectory (match-string 1 line-str))
                      (org-writenotes--resolve-image-dir (buffer-file-name)))))))
    (unless path
      (user-error "No .svgz sketch link at point"))
    (unless (and org-writenotes--server-proc
                 (process-live-p org-writenotes--server-proc))
      (org-writenotes-start-server))
    (let* ((cmd org-writenotes-linux-command)
           (org-file (or (buffer-file-name) ""))
           (node-id (save-excursion
                      (or (ignore-errors
                            (org-back-to-heading t)
                            (org-writenotes--node-id-at-point t))
                          "")))
           (url (format "ws://127.0.0.1:%d" org-writenotes-port)))
      (unless (file-executable-p cmd)
        (user-error "Linux launcher not found or not executable: %s" cmd))
      (let ((proc (start-process
                   "org-writenotes-popup" "*Org-WriteNotes Popup*"
                   cmd "--sketch" path "--node" node-id
                   "--org-file" org-file "--url" url)))
        (set-process-sentinel
         proc
         (lambda (_p _ev)
           (when (file-exists-p path)
             (remhash path org-writenotes--live-svg-cache)
             (org-writenotes--refresh-inline-image path)
             (unless (string-empty-p node-id)
               (org-writenotes--notify-node-peers node-id)))))
        (message "[Org-WriteNotes] Opened %s in Linux sketch popup."
                 (file-name-nondirectory path))
        proc))))

(define-key org-writenotes-command-map (kbd "d") #'org-writenotes-connect-linux)
(define-key org-writenotes-command-map (kbd "s") #'org-writenotes-popup-sketch-at-point)

;;; F2: iPadOS Companion Connection (LAN / Tailscale / USB Network QR) -------

(defcustom org-writenotes-ipad-usb-command "iproxy"
  "Legacy executable setting retained for compatibility; unused for iPad->host.
Unlike Android `adb reverse', `iproxy' forwards host->device rather than
device->host.  Over USB, iPadOS connects to the host's Personal Hotspot or
`usbmux' local Ethernet-over-USB IP address directly."
  :type 'string
  :group 'org-writenotes)

(defvar org-writenotes--ipad-tunnel-proc nil
  "Unused legacy process slot kept for variable compatibility.")

(defun org-writenotes--format-ipad-connect-uri (host port &optional token)
  "Format an `orgwritenotes://connect' deep-link URI for iPadOS with HOST and PORT.
Optional TOKEN is included if non-nil."
  (format "orgwritenotes://connect?host=%s&port=%d&token=%s"
          (url-hexify-string (or host "127.0.0.1"))
          (or port org-writenotes-port)
          (url-hexify-string (or token ""))))

;;;###autoload
(defun org-writenotes-connect-ipad (&optional use-usb)
  "Start the server on `0.0.0.0' and show pairing QR and deep link for iPadOS.
Always enforces a 256-bit session token.  With prefix arg USE-USB, include
instructions for connecting over iPadOS USB Personal Hotspot / `usbmux'
Ethernet-over-USB local IP (note: `iproxy' only forwards host->device and
cannot forward iPad->Emacs WebSocket connections)."
  (interactive "P")
  (unless (and (stringp org-writenotes--session-token)
               (not (string-empty-p org-writenotes--session-token)))
    (setq org-writenotes--session-token (org-writenotes--generate-token)))
  (setq org-writenotes-host "0.0.0.0")
  (unless (and org-writenotes--server-proc
               (process-live-p org-writenotes--server-proc)
               (equal org-writenotes--bound-host "0.0.0.0"))
    (org-writenotes-start-server))
  (let* ((host (or (and (not use-usb) (org-writenotes--get-tailscale-ip))
                   (and (fboundp 'org-writenotes--detect-lan-ip)
                        (org-writenotes--detect-lan-ip))
                   (and (not use-usb) (org-writenotes--get-tailscale-ip))
                   "127.0.0.1"))
         (token (or org-writenotes--session-token ""))
         (ws-url (format "ws://%s:%d" host org-writenotes-port))
         (qr-json (json-serialize
                   `(:v 1 :url ,ws-url :token ,token)))
         (uri (org-writenotes--format-ipad-connect-uri
               host org-writenotes-port token))
         (buf (get-buffer-create "*Org-WriteNotes iPadOS Pairing*")))
    (with-current-buffer buf
      (read-only-mode -1)
      (erase-buffer)
      (insert "=== Org-WriteNotes iPadOS Companion Pairing ===\n\n")
      (insert (format "Host           : %s%s\n"
                      host
                      (if use-usb " (USB Personal Hotspot / usbmux subnet)" "")))
      (insert (format "Port           : %d\n" org-writenotes-port))
      (insert (format "WebSocket URL  : %s\n" ws-url))
      (insert (format "Session Token  : %s\n" token))
      (insert (format "QR Payload     : %s\n" qr-json))
      (insert (format "iPadOS URI     : %s\n\n" uri))
      (when use-usb
        (insert "USB Networking : Connect the iPad via USB with Personal Hotspot or\n"
                "                 usbmux Ethernet-over-USB enabled, then point the\n"
                "                 iPad app to this computer's USB/LAN IP above.\n"
                "                 (`iproxy' is host->device only and is not used.)\n\n"))
      (when (executable-find "qrencode")
        (insert (shell-command-to-string
                 (format "qrencode -t UTF8 %s" (shell-quote-argument qr-json))))
        (insert "\n"))
      (read-only-mode 1))
    (pop-to-buffer buf)
    uri))

(define-key org-writenotes-command-map (kbd "i") #'org-writenotes-connect-ipad)

(provide 'org-writenotes-extras)
;;; org-writenotes-extras.el ends here
