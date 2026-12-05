;;; org-writenotes-handlers.el --- Org-WriteNotes: JSON-RPC handlers that edit Org nodes -*- lexical-binding: t; -*-

;;; Commentary:

;; Handlers for the node.*, ink.* and sketch.* JSON-RPC methods.

;;; Code:

(require 'org-writenotes-core)
(require 'org-writenotes-theme)
(require 'org-writenotes-svgz)
(require 'org-writenotes-parse)
(require 'org-writenotes-ws)
(require 'org-writenotes-ocr)

(defun org-writenotes--handle-create-node (params)
  "Create a new Org heading (child, sibling, or quick-capture note) from PARAMS."
  (let* ((parent-id (alist-get 'parentId params))
         (mode (or (alist-get 'mode params) "child")) ; "child", "sibling", or "capture"
         (create-sketch (alist-get 'createSketch params))
         (title (or (alist-get 'title params) "New Note"))
         (todo (alist-get 'todoKeyword params))
         (tags (alist-get 'tags params))
         (loc (when parent-id (org-writenotes--locate-node parent-id)))
         (active-loc (when (and (not loc) org-writenotes--active-node-id)
                       (org-writenotes--locate-node org-writenotes--active-node-id))))
    (unwind-protect
        (let* ((capture-buf (when (and (equal mode "capture") org-writenotes-capture-file)
                              (find-file-noselect (expand-file-name org-writenotes-capture-file))))
               (target-buf
                (cond
                 (capture-buf capture-buf)
                 (loc (car loc))
                 ((and active-loc (buffer-live-p (car active-loc))) (car active-loc))
                 ((derived-mode-p 'org-mode) (current-buffer))
                 (t (cl-find-if (lambda (b)
                                  (with-current-buffer b
                                    (and (derived-mode-p 'org-mode) (buffer-file-name))))
                                (buffer-list))))))
          (unless (and target-buf (buffer-live-p target-buf))
            (error "No Org buffer available to create node"))
          (with-current-buffer target-buf
            (save-restriction
              (widen)
              (save-excursion
                (cond
                 ((and loc (equal mode "sibling"))
                  (let ((sib-level (save-excursion
                                     (goto-char (cdr loc))
                                     (org-back-to-heading t)
                                     (org-outline-level))))
                    (goto-char (cdr loc))
                    (org-end-of-subtree t t)
                    (unless (bolp) (insert "\n"))
                    (insert (make-string sib-level ?*) " ")
                    (unless (eolp) (save-excursion (insert "\n")))))
                 (loc
                  (let ((parent-level (save-excursion
                                        (goto-char (cdr loc))
                                        (org-back-to-heading t)
                                        (org-outline-level))))
                    (goto-char (cdr loc))
                    (org-end-of-subtree t t)
                    (unless (bolp) (insert "\n"))
                    (insert (make-string (1+ parent-level) ?*) " ")
                    (unless (eolp) (save-excursion (insert "\n")))))
                 (t
                  (goto-char (point-max))
                  (unless (bolp) (insert "\n"))
                  (insert "* ")))
                (when (and todo (not (string-empty-p todo)))
                  (org-todo todo))
                (org-edit-headline title)
                (when tags
                  (org-set-tags (append tags nil)))
                (let ((new-nid (org-writenotes--node-id-at-point t)))
                  (save-buffer)
                  (if (org-writenotes--json-truthy-p create-sketch)
                      (org-writenotes--handle-insert-ink-block `((nodeId . ,new-nid)))
                    (let ((snapshot (org-writenotes--parse-subtree-at-point)))
                      (setq org-writenotes--active-node-id (plist-get snapshot :nodeId))
                      (unless org-writenotes--in-rpc-client
                        (org-writenotes--broadcast-notification "emacs.focusNode" snapshot))
                      snapshot)))))))
      (org-writenotes--release-loc loc)
      (org-writenotes--release-loc active-loc))))

(defun org-writenotes--handle-toggle-checkbox (params)
  "Toggle a checkbox line in the Org node specified by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (line-num (or (alist-get 'line params) 1))
         (new-state (alist-get 'state params))
         (loc (org-writenotes--locate-node node-id))
         (checkbox-re "^\\(\\s-*[-+*]\\s-+\\[\\)\\([ Xx-]\\)\\(\\]\\s-+.*\\)$"))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end)))
        (goto-char (point-min))
        (forward-line (1- line-num))
        ;; If line numbers shifted (e.g. due to drawer insertion), search within node body
        (unless (and (>= (point) beg) (< (point) body-end) (looking-at checkbox-re))
          (let ((best-pos nil)
                (best-dist most-positive-fixnum))
            (save-excursion
              (goto-char beg)
              (while (re-search-forward checkbox-re body-end t)
                (let* ((cand-pos (match-beginning 0))
                       (cand-line (line-number-at-pos cand-pos))
                       (dist (abs (- cand-line line-num))))
                  (when (< dist best-dist)
                    (setq best-dist dist
                          best-pos cand-pos)))))
            (when best-pos
              (goto-char best-pos))))
        (when (looking-at checkbox-re)
          (let ((box-char (cond
                           ((equal new-state "checked") "X")
                           ((equal new-state "partial") "-")
                           (t " "))))
            (replace-match box-char t t nil 2))
          (org-update-checkbox-count-maybe)))
      (goto-char (cdr loc))
      (org-writenotes--node-id-at-point t)
      (save-buffer)
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--locate-checklist-line (beg body-end line-num)
  "Locate the checklist item line near LINE-NUM within BEG..BODY-END."
  (let ((checkbox-re "^\\(\\s-*\\)\\([-+*]\\)\\(\\s-+\\[\\)\\([ Xx-]\\)\\(\\]\\s-+\\)\\(.*\\)$"))
    (goto-char (point-min))
    (forward-line (1- line-num))
    (unless (and (>= (point) beg) (< (point) body-end) (looking-at checkbox-re))
      (let ((best-pos nil)
            (best-dist most-positive-fixnum))
        (save-excursion
          (goto-char beg)
          (while (re-search-forward checkbox-re body-end t)
            (let* ((cand-pos (match-beginning 0))
                   (cand-line (line-number-at-pos cand-pos))
                   (dist (abs (- cand-line line-num))))
              (when (< dist best-dist)
                (setq best-dist dist
                      best-pos cand-pos)))))
        (when best-pos
          (goto-char best-pos))))
    (looking-at checkbox-re)))

(defun org-writenotes--handle-update-checklist-item (params)
  "Update the text, state, indentation or order of the checklist item in PARAMS.
Supports:
- `text': new item text
- `state': \"checked\" | \"unchecked\" | \"partial\"
- `action': \"indent\" | \"outdent\" | \"moveUp\" | \"moveDown\"."
  (let* ((node-id (alist-get 'nodeId params))
         (line-num (alist-get 'line params))
         (new-text (alist-get 'text params))
         (new-state (alist-get 'state params))
         (action (alist-get 'action params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end)))
        (when (org-writenotes--locate-checklist-line beg body-end (or line-num 1))
          (when new-state
            (let ((box-char (cond
                             ((equal new-state "checked") "X")
                             ((equal new-state "partial") "-")
                             (t " "))))
              (replace-match box-char t t nil 4)))
          (when new-text
            (org-writenotes--locate-checklist-line beg body-end (line-number-at-pos))
            (replace-match new-text t t nil 6))
          (pcase action
            ("indent"
             (beginning-of-line)
             (insert "  "))
            ("outdent"
             (beginning-of-line)
             (when (looking-at "^  ")
               (delete-char 2)))
            ("moveUp"
             (ignore-errors (org-move-item-up)))
            ("moveDown"
             (ignore-errors (org-move-item-down))))
          (org-update-checkbox-count-maybe)))
      (goto-char (cdr loc))
      (org-writenotes--node-id-at-point t)
      (save-buffer)
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-delete-checklist-item (params)
  "Delete a checklist item at `line' in the Org node specified by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (line-num (alist-get 'line params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end)))
        (when (org-writenotes--locate-checklist-line beg body-end (or line-num 1))
          (delete-region (line-beginning-position)
                         (min (point-max) (1+ (line-end-position))))
          (org-update-checkbox-count-maybe)))
      (goto-char (cdr loc))
      (org-writenotes--node-id-at-point t)
      (save-buffer)
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-execute-code-block (params)
  "Execute the Org Babel source block at `startLine' in the node named by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (start-line (alist-get 'startLine params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end))
             (case-fold-search t))
        (goto-char (point-min))
        (when (and (integerp start-line) (> start-line 0))
          (forward-line (1- start-line)))
        (unless (and (>= (point) beg) (< (point) body-end)
                     (looking-at-p "^\\s-*#\\+BEGIN_SRC\\b"))
          (goto-char beg)
          (re-search-forward "^\\s-*#\\+BEGIN_SRC\\b" body-end t))
        (beginning-of-line)
        (when (looking-at-p "^\\s-*#\\+BEGIN_SRC\\b")
          ;; Honor `org-confirm-babel-evaluate': a remote client must not run
          ;; code the user has not approved in Emacs.
          (condition-case err
              (org-babel-execute-src-block)
            (quit
             (let ((inhibit-quit t))
               (setq quit-flag nil)
               (org-writenotes--rpc-error org-writenotes-rpc-cancelled
                                          "Cancelled in Emacs")))
            (error
             (save-excursion
               (when (re-search-forward "^\\s-*#\\+END_SRC\\b" body-end t)
                 (end-of-line)
                 (insert (format "\n#+RESULTS:\n: Error: %s" (error-message-string err)))))))
          (save-buffer)))
      (goto-char (cdr loc))
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-update-table-cell (params)
  "Update a cell `(row, col)' in the Org table starting at `startLine' in PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (start-line (alist-get 'startLine params))
         (row-idx (or (alist-get 'row params) 0))
         (col-idx (or (alist-get 'col params) 0))
         (new-val (or (alist-get 'value params) ""))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end)))
        (goto-char (point-min))
        (when (and (integerp start-line) (> start-line 0))
          (forward-line (1- start-line)))
        (unless (and (>= (point) beg) (< (point) body-end)
                     (looking-at-p "^\\s-*|"))
          (goto-char beg)
          (re-search-forward "^\\s-*|" body-end t))
        (beginning-of-line)
        (let ((cur-data-row 0)
              (updated nil))
          (while (and (not updated)
                      (< (point) body-end)
                      (looking-at "^\\s-*|\\(.*\\)|\\s-*$"))
            (let ((inner (match-string-no-properties 1)))
              (unless (string-match-p "^[-+]+$" (string-trim inner))
                (if (= cur-data-row row-idx)
                    (let* ((cells (mapcar #'string-trim (split-string inner "|"))))
                      (while (<= (length cells) col-idx)
                        (setq cells (append cells (list ""))))
                      (setf (nth col-idx cells) (string-trim new-val))
                      (delete-region (line-beginning-position) (line-end-position))
                      (insert (concat "| " (mapconcat #'identity cells " | ") " |"))
                      (ignore-errors (org-table-align))
                      (setq updated t))
                  (setq cur-data-row (1+ cur-data-row)))))
            (unless updated
              (unless (zerop (forward-line 1))
                (goto-char body-end))))))
      (goto-char (cdr loc))
      (org-writenotes--node-id-at-point t)
      (save-buffer)
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-clock-in (params)
  "Start `org-clock-in' on the Org node specified by PARAMS.
If PARAMS includes a non-empty `effort' string, set the `Effort'
property first."
  (let* ((node-id (alist-get 'nodeId params))
         (effort (alist-get 'effort params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (when (and (stringp effort) (not (string-empty-p (string-trim effort))))
        (org-entry-put (point) "Effort" (string-trim effort)))
      (ignore-errors
        (require 'org-clock)
        (org-clock-in))
      (save-buffer)
      (goto-char (cdr loc))
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-clock-out (params)
  "Stop `org-clock-out' on the active clock or the node specified by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (ignore-errors
        (require 'org-clock)
        (when (and (fboundp 'org-clocking-p) (org-clocking-p))
          (org-clock-out)))
      (save-buffer)
      (goto-char (cdr loc))
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-insert-ocr-text (params)
  "Insert converted handwriting OCR text into the Org node specified by PARAMS.
Supports `mode' (\"paragraph\" or \"checklist\"), `text', and optional `fileName'."
  (let* ((node-id (alist-get 'nodeId params))
         (text (string-trim (or (alist-get 'text params) "")))
         (mode (or (alist-get 'mode params) "paragraph"))
         (filename (alist-get 'fileName params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (unwind-protect
        (progn
          (when (string-empty-p text)
            (error "OCR text is empty"))
          (let ((formatted
                 (if (equal mode "checklist")
                     (mapconcat (lambda (ln)
                                  (let ((clean (replace-regexp-in-string "^[-+*]\\s-*\\(\\[[ Xx-]\\]\\s-*\\)?" "" (string-trim ln))))
                                    (format "- [ ] %s" clean)))
                                (split-string text "\n" t)
                                "\n")
                   text)))
            (with-current-buffer (car loc)
              (save-restriction
                (widen)
                (save-excursion
                  (goto-char (cdr loc))
                  (org-back-to-heading t)
                  (let* ((beg (point))
                         (sub-end (save-excursion (org-end-of-subtree t t) (point)))
                         (body-end (org-writenotes--body-end-pos beg sub-end))
                         (inserted nil))
                    (when (and filename (stringp filename) (not (string-empty-p filename)))
                      (let ((bare (file-name-nondirectory filename)))
                        (goto-char beg)
                        (when (re-search-forward
                               (format "\\[\\[\\(?:file:\\|attachment:\\)?[^]\n]*?%s\\(?:\\]\\[[^]\n]*\\)?\\]\\]"
                                       (regexp-quote bare))
                               body-end t)
                          (end-of-line)
                          ;; Skip past any :WRITENOTES_OCR: drawer if present
                          (when (save-excursion
                                  (forward-line 1)
                                  (looking-at "^\\s-*:WRITENOTES_OCR:\\s-*\n\\(?:.*\n\\)*?\\s-*:END:\\s-*$"))
                            (forward-line 1)
                            (re-search-forward "^\\s-*:END:\\s-*$" body-end t))
                          (end-of-line)
                          (insert (format "\n\n%s\n" formatted))
                          (setq inserted t))))
                    (unless inserted
                      (goto-char body-end)
                      (skip-chars-backward " \t\n" beg)
                      (insert (format "\n\n%s\n" formatted)))
                    (goto-char (cdr loc))
                    (org-writenotes--node-id-at-point t)
                    (save-buffer))
                  (goto-char (cdr loc))
                  (let ((snapshot (org-writenotes--parse-subtree-at-point)))
                    (unless org-writenotes--in-rpc-client
                      (org-writenotes--broadcast-notification "emacs.focusNode" snapshot))
                    snapshot))))))
      (org-writenotes--release-loc loc))))

(defun org-writenotes--extract-ocr-drawer-after-link (link-end)
  "Extract trimmed `:WRITENOTES_OCR:' text immediately following LINK-END."
  (save-excursion
    (goto-char link-end)
    (skip-chars-forward " \t")
    (when (eolp)
      (forward-line 1)
      (while (and (not (eobp)) (looking-at-p "^[ \t]*$"))
        (forward-line 1))
      (when (looking-at "^[ \t]*:WRITENOTES_OCR:[ \t]*\n")
        (let ((content-beg (match-end 0)))
          (when (re-search-forward "^[ \t]*:END:[ \t]*$" nil t)
            (string-trim
             (buffer-substring-no-properties
              content-beg (match-beginning 0)))))))))

(defun org-writenotes--handle-list-gallery (params)
  "List `.svgz' sketches with metadata from Org buffers and the image directory.
When `omitBytes' in PARAMS is truthy, `:svgzBase64' is returned as an empty
string so gallery enumeration stays lightweight."
  (let* ((omit-bytes (org-writenotes--json-truthy-p (alist-get 'omitBytes params)))
         (ref-map (make-hash-table :test 'equal))
         (items nil))
    ;; Scan open Org buffers for sketch links -> parent node + OCR metadata (read-only)
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and (derived-mode-p 'org-mode) (buffer-file-name))
          (let ((bfile (buffer-file-name)))
            (save-excursion
              (save-restriction
                (widen)
                (goto-char (point-min))
                (while (re-search-forward
                        "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]"
                        nil t)
                  (let* ((link-end (match-end 0))
                         (rel (match-string-no-properties 1))
                         (fname (file-name-nondirectory rel))
                         (ocr (org-writenotes--extract-ocr-drawer-after-link link-end)))
                    (save-excursion
                      (when (ignore-errors (org-back-to-heading t))
                        (let ((nid (org-writenotes--node-id-at-point nil))
                              (title (or (nth 4 (org-heading-components)) "Untitled")))
                          (puthash fname
                                   (list :nodeId nid
                                         :nodeTitle title
                                         :orgFile bfile
                                         :ocrText (or ocr ""))
                                   ref-map))))))))))))
    ;; Collect all .svgz files from image directory (without creating missing dir)
    (let* ((img-dir (org-writenotes--resolve-image-dir nil t))
           (svgz-files (when (file-directory-p img-dir)
                         (directory-files img-dir t "\\.svgz\\'" t)))
           ;; Decorate-sort-undecorate by mtime (newest first)
           (decorated (mapcar (lambda (f)
                                (cons (file-attribute-modification-time (file-attributes f)) f))
                              svgz-files))
           (sorted (sort decorated (lambda (a b) (time-less-p (car b) (car a))))))
      (dolist (entry sorted)
        (let* ((mtime-val (car entry))
               (abs-path (expand-file-name (cdr entry)))
               (fname (file-name-nondirectory abs-path))
               (ref (gethash fname ref-map))
               (cached (org-writenotes--svgz-cache-get abs-path))
               (pair (unless cached
                       (ignore-errors (org-writenotes--read-and-repair-svgz abs-path))))
               (meta (if cached
                         (nth 1 cached)
                       (org-writenotes--extract-svg-meta (cdr pair))))
               (b64 (cond
                     (omit-bytes "")
                     (cached (nth 2 cached))
                     ((car pair) (base64-encode-string (car pair) t))
                     (t nil)))
               (etag (if cached
                         (nth 3 cached)
                       (when (car pair) (secure-hash 'sha1 (car pair)))))
               (_ (when (and (not omit-bytes) (not cached) b64)
                    (org-writenotes--svgz-cache-put abs-path meta b64 etag)))
               (mtime (format-time-string "%Y-%m-%d %H:%M" mtime-val)))
          (push `(:fileName ,fname
                  :filePath ,abs-path
                  :nodeId ,(or (plist-get ref :nodeId) :null)
                  :nodeTitle ,(or (plist-get ref :nodeTitle) "Unlinked Sketch")
                  :orgFile ,(or (plist-get ref :orgFile) :null)
                  :ocrText ,(or (plist-get ref :ocrText) "")
                  :etag ,(or etag :null)
                  :modifiedTime ,mtime
                  :width ,(nth 0 meta)
                  :height ,(nth 1 meta)
                  :svgzBase64 ,(if omit-bytes "" (or b64 :null)))
                items)))
      `(:sketches ,(vconcat (nreverse items))))))

(defun org-writenotes--handle-add-checklist-item (params)
  "Append a new `- [ ]' checklist item to the node specified by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (text (or (alist-get 'text params) "New item"))
         (after-line (alist-get 'afterLine params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end)))
        (cond
         ((and (integerp after-line) (> after-line 0))
          (goto-char (point-min))
          (forward-line (1- after-line))
          (goto-char (min body-end (line-end-position)))
          (insert (format "\n- [ ] %s" text)))
         ((re-search-forward "^\\s-*[-+*]\\s-+\\[[ Xx-]\\].*$" body-end t)
          (while (and (< (point) body-end)
                      (save-excursion
                        (forward-line 1)
                        (and (< (point) body-end)
                             (looking-at-p "^\\s-*[-+*]\\s-+\\[[ Xx-]\\]"))))
            (forward-line 1))
          (end-of-line)
          (insert (format "\n- [ ] %s" text)))
         (t
          (org-writenotes--goto-body-start beg body-end)
          (unless (bolp) (insert "\n"))
          (insert (format "- [ ] %s\n" text))))
        (org-update-checkbox-count-maybe)
        (goto-char (cdr loc))
        (org-writenotes--node-id-at-point t)
        (save-buffer))
      (goto-char (cdr loc))
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-update-header (params)
  "Update the TODO, priority, title, tags, schedule or deadline named in PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (has-todo (assq 'todoKeyword params))
         (todo (alist-get 'todoKeyword params))
         (has-prio (assq 'priority params))
         (prio (alist-get 'priority params))
         (title (alist-get 'title params))
         (has-tags (assq 'tags params))
         (tags (alist-get 'tags params))
         (has-sched (assq 'scheduled params))
         (sched (alist-get 'scheduled params))
         (has-deadl (assq 'deadline params))
         (deadl (alist-get 'deadline params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (when has-todo
        (if (or (null todo) (eq todo :null)
                (and (stringp todo) (string-empty-p (string-trim todo))))
            (org-todo 'none)
          (org-todo todo)))
      (when has-prio
        (if (or (null prio) (eq prio :null)
                (and (stringp prio) (string-empty-p (string-trim prio))))
            (org-priority 'remove)
          (when (and (stringp prio) (> (length prio) 0))
            (org-priority (aref prio 0)))))
      (when title
        (org-edit-headline title))
      (when has-tags
        (if (or (null tags) (eq tags :null))
            (org-set-tags nil)
          (org-set-tags (append tags nil))))
      (when has-sched
        (if (or (null sched) (eq sched :null) (and (stringp sched) (string-empty-p (string-trim sched))))
            (ignore-errors (org-schedule '(4)))
          (ignore-errors (org-schedule nil sched))))
      (when has-deadl
        (if (or (null deadl) (eq deadl :null) (and (stringp deadl) (string-empty-p (string-trim deadl))))
            (ignore-errors (org-deadline '(4)))
          (ignore-errors (org-deadline nil deadl))))
      (goto-char (cdr loc))
      (org-writenotes--node-id-at-point t)
      (save-buffer)
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-update-paragraph (params)
  "Replace the paragraph at `startLine' in the Org node named by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (start-line (alist-get 'startLine params))
         (end-line (alist-get 'endLine params))
         (old-text (alist-get 'oldText params))
         (new-text (alist-get 'text params))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (org-writenotes--with-node loc
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end))
             (body-start (save-excursion
                           (org-writenotes--goto-body-start beg body-end)
                           (point))))
        (cond
         ((and old-text (not (string-empty-p old-text))
               (save-excursion
                 (goto-char body-start)
                 (search-forward old-text body-end t)))
          (goto-char body-start)
          (when (search-forward old-text body-end t)
            (replace-match (or new-text "") t t)))
         ((and (integerp start-line) (> start-line 0)
               (integerp end-line) (>= end-line start-line))
          (goto-char (point-min))
          (forward-line (1- start-line))
          (let* ((line-beg (max body-start (min body-end (line-beginning-position))))
                 (raw-end (save-excursion
                            (goto-char (point-min))
                            (forward-line (1- end-line))
                            (line-end-position)))
                 (line-end (max line-beg (min body-end raw-end))))
            (delete-region line-beg line-end)
            (goto-char line-beg)
            (insert (or new-text ""))))
         ((and (integerp start-line) (> start-line 0))
          (goto-char (point-min))
          (forward-line (1- start-line))
          (let* ((line-beg (max body-start (min body-end (line-beginning-position))))
                 (line-end (max line-beg (min body-end (line-end-position)))))
            (delete-region line-beg line-end)
            (goto-char line-beg)
            (insert (or new-text "")))))
        (goto-char (cdr loc))
        (org-writenotes--node-id-at-point t)
        (save-buffer))
      (goto-char (cdr loc))
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--insert-body-block (node-id after-line formatted &optional update-checkboxes)
  "Insert FORMATTED block text into NODE-ID after AFTER-LINE (or at body end).
When UPDATE-CHECKBOXES is non-nil, refresh Org checkbox statistics cookies.
Return the updated `OrgNodeSnapshot' plist."
  (let ((loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (let ((snapshot
           (org-writenotes--with-node loc
             (org-back-to-heading t)
             (let* ((beg (point))
                    (sub-end (save-excursion (org-end-of-subtree t t) (point-marker)))
                    (body-end (copy-marker
                               (org-writenotes--body-end-pos
                                beg (marker-position sub-end)))))
               (unwind-protect
                   (let ((body-start (save-excursion
                                       (org-writenotes--goto-body-start
                                        beg (marker-position body-end))
                                       (point))))
                     (cond
                      ((and (integerp after-line) (<= after-line 0))
                       (goto-char body-start)
                       (unless (bolp) (insert "\n"))
                       (insert (format "%s\n\n" formatted)))
                      ((and (integerp after-line) (> after-line 0))
                       (goto-char (point-min))
                       (forward-line (1- after-line))
                       (let* ((line-end (min (marker-position body-end)
                                             (line-end-position)))
                              (ins-pos (max body-start line-end)))
                         (goto-char ins-pos)
                         (if (and (= ins-pos body-start) (bolp))
                             (insert (format "%s\n\n" formatted))
                           (insert (format "\n\n%s\n\n" formatted)))))
                      (t
                       (goto-char (marker-position body-end))
                       (skip-chars-backward " \t\n" body-start)
                       (if (<= (point) body-start)
                           (progn
                             (goto-char body-start)
                             (unless (bolp) (insert "\n"))
                             (insert (format "%s\n\n" formatted)))
                         (insert (format "\n\n%s\n" formatted)))))
                     (save-excursion
                       (goto-char body-start)
                       (while (re-search-forward "\n\\{3,\\}" (marker-position body-end) t)
                         (replace-match "\n\n" nil nil)))
                     (when update-checkboxes
                       (goto-char beg)
                       (ignore-errors (org-update-checkbox-count-maybe)))
                     (goto-char (cdr loc))
                     (org-writenotes--node-id-at-point t)
                     (save-buffer))
                 (set-marker sub-end nil)
                 (set-marker body-end nil)))
             (goto-char (cdr loc))
             (org-writenotes--parse-subtree-at-point))))
      (unless org-writenotes--in-rpc-client
        (org-writenotes--broadcast-to-node-peers
         "emacs.nodeModified" snapshot (plist-get snapshot :nodeId)))
      snapshot)))

(defun org-writenotes--handle-insert-paragraph (params)
  "Insert a new paragraph block into the Org node named by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (after-line (alist-get 'afterLine params))
         (raw-text (alist-get 'text params))
         (text (if (and (stringp raw-text)
                        (not (string-empty-p (string-trim raw-text))))
                   (string-trim-right raw-text)
                 "New paragraph")))
    (org-writenotes--insert-body-block node-id after-line text nil)))

(defun org-writenotes--handle-insert-checklist (params)
  "Insert a new `- [ ]' checklist block into the Org node named by PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (after-line (alist-get 'afterLine params))
         (raw-text (or (alist-get 'text params) ""))
         (lines (split-string raw-text "\n" t))
         (formatted
          (if (null lines)
              "- [ ] New item"
            (mapconcat
             (lambda (ln)
               (let ((clean (replace-regexp-in-string
                             "^\\s-*[-+*]\\s-+\\(?:\\[[ Xx-]\\]\\s-*\\)?"
                             "" (string-trim ln))))
                 (format "- [ ] %s" (if (string-empty-p clean) "New item" clean))))
             lines
             "\n"))))
    (org-writenotes--insert-body-block node-id after-line formatted t)))

(defun org-writenotes--handle-set-property (params)
  "Set an Org `:PROPERTIES:' drawer key-value pair on the node in PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (key (alist-get 'key params))
         (val (alist-get 'value params))
         (loc (org-writenotes--locate-node node-id)))
    (unless (and loc key)
      (org-writenotes--release-loc loc)
      (error "Missing node or key for node.setProperty"))
    (org-writenotes--with-node loc
      (org-set-property key (or val ""))
      (org-writenotes--node-id-at-point t)
      (save-buffer)
      (org-writenotes--parse-subtree-at-point))))

(defun org-writenotes--handle-insert-ink-block (params)
  "Create a `.svgz' file in the common directory and link it into the Org node.
PARAMS is the RPC parameter alist.  Supports positioning via:
- `afterLine' (0 for top of node body, or the line number after a block or
  checklist item)
- `splitStartLine' + `splitEndLine' + `textBefore' + `textAfter' (to split a
  paragraph at the cursor)
- optional `fileName' (sanitized `.svgz'/`.svg' basename) for sketches created
  offline."
  (let* ((node-id (alist-get 'nodeId params))
         (w (or (alist-get 'width params) org-writenotes-default-canvas-width))
         (h (or (alist-get 'height params) org-writenotes-default-canvas-height))
         (xr (or (alist-get 'xRuling params) 40))
         (yr (or (alist-get 'yRuling params) 40))
         (after-line (alist-get 'afterLine params))
         (split-start (alist-get 'splitStartLine params))
         (split-end (alist-get 'splitEndLine params))
         (text-before (alist-get 'textBefore params))
         (text-after (alist-get 'textAfter params))
         (req-filename (alist-get 'fileName params))
         (clean-req-filename
          (when (and (stringp req-filename) (not (string-empty-p req-filename)))
            (let ((base (file-name-nondirectory req-filename)))
              (when (and (not (string-empty-p base))
                         (not (string-match-p "[/\\\\]" base))
                         (not (string-match-p "\\.\\." base))
                         (string-match-p "\\.svgz?\\'" (downcase base)))
                base))))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (unwind-protect
        (let ((snapshot
               (with-current-buffer (car loc)
                 (save-restriction
                   (widen)
                   (save-excursion
                     (let* ((marker-pos (cdr loc))
                            (abs-path nil))
                       (save-excursion
                         (goto-char marker-pos)
                         (org-back-to-heading t)
                         (let* ((beg (point))
                                (org-file (or (buffer-file-name) default-directory))
                                (title (or (nth 4 (org-heading-components)) "note"))
                                (slug (org-writenotes--slugify title))
                                (timestamp (format-time-string "%Y%m%d-%H%M%S"))
                                (filename (or clean-req-filename (format "%s-%s.svgz" slug timestamp)))
                                (img-dir (org-writenotes--resolve-image-dir org-file))
                                (path (expand-file-name filename img-dir))
                                (link-str (org-writenotes--format-file-link org-file filename))
                                (sub-end (save-excursion (org-end-of-subtree t t) (point-marker)))
                                (body-end (copy-marker (org-writenotes--body-end-pos beg (marker-position sub-end)))))
                           (unwind-protect
                               (progn
                                 (setq abs-path path)
                                 (org-writenotes--create-blank-svgz path w h xr yr)
                                 (cond
                                  ;; 1. Split a paragraph at a specific text cursor position
                                  ((and (integerp split-start) (> split-start 0))
                                   (let* ((bend (marker-position body-end))
                                          (body-start (save-excursion
                                                        (org-writenotes--goto-body-start beg bend)
                                                        (point)))
                                          (end-ln (if (and (integerp split-end) (>= split-end split-start))
                                                      split-end
                                                    split-start))
                                          (before-clean (string-trim-right (or text-before "")))
                                          (after-clean (string-trim-left (or text-after "")))
                                          (replacement
                                           (cond
                                            ((and (not (string-empty-p before-clean))
                                                  (not (string-empty-p after-clean)))
                                             (format "%s\n\n%s\n\n%s" before-clean link-str after-clean))
                                            ((not (string-empty-p before-clean))
                                             (format "%s\n\n%s" before-clean link-str))
                                            ((not (string-empty-p after-clean))
                                             (format "%s\n\n%s" link-str after-clean))
                                            (t link-str))))
                                     (goto-char (point-min))
                                     (forward-line (1- split-start))
                                     (let* ((reg-beg (max body-start (min bend (line-beginning-position))))
                                            (raw-end (save-excursion
                                                       (goto-char (point-min))
                                                       (forward-line (1- end-ln))
                                                       (line-end-position)))
                                            (reg-end (max reg-beg (min bend raw-end))))
                                       (delete-region reg-beg reg-end)
                                       (goto-char reg-beg)
                                       (insert replacement))))

                                  ;; 2. Insert at top of node body (after heading + drawers)
                                  ((and (integerp after-line) (<= after-line 0))
                                   (org-writenotes--goto-body-start beg (marker-position body-end))
                                   (unless (bolp) (insert "\n"))
                                   (insert (format "%s\n\n" link-str)))

                                  ;; 3. Insert after a specific line (after a checklist item, checklist, paragraph, or sketch)
                                  ((and (integerp after-line) (> after-line 0))
                                   (let ((body-start (save-excursion
                                                       (org-writenotes--goto-body-start beg (marker-position body-end))
                                                       (point))))
                                     (goto-char (point-min))
                                     (forward-line (1- after-line))
                                     (let* ((line-end (min (marker-position body-end) (line-end-position)))
                                            (ins-pos (max body-start line-end)))
                                       (goto-char ins-pos)
                                       (unless (bolp) (insert "\n"))
                                       (insert (format "%s\n\n" link-str)))))

                                  ;; 4. Default: append at the end of the node body (before any child headings)
                                  (t
                                   (let ((body-start (save-excursion
                                                       (org-writenotes--goto-body-start beg (marker-position body-end))
                                                       (point))))
                                     (goto-char (marker-position body-end))
                                     (skip-chars-backward " \t\n" body-start)
                                     (if (<= (point) body-start)
                                         (progn
                                           (goto-char body-start)
                                           (unless (bolp) (insert "\n"))
                                           (insert (format "%s\n\n" link-str)))
                                       (insert (format "\n\n%s\n" link-str))))))
                                 (goto-char marker-pos)
                                 (org-writenotes--node-id-at-point t)
                                 (save-buffer)
                                 (org-writenotes--refresh-inline-image abs-path))
                             (set-marker sub-end nil)
                             (set-marker body-end nil))))
                       (goto-char marker-pos)
                       (org-back-to-heading t)
                       (org-writenotes--parse-subtree-at-point)))))))
          (setq org-writenotes--active-node-id (plist-get snapshot :nodeId))
          (unless org-writenotes--in-rpc-client
            (org-writenotes--broadcast-notification "emacs.focusNode" snapshot))
          snapshot)
      (org-writenotes--release-loc loc))))

(defun org-writenotes--canonical-dir (dir)
  "Return canonical directory path with trailing slash for DIR, or nil."
  (when (and (stringp dir) (not (string-empty-p dir)))
    (let* ((exp (directory-file-name (expand-file-name dir)))
           (resolved
            (if (file-exists-p exp)
                (file-truename exp)
              (let ((parent (file-name-directory exp))
                    (leaf (file-name-nondirectory exp)))
                (expand-file-name
                 leaf
                 (if (and parent (file-exists-p parent))
                     (file-truename parent)
                   parent))))))
      (file-name-as-directory resolved))))

(defun org-writenotes--allowed-sketch-delete-path-p (path org-file img-dir)
  "Return non-nil if PATH is a `.svgz' file confined to IMG-DIR or ORG-FILE's dir."
  (when (and (stringp path)
             (not (string-empty-p (file-name-nondirectory path)))
             (string-match-p "\\.svgz\\'" (downcase (file-name-nondirectory path))))
    (let* ((exp-path (expand-file-name path))
           (lex-parent (org-writenotes--canonical-dir
                        (file-name-directory exp-path)))
           (true-parent (when (file-exists-p exp-path)
                          (file-name-as-directory
                           (file-name-directory (file-truename exp-path)))))
           (allowed-img (org-writenotes--canonical-dir img-dir))
           (allowed-org (when org-file
                          (org-writenotes--canonical-dir
                           (file-name-directory (expand-file-name org-file))))))
      (and lex-parent
           (or (and allowed-img (equal lex-parent allowed-img))
               (and allowed-org (equal lex-parent allowed-org)))
           (or (null true-parent)
               (and allowed-img (equal true-parent allowed-img))
               (and allowed-org (equal true-parent allowed-org)))))))

(defun org-writenotes--handle-delete-ink-block (params)
  "Delete an `.svgz' handwritten ink block from the Org node specified by PARAMS.
PARAMS contains:
- `nodeId': Org ID of the node
- `fileName': The file name of the `.svgz' drawing
  (e.g. \"heading-timestamp.svgz\")
- `linkText': Optional exact link string originally extracted from buffer
- `deleteFile': Non-nil (default t) to delete the physical file on disk."
  (let* ((node-id (alist-get 'nodeId params))
         (filename (alist-get 'fileName params))
         (bare-filename (org-writenotes--require-svgz-filename
                         filename "node.deleteInkBlock"))
         (_ (unless (equal filename bare-filename)
              (org-writenotes--rpc-invalid-params
               "fileName for node.deleteInkBlock must be a bare .svgz name: %s"
               filename)))
         (link-text (alist-get 'linkText params))
         (delete-file-p (if (null (assq 'deleteFile params))
                            t
                          (org-writenotes--json-truthy-p (alist-get 'deleteFile params))))
         (loc (org-writenotes--locate-node node-id)))
    (unless loc
      (error "Node not found: %s" node-id))
    (unwind-protect
        (let ((snapshot
               (with-current-buffer (car loc)
                 (save-restriction
                   (widen)
                   (save-excursion
                     (save-excursion
                       (goto-char (cdr loc))
                       (org-back-to-heading t)
                       (let* ((beg (point))
                              (org-file (buffer-file-name))
                              (img-dir (org-writenotes--resolve-image-dir org-file))
                              (sub-end (save-excursion (org-end-of-subtree t t) (point-marker)))
                              (found nil)
                              (deleted-disk-path nil))
                         ;; Validate explicit linkText if supplied so traversal links are rejected
                         (when (and (stringp link-text) (not (string-empty-p link-text)))
                           (save-match-data
                             (if (string-match "\\`\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]\\'" link-text)
                                 (let* ((lt-raw (match-string 1 link-text))
                                        (lt-clean (if (fboundp 'url-unhex-string)
                                                      (url-unhex-string lt-raw)
                                                    lt-raw))
                                        (lt-cand (if org-file
                                                     (expand-file-name
                                                      lt-clean
                                                      (file-name-directory (expand-file-name org-file)))
                                                   (expand-file-name lt-clean img-dir))))
                                   (unless (org-writenotes--allowed-sketch-delete-path-p
                                            lt-cand org-file img-dir)
                                     (org-writenotes--rpc-invalid-params
                                      "linkText resolves outside allowed sketch directories: %s"
                                      link-text)))
                               (org-writenotes--rpc-invalid-params
                                "Invalid linkText for node.deleteInkBlock: %s"
                                link-text))))
                         (unwind-protect
                             (progn
                               ;; 1. Search for link in the subtree
                               ;; Priority 1: Exact linkText if provided
                               (goto-char beg)
                               (if (and link-text
                                        (stringp link-text)
                                        (not (string-empty-p link-text))
                                        (search-forward link-text sub-end t))
                                   (setq found t)
                                 ;; Priority 2: Flexible search matching any Org link containing bare-filename
                                 (goto-char beg)
                                 (let* ((encoded-name (if (fboundp 'url-hexify-string)
                                                          (url-hexify-string bare-filename)
                                                        bare-filename))
                                        (name-pat (if (string= encoded-name bare-filename)
                                                      (regexp-quote bare-filename)
                                                    (format "%s\\|%s"
                                                            (regexp-quote bare-filename)
                                                            (regexp-quote encoded-name))))
                                        (link-regex (format "\\[\\[\\(?:[^]\n]*?\\)?%s\\(?:\\]\\[[^]\n]*\\)?\\]\\]"
                                                            name-pat)))
                                   (when (re-search-forward link-regex sub-end t)
                                     (setq found t))))

                               (unless found
                                 ;; If link was already deleted from buffer (e.g. earlier edit or offline queue retry),
                                 ;; ensure disk file is removed if confined to img-dir or org-file dir.
                                 (let* ((cand-base (when org-file
                                                     (expand-file-name bare-filename (file-name-directory (expand-file-name org-file)))))
                                        (cand-img (when img-dir
                                                    (expand-file-name bare-filename img-dir)))
                                        (chosen (cond
                                                 ((and cand-base (file-exists-p cand-base)
                                                       (org-writenotes--allowed-sketch-delete-path-p cand-base org-file img-dir))
                                                  cand-base)
                                                 ((and cand-img (file-exists-p cand-img)
                                                       (org-writenotes--allowed-sketch-delete-path-p cand-img org-file img-dir))
                                                  cand-img)
                                                 ((and cand-img
                                                       (org-writenotes--allowed-sketch-delete-path-p cand-img org-file img-dir))
                                                  cand-img)
                                                 ((and cand-base
                                                       (org-writenotes--allowed-sketch-delete-path-p cand-base org-file img-dir))
                                                  cand-base))))
                                   (setq deleted-disk-path chosen)))

                               (when found
                                 ;; 2. Match bounds and delete from Org buffer
                                 (let* ((link-beg (match-beginning 0))
                                        (link-end (match-end 0))
                                        (matched-str (buffer-substring-no-properties link-beg link-end))
                                        (line-beg (line-beginning-position))
                                        (line-end (line-end-position))
                                        (line-str (string-trim (buffer-substring-no-properties line-beg line-end)))
                                        (raw-target
                                         (save-match-data
                                           (if (string-match "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" matched-str)
                                               (match-string 1 matched-str)
                                             bare-filename)))
                                        (clean-target (if (and raw-target (fboundp 'url-unhex-string))
                                                          (url-unhex-string raw-target)
                                                        (or raw-target bare-filename)))
                                        (cand-base (when org-file
                                                     (expand-file-name clean-target (file-name-directory (expand-file-name org-file)))))
                                        (cand-base-ok (org-writenotes--allowed-sketch-delete-path-p
                                                       cand-base org-file img-dir))
                                        (cand-img (when img-dir
                                                    (expand-file-name (file-name-nondirectory clean-target) img-dir)))
                                        (cand-img-ok (org-writenotes--allowed-sketch-delete-path-p
                                                      cand-img org-file img-dir)))
                                   ;; Refuse path traversal targets resolved from matched buffer links
                                   (when (and cand-base (not cand-base-ok)
                                              (not (equal clean-target bare-filename)))
                                     (org-writenotes--rpc-invalid-params
                                      "Sketch link resolves outside allowed directories: %s"
                                      clean-target))

                                   ;; Resolve confined physical file path on disk
                                   (setq deleted-disk-path
                                         (cond
                                          ((and cand-base-ok (file-exists-p cand-base)) cand-base)
                                          ((and cand-img-ok (file-exists-p cand-img)) cand-img)
                                          (cand-img-ok cand-img)
                                          (cand-base-ok cand-base)))

                                   ;; Delete line or inline region
                                   (if (string= line-str (string-trim matched-str))
                                       (delete-region line-beg (min (point-max) (1+ line-end)))
                                     (delete-region link-beg link-end))

                                   ;; Remove any immediately following :WRITENOTES_OCR: drawer or OCR heading
                                   (org-writenotes--remove-associated-ocr-at-point bare-filename)

                                   ;; Clean up excessive blank lines within this subtree
                                   (save-excursion
                                     (goto-char beg)
                                     (let ((lim (save-excursion (org-end-of-subtree t t) (point-marker))))
                                       (unwind-protect
                                           (while (re-search-forward "\n\\{3,\\}" lim t)
                                             (replace-match "\n\n" nil nil))
                                         (set-marker lim nil))))))

                               ;; 3. Delete physical file on disk only if strictly confined and .svgz
                               (when (and delete-file-p
                                          deleted-disk-path
                                          (org-writenotes--allowed-sketch-delete-path-p
                                           deleted-disk-path org-file img-dir)
                                          (file-exists-p deleted-disk-path))
                                 (ignore-errors (delete-file deleted-disk-path)))

                               ;; 4. Save Org buffer and refresh image display
                               (save-buffer)
                               (when deleted-disk-path
                                 (org-writenotes--refresh-inline-image deleted-disk-path)))
                           (set-marker sub-end nil))))
                     (goto-char (cdr loc))
                     (org-writenotes--parse-subtree-at-point))))))
          (setq org-writenotes--active-node-id (plist-get snapshot :nodeId))
          (unless org-writenotes--in-rpc-client
            (org-writenotes--broadcast-notification "emacs.focusNode" snapshot))
          snapshot)
      (org-writenotes--release-loc loc))))

(defun org-writenotes--valid-stroke-path-xml-p (path-xml)
  "Return non-nil if PATH-XML is a safe single `<path>' SVG element."
  (and (stringp path-xml)
       (let ((trimmed (string-trim path-xml)))
         (and (not (let ((case-fold-search t))
                     (string-match-p
                      "<!\\|<script\\|<foreignobject\\|xlink:href\\|\\bhref[ \t\r\n]*="
                      trimmed)))
              (let ((case-fold-search nil))
                (not (null (string-match-p
                            "\\`<path\\(?:[ \t\r\n]+[^<>]*\\)?\\(?:/>\\|>[ \t\r\n]*</path>\\)\\'"
                            trimmed))))))))

(defun org-writenotes--handle-ink-delta (params)
  "Handle live stroke delta in PARAMS, updating in-memory SVG preview if enabled."
  (let* ((node-id (alist-get 'nodeId params))
         (filename (alist-get 'fileName params))
         (bare-filename (when filename
                          (org-writenotes--require-svgz-filename filename "ink.delta")))
         (path-xml (alist-get 'pathXml params))
         (stroke-id (alist-get 'strokeId params)))
    (when (and path-xml (not (equal path-xml "")))
      (unless (org-writenotes--valid-stroke-path-xml-p path-xml)
        (org-writenotes--rpc-invalid-params
         "Invalid or unsafe pathXml in ink.delta")))
    (when (and org-writenotes-live-stroke-preview
               bare-filename
               (stringp path-xml)
               (not (string-empty-p path-xml)))
      (let* ((loc (when node-id (org-writenotes--locate-node node-id)))
             (org-file (unwind-protect
                           (when loc (buffer-file-name (car loc)))
                         (org-writenotes--release-loc loc)))
             (img-dir (org-writenotes--resolve-image-dir org-file))
             (abs-path (expand-file-name bare-filename img-dir))
             (base-xml (or (gethash abs-path org-writenotes--live-svg-cache)
                           (org-writenotes--read-svgz-xml abs-path))))
        (when (and base-xml (string-match "</g>\\s-*</svg>\\s-*</svg>" base-xml))
          (let ((updated-xml
                 (replace-match (concat "  " (string-trim path-xml) "\n</g>\n</svg>\n</svg>")
                                t t base-xml)))
            (puthash abs-path updated-xml org-writenotes--live-svg-cache)
            (org-writenotes--refresh-inline-image abs-path)))))
    (when (and node-id bare-filename)
      (let ((peers (org-writenotes--peers-for-node node-id org-writenotes--in-rpc-client)))
        (when peers
          (let ((org-writenotes--clients peers))
            (org-writenotes--broadcast-notification
             "ink.delta"
             `(:nodeId ,node-id
               :fileName ,bare-filename
               :op ,(or (alist-get 'op params) "stroke_add")
               :strokeId ,(or stroke-id :null)
               :pathXml ,(or path-xml :null)
               :canvasWidth ,(or (alist-get 'canvasWidth params) 1200)
               :canvasHeight ,(or (alist-get 'canvasHeight params) 800)))))))
    `(:ok t :strokeId ,(or stroke-id :null))))

(defun org-writenotes--handle-ink-commit (params)
  "Write base64-encoded `.svgz' bytes from PARAMS to the common directory.
Refresh the inline display and update the folded :WRITENOTES_OCR: drawer
if OCR text is provided."
  (let* ((node-id (alist-get 'nodeId params))
         (filename (alist-get 'fileName params))
         (bare-filename (org-writenotes--require-svgz-filename filename "ink.commit"))
         (b64 (alist-get 'svgzBase64 params))
         (_ (unless (stringp b64)
              (org-writenotes--rpc-invalid-params
               "Missing svgzBase64 in ink.commit")))
         (ocr-text (alist-get 'ocrText params))
         (loc (org-writenotes--locate-node node-id))
         (has-loc (not (null loc)))
         (org-file (unwind-protect
                       (when loc (buffer-file-name (car loc)))
                     (org-writenotes--release-loc loc))))
    (let* ((img-dir (org-writenotes--resolve-image-dir org-file))
           (abs-path (expand-file-name bare-filename img-dir))
           (raw-bytes (if (and org-writenotes--decoded-b64
                               (eq (car org-writenotes--decoded-b64) b64))
                          (cdr org-writenotes--decoded-b64)
                        (base64-decode-string b64))))
      (remhash abs-path org-writenotes--live-svg-cache)
      (org-writenotes--write-raw-bytes abs-path raw-bytes)
      (when has-loc
        ;; With the idle recognizer available, a commit without OCR text leaves the
        ;; existing drawer in place; it is replaced once fresh text has been computed.
        (unless (and (null ocr-text) (org-writenotes--ocr-available-p))
          (org-writenotes--update-ocr-drawer node-id bare-filename ocr-text))
        (org-writenotes--ocr-enqueue abs-path node-id bare-filename))
      (org-writenotes--refresh-inline-image abs-path)
      (org-writenotes--notify-node-peers node-id org-writenotes--in-rpc-client)
      `(:savedPath ,abs-path :bytesWritten ,(length raw-bytes)))))

(defun org-writenotes--handle-ink-get (params)
  "Return base64 bytes, etag, and dimensions for the `.svgz' named in PARAMS."
  (let* ((node-id (alist-get 'nodeId params))
         (filename (alist-get 'fileName params))
         (bare (org-writenotes--require-svgz-filename filename "ink.get"))
         (_ (unless (equal filename bare)
              (org-writenotes--rpc-invalid-params
               "fileName in ink.get must be a bare .svgz name: %s" filename)))
         (loc (when (and (stringp node-id) (not (string-empty-p node-id)))
                (org-writenotes--locate-node node-id)))
         (org-file (unwind-protect
                       (when loc (buffer-file-name (car loc)))
                     (org-writenotes--release-loc loc)))
         (img-dir (org-writenotes--resolve-image-dir org-file t))
         (abs-path (expand-file-name bare img-dir)))
    (unless (and (file-exists-p abs-path)
                 (org-writenotes--allowed-sketch-delete-path-p abs-path nil img-dir))
      (org-writenotes--rpc-invalid-params
       "Sketch not found in image directory: %s" bare))
    (let* ((cached (org-writenotes--svgz-cache-get abs-path))
           (pair (unless cached
                   (org-writenotes--read-and-repair-svgz abs-path)))
           (meta (if cached
                     (nth 1 cached)
                   (org-writenotes--extract-svg-meta (cdr pair))))
           (b64 (if cached
                    (nth 2 cached)
                  (when (car pair) (base64-encode-string (car pair) t))))
           (etag (if cached
                     (nth 3 cached)
                   (when (car pair) (secure-hash 'sha1 (car pair)))))
           (proc org-writenotes--in-rpc-client))
      (when (and (not cached) b64)
        (org-writenotes--svgz-cache-put abs-path meta b64 etag))
      (when (and (processp proc) (stringp etag))
        (let ((ht (or (process-get proc 'pushed-etags)
                      (let ((new-ht (make-hash-table :test 'equal)))
                        (process-put proc 'pushed-etags new-ht)
                        new-ht))))
          (puthash bare etag ht)))
      `(:fileName ,bare
        :svgzBase64 ,(or b64 "")
        :etag ,(or etag :null)
        :width ,(nth 0 meta)
        :height ,(nth 1 meta)))))

(provide 'org-writenotes-handlers)
;;; org-writenotes-handlers.el ends here
