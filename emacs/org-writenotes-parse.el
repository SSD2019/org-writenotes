;;; org-writenotes-parse.el --- Org-WriteNotes: Org node ids, lookup and subtree serializer -*- lexical-binding: t; -*-

;;; Commentary:

;; Builds stable node ids, locates nodes, and serializes an Org subtree
;; into the block list the tablet renders.

;;; Code:

(require 'org-writenotes-core)
(require 'org-writenotes-theme)
(require 'org-writenotes-svgz)

(declare-function calendar-current-date "calendar" (&optional offset))
(declare-function org-agenda-get-day-entries "org-agenda" (file date &rest args))
(declare-function org-clock-sum-current-item "org-clock" (&optional tstart))
(defvar org-agenda-entry-types)

(defvar org-writenotes--resolve-image-dir-no-create nil
  "Non-nil means `org-writenotes--resolve-image-dir' won't create directories.")

(defun org-writenotes--resolve-image-dir (org-file &optional no-create)
  "Return the absolute directory path for storing `.svgz' files for ORG-FILE.
When NO-CREATE or `org-writenotes--resolve-image-dir-no-create' is non-nil,
do not create the directory on disk."
  (let* ((fallback-file
          (or org-file
              (when org-writenotes--active-node-id
                (let ((loc (org-writenotes--locate-node org-writenotes--active-node-id)))
                  (unwind-protect
                      (when loc (buffer-file-name (car loc)))
                    (org-writenotes--release-loc loc))))
              (and (derived-mode-p 'org-mode) (buffer-file-name))))
         (base-dir (cond
                    (fallback-file
                     (file-name-directory (expand-file-name fallback-file)))
                    ((and (boundp 'org-directory) (stringp org-directory)
                          (file-directory-p org-directory))
                     (file-name-as-directory (expand-file-name org-directory)))
                    (t default-directory)))
         (target-dir (expand-file-name org-writenotes-image-dir base-dir)))
    (when (and (not no-create)
               (not org-writenotes--resolve-image-dir-no-create)
               (not (file-directory-p target-dir)))
      (make-directory target-dir t))
    target-dir))

(defun org-writenotes--format-file-link (org-file svgz-filename)
  "Format an Org `[[file:...]]' link for SVGZ-FILENAME relative to ORG-FILE."
  (let* ((base-file (or org-file (buffer-file-name) default-directory))
         (base-dir (file-name-directory (expand-file-name base-file)))
         (abs-img (expand-file-name svgz-filename (org-writenotes--resolve-image-dir base-file)))
         (rel-path (file-relative-name abs-img base-dir)))
    (unless (or (string-prefix-p "./" rel-path)
                (string-prefix-p "../" rel-path)
                (file-name-absolute-p rel-path))
      (setq rel-path (concat "./" rel-path)))
    (format "[[file:%s]]" rel-path)))

(defun org-writenotes--node-id-at-point (&optional ensure-id line-num)
  "Construct a stable identifier for the Org heading at point.
When ENSURE-ID and `org-writenotes-auto-assign-id' are non-nil, automatically
generates an `:ID:' property if one is not already present.
Optional LINE-NUM avoids recomputing `line-number-at-pos' when already known."
  (save-excursion
    (org-back-to-heading t)
    (when (and ensure-id org-writenotes-auto-assign-id (not (org-entry-get (point) "ID")))
      (when (fboundp 'org-id-get-create)
        (ignore-errors (org-id-get-create))))
    (let ((file (buffer-file-name))
          (id (org-entry-get (point) "ID")))
      (if id
          (format "file:%s::id:%s" file id)
        (format "file:%s::line:%d" file (or line-num (line-number-at-pos (point))))))))

(defun org-writenotes--locate-id-globally (id)
  "Find the Org entry with :ID: ID in any known file.
Return `(buffer . marker)' or nil."
  (when (fboundp 'org-id-find)
    (when-let* ((hit (ignore-errors (org-id-find id)))
                (file (car hit))
                ((file-exists-p file)))
      (let ((buf (find-file-noselect file)))
        (with-current-buffer buf
          (save-restriction
            (widen)
            (save-excursion
              (goto-char (cdr hit))
              (cons buf (point-marker)))))))))

(defun org-writenotes--locate-node (node-id)
  "Find the buffer and point for NODE-ID.  Return `(buffer . marker)' or nil."
  (let ((target-id (if (and node-id
                            (string-match-p "\\`file:.*::\\(id:\\|line:\\)" node-id))
                       node-id
                     org-writenotes--active-node-id)))
    (when (and target-id (string-match "\\`file:\\(.*\\)::\\(id:\\|line:\\)\\(.*\\)\\'" target-id))
      (let ((file (match-string 1 target-id))
            (kind (match-string 2 target-id))
            (val (match-string 3 target-id)))
        ;; Node ids from a client name a file directly: only open Org files.
        (when (and org-writenotes--in-rpc-client
                   (not (and (file-name-absolute-p file)
                             (string-match-p
                              "\\.org\\(?:\\.gpg\\|\\.age\\|_archive\\)?\\'"
                              file))))
          (org-writenotes--rpc-error org-writenotes-rpc-invalid-params
                                     "Node id must name an absolute .org file: %s"
                                     file))
        (when (and file (file-exists-p file))
          (let ((buf (find-file-noselect file)))
            (with-current-buffer buf
              (when (and (not (derived-mode-p 'org-mode))
                         (string-match-p
                          "\\.org\\(?:\\.gpg\\|\\.age\\|_archive\\)?\\'"
                          file))
                (delay-mode-hooks (org-mode)))
              (save-excursion
                (save-restriction
                  (widen)
                  (goto-char (point-min))
                  (cond
                   ((string= kind "id:")
                    (let ((pos (org-find-entry-with-id val)))
                      (if pos
                          (progn (goto-char pos)
                                 (cons buf (point-marker)))
                        ;; Not in FILE any more: the heading was refiled elsewhere.
                        (org-writenotes--locate-id-globally val))))
                   ((string= kind "line:")
                    (goto-char (point-min))
                    (forward-line (max 0 (1- (string-to-number val))))
                    (when (or (org-at-heading-p)
                              (ignore-errors (org-back-to-heading t))
                              (outline-next-heading))
                      (cons buf (point-marker))))))))))))))

(defun org-writenotes--count-sketches-in-region (beg end)
  "Count `.svgz' / `.svg' links between BEG and END."
  (if (or (null beg) (null end))
      0
    (let ((b (max (point-min) (min (point-max) beg)))
          (e (max (point-min) (min (point-max) end))))
      (if (>= b e)
          0
        (save-excursion
          (goto-char b)
          (let ((count 0))
            (while (and (< (point) e)
                        (re-search-forward "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" e t))
              (cl-incf count))
            count))))))

(defun org-writenotes--extract-direct-subheadings (beg sub-end parent-level)
  "Collect child headings of level PARENT-LEVEL + 1 between BEG and SUB-END."
  (save-excursion
    (goto-char (max (point-min) (min (point-max) (or beg (point)))))
    (forward-line 1)
    (let ((children nil)
          (target-level (1+ (or parent-level 1)))
          (lim (max (point) (min (point-max) (or sub-end (point-max)))))
          ;; Track line numbers incrementally: `line-number-at-pos' per child
          ;; rescans from the buffer start, which is quadratic on big files.
          (line-pos (line-beginning-position))
          (line-num (line-number-at-pos)))
      (while (and (< (point) lim)
                  (re-search-forward org-heading-regexp lim t))
        (save-excursion
          (goto-char (match-beginning 0))
          (let* ((comp (org-heading-components))
                 (lvl (nth 0 comp)))
            (when (and lvl (= lvl target-level))
              (let* ((c-beg (point))
                     (c-end (save-excursion (org-end-of-subtree t t) (point)))
                     (c-body-end (org-writenotes--body-end-pos c-beg c-end))
                     (todo (nth 2 comp))
                     (prio (nth 3 comp))
                     (raw-title (or (nth 4 comp) "Untitled"))
                     (clean-title (replace-regexp-in-string
                                   "\\s-*\\[[0-9]+/[0-9]+\\]\\s-*\\|\\s-*\\[[0-9]+%\\]\\s-*"
                                   "" raw-title))
                     (prog (when (string-match "\\[\\([0-9]+/[0-9]+\\|[0-9]+%\\)\\]" raw-title)
                             (match-string 1 raw-title)))
                     (nid (progn
                            (setq line-num (+ line-num (count-lines line-pos c-beg))
                                  line-pos c-beg)
                            (org-writenotes--node-id-at-point nil line-num)))
                     (sketches (org-writenotes--count-sketches-in-region c-beg c-body-end)))
                (push `(:nodeId ,nid
                        :level ,lvl
                        :todoKeyword ,(or todo :null)
                        :priority ,(cond ((characterp prio) (char-to-string prio))
                                         ((and (stringp prio) (not (string-empty-p prio))) prio)
                                         (t :null))
                        :title ,clean-title
                        :checkboxProgress ,(or prog :null)
                        :sketchCount ,sketches)
                      children))))))
      (vconcat (nreverse children)))))

(defun org-writenotes--node-clocked-in-p (beg end)
  "Return non-nil if `org-clock-marker' is currently active inside BEG..END."
  (and (boundp 'org-clock-marker)
       (markerp org-clock-marker)
       (eq (marker-buffer org-clock-marker) (current-buffer))
       (>= (marker-position org-clock-marker) beg)
       (< (marker-position org-clock-marker) end)))

(defun org-writenotes--parse-subtree-at-point (&optional read-only)
  "Serialize the Org subtree at point into a hybrid block-interleaved plist.
When READ-ONLY is nil, ensures a stable `:ID:' is assigned if
`org-writenotes-auto-assign-id' is non-nil."
  (save-restriction
    (widen)
    (save-excursion
      (org-back-to-heading t)
      (let* ((node-id (org-writenotes--node-id-at-point (not read-only)))
             (beg (point))
             (end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg end))
             (file (or (buffer-file-name) default-directory))
             (heading-components (org-heading-components))
             (level (or (nth 0 heading-components) 1))
             (todo (nth 2 heading-components))
             (prio (nth 3 heading-components))
             (raw-title (or (nth 4 heading-components) ""))
             (title (replace-regexp-in-string "\\s-*\\[[0-9]+/[0-9]+\\]\\s-*\\|\\s-*\\[[0-9]+%\\]\\s-*" "" raw-title))
             (tags (org-get-tags nil t))
             (sched (org-entry-get beg "SCHEDULED"))
             (deadl (org-entry-get beg "DEADLINE"))
             (breadcrumbs (ignore-errors (org-get-outline-path t)))
             (parent-node-id (save-excursion
                               (when (and (> level 1) (ignore-errors (org-up-heading-safe)))
                                 (org-writenotes--node-id-at-point))))
             (clocked-in (org-writenotes--node-clocked-in-p beg end))
             (clock-mins (or (and clocked-in
                                  (fboundp 'org-clock-get-clocked-time)
                                  (ignore-errors (org-clock-get-clocked-time)))
                             (ignore-errors (org-clock-sum-current-item))
                             0))
             (raw-props (org-entry-properties beg 'standard))
             (props (let ((ht (make-hash-table :test 'equal)))
                      (dolist (pair raw-props)
                        (when (consp pair)
                          (puthash (format "%s" (car pair))
                                   (format "%s" (or (cdr pair) ""))
                                   ht)))
                      ht))
             (safe-end (min (point-max) (max beg end)))
             (subtree-text (buffer-substring-no-properties beg safe-end))
             (blocks (org-writenotes--extract-blocks beg body-end file))
             (sketch-sig (mapconcat
                          (lambda (blk)
                            (if (string= (plist-get blk :type) "ink_canvas")
                                (let ((et (plist-get blk :etag))
                                      (b64 (plist-get blk :svgzBase64)))
                                  (cond ((stringp et) et)
                                        ((stringp b64) (sha1 b64))
                                        (t "")))
                              ""))
                          blocks ""))
             (etag (format "sha1-%s"
                           (substring (sha1 (if (string-empty-p sketch-sig)
                                                subtree-text
                                              (concat subtree-text "\0" sketch-sig)))
                                      0 16)))
             (subheadings (org-writenotes--extract-direct-subheadings beg end level))
             (check-total 0)
             (check-done 0))
        ;; Calculate overall checklist progress across blocks
        (dolist (blk blocks)
          (when (string= (plist-get blk :type) "checklist")
            (cl-loop for item across (plist-get blk :items) do
                     (cl-incf check-total)
                     (when (string= (plist-get item :state) "checked")
                       (cl-incf check-done)))))
        (let ((snapshot
               `(:nodeId ,node-id
                 :etag ,etag
                 :filePath ,file
                 :header (:level ,level
                          :todoKeyword ,(or todo :null)
                          :todoKeywordsAll ,(vconcat (or org-todo-keywords-1 '("TODO" "DONE")))
                          :priority ,(cond ((characterp prio) (char-to-string prio))
                                           ((and (stringp prio) (not (string-empty-p prio))) prio)
                                           (t :null))
                          :title ,title
                          :tags ,(vconcat tags)
                          :scheduled ,(or sched :null)
                          :deadline ,(or deadl :null)
                          :checkboxProgress ,(if (> check-total 0)
                                                 (format "%d/%d" check-done check-total)
                                               :null)
                          :breadcrumbs ,(vconcat (or breadcrumbs (list title)))
                          :parentNodeId ,(or parent-node-id :null)
                          :clockedIn ,(if clocked-in t :false)
                          :clockedMinutes ,clock-mins
                          :properties ,props)
                 :blocks ,(vconcat blocks)
                 :subheadings ,subheadings)))
          (setq org-writenotes--last-active-etag etag)
          (when node-id
            (puthash node-id etag org-writenotes--node-etags))
          (org-writenotes--record-pushed-node snapshot)
          snapshot)))))

(defun org-writenotes--goto-body-start (beg end)
  "Move to the first body line of the heading at BEG.
Skips planning lines and drawers, stopping before END."
  (goto-char (max (point-min) (min (point-max) (or beg (point)))))
  (let ((lim (max (point) (min (point-max) (or end (point-max))))))
    (if (fboundp 'org-end-of-meta-data)
        (progn
          (org-end-of-meta-data t)
          (when (> (point) lim)
            (goto-char lim)))
      ;; Fallback: manual scan over planning and drawers
      (forward-line 1)
      (while (and (< (point) lim)
                  (or (looking-at-p "^[ \t]*$")
                      (looking-at-p "^[ \t]*\\(SCHEDULED:\\|DEADLINE:\\|CLOSED:\\)")
                      (looking-at-p "^[ \t]*:[A-Za-z0-9_@#$-]+:[ \t]*$")))
        (if (looking-at "^[ \t]*:[A-Za-z0-9_@#$-]+:[ \t]*$")
            (if (re-search-forward "^[ \t]*:END:[ \t]*$" lim 'move)
                (forward-line 1)
              (goto-char lim))
          (forward-line 1)))))
  (point))

(defun org-writenotes--body-end-pos (beg sub-end)
  "Return where the direct body of the node at BEG ends.
That is before its first child heading, or at SUB-END."
  (save-excursion
    (goto-char (max (point-min) (min (point-max) (or beg (point)))))
    (forward-line 1)
    (let ((lim (max (point) (min (point-max) (or sub-end (point-max))))))
      (if (and (< (point) lim)
               (re-search-forward org-heading-regexp lim t))
          (match-beginning 0)
        lim))))

(defun org-writenotes--parse-table-row-cells (line-str)
  "Parse Org table row LINE-STR into a vector of trimmed cell strings.
Return nil for a separator row."
  (when (and (string-match "^\\s-*|\\(.*\\)|\\s-*$" line-str)
             (not (string-match-p "^\\s-*|[-+]+|\\s-*$" line-str)))
    (let ((inner (match-string 1 line-str)))
      (vconcat (mapcar #'string-trim (split-string inner "|"))))))

(defun org-writenotes--extract-blocks (beg end org-file)
  "Parse lines between BEG and END into ordered content blocks.
Blocks are checklist, ink_canvas, code_block, table or paragraph.
ORG-FILE is the file used to resolve sketch links."
  (save-excursion
    (let ((lim (max (point-min) (min (point-max) (or end (point-max))))))
      (org-writenotes--goto-body-start beg lim)
      (let ((blocks nil)
          (blk-idx 0)
          (cur-line (line-number-at-pos (point)))
          (curr-checklist nil)
          (curr-checklist-start nil)
          (curr-checklist-end nil)
          (curr-para nil)
          (curr-para-start nil)
          (curr-para-end nil))
      (cl-labels
          ((flush-checklist ()
             (when curr-checklist
               (cl-incf blk-idx)
               (push `(:blockId ,(format "blk-%d" blk-idx)
                       :type "checklist"
                       :startLine ,curr-checklist-start
                       :endLine ,(or curr-checklist-end curr-checklist-start)
                       :items ,(vconcat (nreverse curr-checklist)))
                     blocks)
               (setq curr-checklist nil
                     curr-checklist-start nil
                     curr-checklist-end nil)))
           (flush-para ()
             (when curr-para
               (save-match-data
                 (let ((txt (string-trim (mapconcat #'identity (nreverse curr-para) "\n"))))
                   (unless (string-empty-p txt)
                     (cl-incf blk-idx)
                     (push `(:blockId ,(format "blk-%d" blk-idx)
                             :type "paragraph"
                             :startLine ,curr-para-start
                             :endLine ,(or curr-para-end curr-para-start)
                             :text ,txt)
                           blocks))))
               (setq curr-para nil
                     curr-para-start nil
                     curr-para-end nil))))
        (while (and (< (point) lim)
                    (not (org-at-heading-p)))
          (let ((line-str (buffer-substring-no-properties
                           (line-beginning-position) (line-end-position)))
                (line-num cur-line))
            (cond
             ;; Case 1: Embedded .svgz / .svg Ink Block Link
             ((string-match "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" line-str)
              (let ((full-link-str (match-string 0 line-str))
                    (rel-target (match-string 1 line-str)))
                (flush-checklist)
                (flush-para)
                (cl-incf blk-idx)
                (let* ((abs-target (expand-file-name rel-target (file-name-directory (expand-file-name org-file))))
                       (abs-resolved (if (file-exists-p abs-target)
                                         abs-target
                                       (let ((in-img-dir (expand-file-name (file-name-nondirectory rel-target)
                                                                           (org-writenotes--resolve-image-dir org-file t))))
                                         (if (file-exists-p in-img-dir) in-img-dir abs-target))))
                       (cached (org-writenotes--svgz-cache-get abs-resolved))
                       (svgz-pair (unless cached
                                    (when (file-exists-p abs-resolved)
                                      (ignore-errors (org-writenotes--read-and-repair-svgz abs-resolved)))))
                       (svgz-bytes (car svgz-pair))
                       (svg-xml (cdr svgz-pair))
                       (meta (if cached (nth 1 cached) (org-writenotes--extract-svg-meta svg-xml)))
                       (w (nth 0 meta))
                       (h (nth 1 meta))
                       (xr (nth 2 meta))
                       (yr (nth 3 meta))
                       (b64 (if cached
                                (nth 2 cached)
                              (when svgz-bytes (base64-encode-string svgz-bytes t))))
                       (file-etag (if cached
                                      (nth 3 cached)
                                    (when svgz-bytes (secure-hash 'sha1 svgz-bytes))))
                       (_ (when (and (not cached) b64)
                            (org-writenotes--svgz-cache-put abs-resolved meta b64 file-etag))))
                  (push `(:blockId ,(format "blk-%d" blk-idx)
                          :type "ink_canvas"
                          :startLine ,line-num
                          :endLine ,line-num
                          :fileName ,(file-name-nondirectory abs-resolved)
                          :linkText ,full-link-str
                          :width ,w
                          :height ,h
                          :xRuling ,xr
                          :yRuling ,yr
                          :etag ,(or file-etag :null)
                          :svgzBase64 ,(or b64 :null))
                        blocks))))

             ;; Case 1.5: Org Source Code Block (#+BEGIN_SRC <lang> ... #+END_SRC)
             ((let ((case-fold-search t))
                (string-match "^\\s-*#\\+BEGIN_SRC\\(?:\\s-+\\([^ \t\n]+\\)\\)?\\(.*\\)$" line-str))
              (let ((lang (or (match-string 1 line-str) "text")))
                (flush-checklist)
                (flush-para)
                (let ((src-start line-num)
                      (src-end line-num)
                      (code-lines nil)
                      (results-text nil))
                  (if (zerop (forward-line 1))
                      (setq cur-line (1+ cur-line))
                    (goto-char lim))
                  (while (and (< (point) lim)
                              (not (let ((case-fold-search t))
                                     (looking-at-p "^\\s-*#\\+END_SRC\\b"))))
                    (push (buffer-substring-no-properties (line-beginning-position) (line-end-position))
                          code-lines)
                    (if (zerop (forward-line 1))
                        (setq cur-line (1+ cur-line))
                      (goto-char lim)))
                  (setq src-end cur-line)
                  ;; Check if followed by #+RESULTS:
                  (save-excursion
                    (when (zerop (forward-line 1))
                      (while (and (< (point) lim) (looking-at-p "^\\s-*$"))
                        (unless (zerop (forward-line 1))
                          (goto-char lim)))
                      (let ((case-fold-search t))
                        (when (and (< (point) lim) (looking-at-p "^\\s-*#\\+RESULTS:"))
                          (when (zerop (forward-line 1))
                            (let ((res-lines nil)
                                  (in-example nil))
                              (while (and (< (point) lim)
                                          (or in-example
                                              (looking-at-p "^\\s-*:\\(?:\\s-\\|$\\)")
                                              (looking-at-p "^\\s-*#\\+BEGIN_EXAMPLE\\b")))
                                (cond
                                 ((looking-at-p "^\\s-*#\\+BEGIN_EXAMPLE\\b")
                                  (setq in-example t))
                                 ((looking-at-p "^\\s-*#\\+END_EXAMPLE\\b")
                                  (setq in-example nil))
                                 (in-example
                                  (push (buffer-substring-no-properties
                                         (line-beginning-position) (line-end-position))
                                        res-lines))
                                 ((looking-at "^\\s-*:\\s-?\\(.*\\)")
                                  (push (match-string-no-properties 1) res-lines)))
                                (unless (zerop (forward-line 1))
                                  (goto-char lim)))
                              (when res-lines
                                (setq results-text (mapconcat #'identity (nreverse res-lines) "\n")))))))))
                  (cl-incf blk-idx)
                  (push `(:blockId ,(format "blk-%d" blk-idx)
                          :type "code_block"
                          :startLine ,src-start
                          :endLine ,src-end
                          :language ,lang
                          :code ,(mapconcat #'identity (nreverse code-lines) "\n")
                          :results ,(or results-text :null))
                        blocks))))

             ;; Case 1.8: Org Table (| col1 | col2 |)
             ((string-match-p "^\\s-*|.*|\\s-*$" line-str)
              (flush-checklist)
              (flush-para)
              (let ((tbl-start line-num)
                    (tbl-end line-num)
                    (rows nil)
                    (moved-past nil))
                (while (and (< (point) lim)
                            (looking-at-p "^\\s-*|.*|\\s-*$"))
                  (setq tbl-end cur-line)
                  (let* ((row-str (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
                         (cells (org-writenotes--parse-table-row-cells row-str)))
                    (when cells
                      (push cells rows)))
                  (let ((prev-beg (line-beginning-position)))
                    (forward-line 1)
                    (if (> (line-beginning-position) prev-beg)
                        (setq cur-line (1+ cur-line)
                              moved-past t)
                      (setq moved-past nil)
                      (goto-char lim))))
                (when moved-past
                  (forward-line -1)
                  (setq cur-line (1- cur-line)))
                (when rows
                  (cl-incf blk-idx)
                  (push `(:blockId ,(format "blk-%d" blk-idx)
                          :type "table"
                          :startLine ,tbl-start
                          :endLine ,tbl-end
                          :rows ,(vconcat (nreverse rows)))
                        blocks))))

             ;; Case 2: Org Checklist Item (- [ ] or - [X] or - [-])
             ((string-match "^\\(\\s-*[-+*]\\s-+\\)\\[\\([ Xx-]\\)\\]\\s-+\\(.*\\)$" line-str)
              (let ((mark (upcase (match-string 2 line-str)))
                    (item-text (match-string 3 line-str)))
                (flush-para)
                (unless curr-checklist-start
                  (setq curr-checklist-start line-num))
                (setq curr-checklist-end line-num)
                (let ((idx (length curr-checklist)))
                  (push `(:index ,idx
                          :line ,line-num
                          :state ,(cond ((string= mark "X") "checked")
                                        ((string= mark "-") "partial")
                                        (t "unchecked"))
                          :text ,item-text)
                        curr-checklist))))

             ;; Case 2.5: Skip folded :WRITENOTES_OCR: drawer so it does not appear as a raw paragraph
             ((string-match-p "^\\s-*:WRITENOTES_OCR:\\s-*$" line-str)
              (flush-checklist)
              (flush-para)
              (let ((p0 (point)))
                (when (re-search-forward "^\\s-*:END:\\s-*$" lim 'move)
                  (end-of-line))
                (setq cur-line (+ cur-line (count-lines p0 (line-beginning-position))))))

             ;; Case 2.6: Skip standalone #+RESULTS: lines already attached to code blocks
             ((let ((case-fold-search t))
                (string-match-p "^\\s-*#\\+RESULTS:" line-str))
              (flush-checklist)
              (flush-para)
              (let ((case-fold-search t)
                    (in-example nil)
                    (moved-past nil)
                    (prev-beg (line-beginning-position)))
                (forward-line 1)
                (if (> (line-beginning-position) prev-beg)
                    (progn
                      (setq cur-line (1+ cur-line)
                            moved-past t)
                      (while (and (< (point) lim)
                                  (or in-example
                                      (looking-at-p "^\\s-*:\\(?:\\s-\\|$\\)")
                                      (looking-at-p "^\\s-*#\\+BEGIN_EXAMPLE\\b")))
                        (cond
                         ((looking-at-p "^\\s-*#\\+BEGIN_EXAMPLE\\b")
                          (setq in-example t))
                         ((looking-at-p "^\\s-*#\\+END_EXAMPLE\\b")
                          (setq in-example nil)))
                        (let ((pb (line-beginning-position)))
                          (forward-line 1)
                          (if (> (line-beginning-position) pb)
                              (setq cur-line (1+ cur-line)
                                    moved-past t)
                            (setq moved-past nil)
                            (goto-char lim)))))
                  (goto-char lim))
                (when moved-past
                  (forward-line -1)
                  (setq cur-line (1- cur-line)))))

             ;; Case 3: Blank line separates paragraphs/checklists
             ((string-match-p "^\\s-*$" line-str)
              (flush-checklist)
              (flush-para))

             ;; Case 4: Standard text line
             (t
              (flush-checklist)
              (unless curr-para-start
                (setq curr-para-start line-num))
              (setq curr-para-end line-num)
              (push line-str curr-para))))
          (let ((pb (line-beginning-position)))
            (forward-line 1)
            (if (> (line-beginning-position) pb)
                (setq cur-line (1+ cur-line))
              (goto-char lim))))
        (flush-checklist)
        (flush-para)
        (nreverse blocks))))))

(defun org-writenotes--record-pushed-node (snapshot)
  "Record SNAPSHOT in `org-writenotes--pushed-history', newest first, once."
  (let* ((node-id (plist-get snapshot :nodeId))
         (file-path (plist-get snapshot :filePath))
         (hdr (plist-get snapshot :header))
         (blocks (plist-get snapshot :blocks))
         (sketch-count (cl-count-if (lambda (b) (equal (plist-get b :type) "ink_canvas")) blocks))
         (summary `(:nodeId ,node-id
                    :filePath ,file-path
                    :level ,(plist-get hdr :level)
                    :todoKeyword ,(plist-get hdr :todoKeyword)
                    :priority ,(plist-get hdr :priority)
                    :title ,(plist-get hdr :title)
                    :tags ,(plist-get hdr :tags)
                    :scheduled ,(plist-get hdr :scheduled)
                    :deadline ,(plist-get hdr :deadline)
                    :sketchCount ,sketch-count)))
    (setq org-writenotes--pushed-history
          (cons summary
                (cl-remove-if (lambda (item)
                                (equal (plist-get item :nodeId) node-id))
                              org-writenotes--pushed-history)))
    (when (> (length org-writenotes--pushed-history) org-writenotes-history-limit)
      (setq org-writenotes--pushed-history
            (cl-subseq org-writenotes--pushed-history 0 org-writenotes-history-limit)))))

(defun org-writenotes--node-summary-at-point (&optional line-num)
  "Construct a node summary plist for the heading at point.
Optional LINE-NUM avoids recomputing `line-number-at-pos' when known."
  (let* ((beg (point))
         (sub-end (save-excursion (org-end-of-subtree t t) (point)))
         (body-end (org-writenotes--body-end-pos beg sub-end))
         (components (org-heading-components))
         (level (nth 0 components))
         (todo (nth 2 components))
         (prio (nth 3 components))
         (raw-title (or (nth 4 components) "Untitled"))
         (title (replace-regexp-in-string "\\s-*\\[[0-9]+/[0-9]+\\]\\s-*\\|\\s-*\\[[0-9]+%\\]\\s-*" "" raw-title))
         (tags (org-get-tags beg t))
         (sched (org-entry-get beg "SCHEDULED"))
         (deadl (org-entry-get beg "DEADLINE"))
         (nid (org-writenotes--node-id-at-point nil line-num))
         (sketches (org-writenotes--count-sketches-in-region beg body-end)))
    `(:nodeId ,nid
      :filePath ,(or (buffer-file-name) "")
      :level ,level
      :todoKeyword ,(or todo :null)
      :priority ,(cond ((characterp prio) (char-to-string prio))
                       ((and (stringp prio) (not (string-empty-p prio))) prio)
                       (t :null))
      :title ,title
      :tags ,(vconcat tags)
      :scheduled ,(or sched :null)
      :deadline ,(or deadl :null)
      :sketchCount ,sketches)))

(defun org-writenotes--collect-buffer-outline ()
  "Collect the full outline tree of the active Org buffer."
  (let ((buf (when org-writenotes--active-node-id
               (let ((loc (org-writenotes--locate-node org-writenotes--active-node-id)))
                 (unwind-protect
                     (and loc (car loc))
                   (org-writenotes--release-loc loc))))))
    (unless (and buf (buffer-live-p buf))
      (setq buf (cl-find-if (lambda (b) (with-current-buffer b (derived-mode-p 'org-mode)))
                            (buffer-list))))
    (if (not (and buf (buffer-live-p buf)))
        []
      (with-current-buffer buf
        (save-excursion
          (save-restriction
            (widen)
            (goto-char (point-min))
            (let ((nodes nil)
                  (cur-line 1)
                  (last-pos (point-min)))
              (while (re-search-forward org-heading-regexp nil t)
                (let ((hpos (match-beginning 0)))
                  (setq cur-line (+ cur-line (count-lines last-pos hpos))
                        last-pos hpos)
                  (save-excursion
                    (goto-char hpos)
                    (push (org-writenotes--node-summary-at-point cur-line) nodes))))
              (vconcat (nreverse nodes)))))))))

(defun org-writenotes--candidate-org-buffers ()
  "Return a list of open `.org' buffers and `org-agenda-files' buffers."
  (let ((bufs (cl-remove-if-not
               (lambda (b)
                 (with-current-buffer b
                   (and (derived-mode-p 'org-mode) (buffer-file-name))))
               (buffer-list))))
    (when (fboundp 'org-agenda-files)
      (dolist (f (ignore-errors (org-agenda-files)))
        (when (and (stringp f) (file-exists-p f))
          (cl-pushnew (find-file-noselect f) bufs))))
    bufs))

;; Max nodes returned by `search'; a 2-letter query can match every heading.
(defcustom org-writenotes-search-max-results 100
  "Maximum number of nodes returned to the tablet for a search query."
  :type 'integer
  :group 'org-writenotes)

(defun org-writenotes--agenda-date (date-str)
  "Parse DATE-STR (YYYY-MM-DD) into a calendar date (MONTH DAY YEAR).
Defaults to today."
  (if (and (stringp date-str)
           (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\'" date-str))
      (list (string-to-number (match-string 2 date-str))
            (string-to-number (match-string 3 date-str))
            (string-to-number (match-string 1 date-str)))
    (calendar-current-date)))

(defun org-writenotes--collect-agenda-nodes (&optional query date-str)
  "Collect the nodes of Emacs' own day agenda for DATE-STR (default today).
Uses `org-agenda-get-day-entries' over `org-agenda-files', so overdue
SCHEDULED items, DEADLINE warnings and the user's skip settings apply.
Optional QUERY filters the results by title."
  (require 'org-agenda)
  (let* ((date (org-writenotes--agenda-date date-str))
         (q (and query (not (string-empty-p query)) (downcase query)))
         (entries nil)
         (seen (make-hash-table :test #'equal))
         (results nil))
    (dolist (file (ignore-errors (org-agenda-files nil 'ifmode)))
      (when (file-exists-p file)
        (setq entries
              (nconc entries
                     (ignore-errors
                       (apply #'org-agenda-get-day-entries file date
                              (or org-agenda-entry-types
                                  '(:deadline :scheduled :timestamp :sexp))))))))
    ;; Timed entries first (by time of day), then by agenda priority (highest first).
    (setq entries
          (sort entries
                (lambda (a b)
                  (let ((ta (or (get-text-property 0 'time-of-day a) 9999))
                        (tb (or (get-text-property 0 'time-of-day b) 9999)))
                    (if (/= ta tb)
                        (< ta tb)
                      (> (or (get-text-property 0 'priority a) 0)
                         (or (get-text-property 0 'priority b) 0)))))))
    (dolist (entry entries)
      (let ((marker (or (get-text-property 0 'org-hd-marker entry)
                        (get-text-property 0 'org-marker entry))))
        (when (and (markerp marker) (buffer-live-p (marker-buffer marker)))
          (with-current-buffer (marker-buffer marker)
            (save-excursion
              (save-restriction
                (widen)
                (goto-char marker)
                (when (ignore-errors (org-back-to-heading t) t)
                  (let ((key (cons (current-buffer) (point))))
                    (unless (gethash key seen)
                      (puthash key t seen)
                      (let* ((summary (org-writenotes--node-summary-at-point))
                             (extra (string-trim (or (get-text-property 0 'extra entry) "")))
                             (tod (get-text-property 0 'time-of-day entry))
                             (label (string-trim
                                     (concat (if tod (format "%02d:%02d " (/ tod 100) (% tod 100)) "")
                                             (string-remove-suffix ":" extra)))))
                        (when (or (not q)
                                  (string-match-p (regexp-quote q)
                                                  (downcase (or (plist-get summary :title) ""))))
                          (push (append summary
                                        (list :agendaLabel (if (string-empty-p label) :null label)))
                                results))))))))))))
    (vconcat (nreverse results))))

(defun org-writenotes--collect-search-nodes (query)
  "Search Org buffers for QUERY in headings, tags, body text and OCR drawers.
Scans for QUERY directly with `search-forward' (fast) instead of
extracting every
heading's body, and stops at `org-writenotes-search-max-results' nodes."
  (let ((results nil)
        (count 0)
        (q (string-trim (or query ""))))
    (unless (< (length q) 2)
      (catch 'done
        (dolist (buf (org-writenotes--candidate-org-buffers))
          (when (buffer-live-p buf)
            (with-current-buffer buf
              (save-excursion
                (save-restriction
                  (widen)
                  (goto-char (point-min))
                  (let ((case-fold-search t))
                    (while (search-forward q nil t)
                      (let ((match (match-beginning 0)))
                        (goto-char match)
                        (if (not (ignore-errors (org-back-to-heading t) t))
                            ;; Match before the first heading: skip past it.
                            (goto-char (min (point-max) (1+ match)))
                          (push (org-writenotes--node-summary-at-point) results)
                          (setq count (1+ count))
                          (when (>= count org-writenotes-search-max-results)
                            (throw 'done nil))
                          ;; Continue after this heading's direct body.
                          (goto-char (org-writenotes--body-end-pos
                                      (point)
                                      (save-excursion (org-end-of-subtree t t) (point))))
                          (when (and (<= (point) match) (< (point) (point-max)))
                            (goto-char (1+ match))))))))))))))
    (vconcat (nreverse results))))

(defun org-writenotes--collect-node-summaries (&optional filter query date)
  "Return a vector of node summaries for FILTER.
FILTER is one of `pushed_history', `buffer_outline', `agenda' or `search'.
QUERY narrows search results.  DATE (YYYY-MM-DD) picks the agenda day."
  (cond
   ((equal filter "buffer_outline")
    (org-writenotes--collect-buffer-outline))
   ((equal filter "agenda")
    (org-writenotes--collect-agenda-nodes query date))
   ((equal filter "search")
    (org-writenotes--collect-search-nodes query))
   (t
    (let ((filtered
           (if (or (not query) (string-empty-p query))
               org-writenotes--pushed-history
             (cl-remove-if-not
              (lambda (item)
                (let ((case-fold-search t))
                  (string-match-p (regexp-quote query)
                                  (or (plist-get item :title) ""))))
              org-writenotes--pushed-history))))
      (vconcat filtered)))))

(provide 'org-writenotes-parse)
;;; org-writenotes-parse.el ends here
