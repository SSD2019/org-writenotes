;;; org-writenotes-svgz.el --- Org-WriteNotes: .svgz storage and inline image rendering -*- lexical-binding: t; -*-

;;; Commentary:

;; Reads and writes gzip-compressed SVG sketches and renders them inline
;; in Org buffers.

;;; Code:

(require 'org-writenotes-core)
(require 'org-writenotes-theme)

;; Absent from Emacs built without zlib; calls are guarded by `zlib-available-p'.
(declare-function zlib-decompress-region "decompress.c" (start end &optional allow-partial))

(defun org-writenotes--gzip-bytes-p (bytes)
  "Return non-nil if unibyte string BYTES starts with the gzip magic (0x1f 0x8b)."
  (and (stringp bytes)
       (>= (length bytes) 2)
       (= (aref bytes 0) #x1f)
       (= (aref bytes 1) #x8b)))

(defun org-writenotes--write-raw-bytes (filepath raw-bytes)
  "Write unibyte RAW-BYTES to FILEPATH, bypassing `jka-compr' auto-compression."
  (remhash (expand-file-name filepath) org-writenotes--svgz-cache)
  (let ((file-name-handler-alist nil)
        (coding-system-for-write 'no-conversion)
        (write-region-inhibit-fsync t))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert (org-writenotes--unibyte raw-bytes))
      (write-region (point-min) (point-max) filepath nil 'silent))))

(defun org-writenotes--read-raw-bytes (filepath)
  "Read raw unibyte bytes directly from FILEPATH, bypassing `jka-compr'."
  (let ((file-name-handler-alist nil)
        (coding-system-for-read 'no-conversion))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally filepath)
      (buffer-string))))

(defun org-writenotes--gunzip-once (bytes)
  "Decompress one gzip layer from unibyte string BYTES, returning unibyte string."
  (if (not (org-writenotes--gzip-bytes-p bytes))
      bytes
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert bytes)
      (let ((decompressed nil))
        (when (and (fboundp 'zlib-available-p) (zlib-available-p))
          (setq decompressed (ignore-errors (zlib-decompress-region (point-min) (point-max)))))
        (when (and (or (not decompressed)
                       (org-writenotes--gzip-bytes-p (buffer-string)))
                   (executable-find "gzip"))
          (erase-buffer)
          (insert bytes)
          (call-process-region (point-min) (point-max) "gzip" t t nil "-c" "-d"))
        (buffer-string)))))

(defun org-writenotes--read-and-repair-svgz (filepath)
  "Read FILEPATH and return `(SVGZ-BYTES . SVG-XML-BYTES)'.
If FILEPATH was accidentally double-gzipped by `jka-compr', automatically
repairs the file on disk to single-gzipped `.svgz'."
  (save-match-data
    (let* ((raw (org-writenotes--read-raw-bytes filepath))
           (svgz-bytes raw)
           (xml-bytes raw))
      (when (org-writenotes--gzip-bytes-p raw)
        (let ((step1 (org-writenotes--gunzip-once raw)))
          (if (org-writenotes--gzip-bytes-p step1)
              ;; File on disk was double-gzipped; repair it on disk to 1x gzip
              (progn
                (setq svgz-bytes step1)
                (ignore-errors (org-writenotes--write-raw-bytes filepath step1))
                (setq xml-bytes (org-writenotes--gunzip-once step1))
                (when (org-writenotes--gzip-bytes-p xml-bytes)
                  (setq xml-bytes (org-writenotes--gunzip-once xml-bytes))))
            (setq xml-bytes step1))))
      (cons svgz-bytes
            (if (and (stringp xml-bytes) (not (multibyte-string-p xml-bytes)))
                (decode-coding-string xml-bytes 'utf-8)
              xml-bytes)))))

(defun org-writenotes--file-to-base64 (filepath)
  "Return single-line base64 string of raw bytes in FILEPATH, or nil."
  (when (and (stringp filepath) (file-exists-p filepath))
    (ignore-errors
      (base64-encode-string (org-writenotes--read-raw-bytes filepath) t))))

(defun org-writenotes--read-svgz-xml (filepath)
  "Read and decompress the `.svgz' file FILEPATH; return its SVG XML or nil."
  (when (and (stringp filepath) (file-exists-p filepath))
    (cdr (ignore-errors (org-writenotes--read-and-repair-svgz filepath)))))

(defun org-writenotes--write-svgz-xml (filepath svg-xml)
  "Gzip-compress SVG-XML and write it to FILEPATH, returning FILEPATH."
  (let ((raw-bytes
         (with-temp-buffer
           (set-buffer-multibyte nil)
           (insert (if (multibyte-string-p svg-xml)
                       (encode-coding-string svg-xml 'utf-8)
                     svg-xml))
           (when (executable-find "gzip")
             (call-process-region (point-min) (point-max) "gzip" t t nil "-c" "-9"))
           (buffer-string))))
    (org-writenotes--write-raw-bytes filepath raw-bytes)
    filepath))

(defun org-writenotes--extract-svgz-dimensions (filepath)
  "Return `(WIDTH . HEIGHT)' for the `.svgz' file at FILEPATH."
  (let* ((abs (expand-file-name filepath))
         (cached (org-writenotes--svgz-cache-get abs))
         (meta (if cached
                   (nth 1 cached)
                 (let ((pair (and (file-exists-p abs)
                                  (ignore-errors (org-writenotes--read-and-repair-svgz abs)))))
                   (org-writenotes--extract-svg-meta (cdr pair))))))
    (cons (nth 0 meta) (nth 1 meta))))

(defun org-writenotes--svg-native-width (svg-xml)
  "Return the pixel width librsvg gives SVG-XML before scaling, or nil if unknown.
That is the width of the `write-page' element plus the offset on both sides."
  (when (string-match "<svg\\b[^>]*\\bclass=\"write-page\"[^>]*>" svg-xml)
    (let* ((tag (match-string 0 svg-xml))
           (w (and (string-match "[ \t\n]width=\"\\([0-9.]+\\)\\(?:px\\)?\"" tag)
                   (string-to-number (match-string 1 tag))))
           (x (if (string-match "[ \t\n]x=\"\\(-?[0-9.]+\\)" tag)
                  (string-to-number (match-string 1 tag))
                0)))
      (and w (> w 0) (+ w (* 2 x))))))

(defun org-writenotes--inline-scale (native-width props)
  "Return the factor by which an image NATIVE-WIDTH px wide is shown given PROPS.
PROPS is the `create-image' property list; return nil when it cannot be told."
  (let ((width (plist-get props :width))
        (max-width (plist-get props :max-width)))
    (cond ((not (and (numberp native-width) (> native-width 0))) nil)
          ((numberp width) (/ (float width) native-width))
          ((numberp max-width) (min 1.0 (/ (float max-width) native-width)))
          (t 1.0))))

(defun org-writenotes--compensate-nonscaling-strokes (svg-xml scale)
  "Return SVG-XML with its `ruleline' strokes adjusted for display SCALE.
The tablet draws the page template (ruling, grid, dots) with
`vector-effect: non-scaling-stroke', a fixed width in screen pixels, but
librsvg ignores that and shrinks the lines with the image.  Stroke widths in
those groups are divided by SCALE so they come out at the same pixel width as
in the app.  When SCALE is below 1 their stroke opacity is multiplied by SCALE,
so a line carries the same amount of ink as when librsvg thinned it: wider but
not darker.  Pen strokes are filled outlines and scale correctly, so they are
left alone."
  (if (or (not (numberp scale)) (<= scale 0) (= scale 1.0))
      svg-xml
    (let ((factor (/ 1.0 scale))
          (fade (min 1.0 scale)))
      (with-temp-buffer
        (insert svg-xml)
        (goto-char (point-min))
        (while (re-search-forward
                "<g\\b[^>]*\\bclass=\"[^\"]*\\bruleline\\b[^\"]*\"[^>]*>" nil t)
          (let ((beg (match-beginning 0))
                (tag-end (copy-marker (match-end 0)))
                (depth 1))
            ;; Find the matching </g>, allowing for nested groups.
            (while (and (> depth 0) (re-search-forward "<g\\b\\|</g>" nil t))
              (setq depth (if (string= (match-string 0) "</g>") (1- depth) (1+ depth))))
            (let ((end (copy-marker (point))))
              (save-restriction
                (narrow-to-region beg end)
                (goto-char (point-min))
                (while (re-search-forward "stroke-width=\"\\([0-9.]+\\)\"" nil t)
                  (replace-match
                   (format "stroke-width=\"%.4g\""
                           (* factor (string-to-number (match-string 1))))
                   t t))
                (when (< fade 1.0)
                  (goto-char (point-min))
                  (while (re-search-forward "stroke-opacity=\"\\([0-9.]+\\)\"" nil t)
                    (replace-match
                     (format "stroke-opacity=\"%.4g\""
                             (* fade (string-to-number (match-string 1))))
                     t t))
                  ;; A group without its own opacity is fully opaque: fade it too.
                  (goto-char (point-min))
                  (unless (re-search-forward "stroke-opacity=" tag-end t)
                    (goto-char (1- tag-end))
                    (insert (format " stroke-opacity=\"%.4g\"" fade)))))
              (goto-char end)
              (set-marker end nil)
              (set-marker tag-end nil))))
        (buffer-string)))))

(defun org-writenotes--create-image-svgz-advice (orig-fun file-or-data &optional type data-p &rest props)
  "Render `.svgz' files through `create-image' as native `svg' images.
ORIG-FUN is the original function and FILE-OR-DATA, TYPE, DATA-P and
PROPS are the `create-image' arguments.  Colors adapt to the theme and
`org-writenotes-inline-max-width' scaling applies if configured."
  (if (and (not data-p)
           (stringp file-or-data)
           (save-match-data (string-match-p "\\.svgz\\'" (downcase file-or-data)))
           (file-exists-p file-or-data))
      (let* ((abs-file (expand-file-name file-or-data))
             (cached-live (and org-writenotes-live-stroke-preview
                               (gethash abs-file org-writenotes--live-svg-cache)))
             (cached-mtime (and (not cached-live)
                                (fboundp 'org-writenotes--cached-svg-for-file)
                                (ignore-errors (org-writenotes--cached-svg-for-file abs-file))))
             (pair (unless (or cached-live cached-mtime)
                     (ignore-errors (org-writenotes--read-and-repair-svgz abs-file))))
             (svg-xml (or cached-live cached-mtime (cdr pair)))
             (final-props
              (if (and org-writenotes-inline-max-width
                       (not (plist-member props :width))
                       (not (plist-member props :max-width)))
                  (append props (list :max-width org-writenotes-inline-max-width))
                props)))
        (when (and (not cached-live)
                   (not cached-mtime)
                   (stringp svg-xml)
                   (> (length svg-xml) 0)
                   (fboundp 'org-writenotes--put-cached-svg-for-file))
          (ignore-errors (org-writenotes--put-cached-svg-for-file abs-file svg-xml)))
        (if (and (stringp svg-xml)
                 (> (length svg-xml) 0)
                 (save-match-data (string-match-p "<svg" svg-xml)))
            (let ((adapted-xml (or (ignore-errors (org-writenotes--adapt-svg-xml-for-theme svg-xml))
                                   svg-xml)))
              (apply orig-fun
                     (org-writenotes--compensate-nonscaling-strokes
                      adapted-xml
                      (org-writenotes--inline-scale
                       (org-writenotes--svg-native-width svg-xml) final-props))
                     'svg t final-props))
          (apply orig-fun file-or-data 'svg nil final-props)))
    (apply orig-fun file-or-data type data-p props)))

(defun org-writenotes--org-export-unpack-svgz (backend)
  "Unpack `.svgz' links to inline `<svg>' or `.svg' files for export to BACKEND."
  (when (memq backend '(html latex md))
    (let ((inline-html (if (boundp 'org-writenotes-html-inline-svgz)
                           org-writenotes-html-inline-svgz
                         t)))
      (save-excursion
        (goto-char (point-min))
        (while (re-search-forward "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" nil t)
          (let* ((rel-path (match-string 1))
                 (abs-path (expand-file-name rel-path default-directory)))
            (when (file-exists-p abs-path)
              (let* ((pair (ignore-errors (org-writenotes--read-and-repair-svgz abs-path)))
                     (svg-xml (cdr pair)))
                (when (and (stringp svg-xml) (string-match-p "<svg" svg-xml))
                  (if (and (eq backend 'html) inline-html)
                      (let ((clean-svg (replace-regexp-in-string
                                        "\\`<\\?xml[^>]*>\\s-*" "" svg-xml)))
                        (replace-match (format "#+BEGIN_EXPORT html\n%s\n#+END_EXPORT" clean-svg) t t))
                    (let ((unpacked-svg (concat (file-name-sans-extension abs-path) ".svg")))
                      (org-writenotes--write-raw-bytes
                       unpacked-svg
                       (if (multibyte-string-p svg-xml)
                           (encode-coding-string svg-xml 'utf-8)
                         svg-xml))
                      (replace-match (format "[[file:%s]]" (file-relative-name unpacked-svg default-directory)) t t))))))))))))

(defun org-writenotes--refresh-stale-window-buffers (&optional _)
  "Refresh inline images in newly visible Org buffers whose theme payload is stale."
  (when org-writenotes--last-theme-payload
    (dolist (win (window-list nil 'no-minibuf))
      (let ((buf (window-buffer win)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (and (derived-mode-p 'org-mode)
                       (bound-and-true-p org-inline-image-overlays)
                       (not (equal org-writenotes--buffer-theme-payload
                                   org-writenotes--last-theme-payload)))
              (setq org-writenotes--buffer-theme-payload
                    org-writenotes--last-theme-payload)
              (ignore-errors (org-writenotes--display-inline-images t t)))))))))

(defun org-writenotes--refresh-inline-image (&optional saved-path)
  "Refresh inline images in visible Org buffers.
If SAVED-PATH is non-nil, only invalidate caches and refresh overlays
matching that specific file instead of flushing the global image cache."
  (let* ((abs-saved (when saved-path (expand-file-name saved-path)))
         (bare-saved (when abs-saved (file-name-nondirectory abs-saved)))
         (gui-frame (or (org-writenotes--gui-frame) (selected-frame)))
         (payload (or org-writenotes--last-theme-payload
                      (org-writenotes--current-theme-payload))))
    (if abs-saved
        (progn
          (when (boundp 'org-writenotes--mtime-image-cache)
            (remhash abs-saved org-writenotes--mtime-image-cache))
          (when (boundp 'org-writenotes--live-svg-cache)
            (remhash abs-saved org-writenotes--live-svg-cache)))
      (when (fboundp 'clear-image-cache)
        (ignore-errors (clear-image-cache))))
    (with-selected-frame gui-frame
      (dolist (buf (buffer-list))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (and (derived-mode-p 'org-mode)
                       (get-buffer-window buf 'visible))
              (if (not abs-saved)
                  (progn
                    (setq org-writenotes--buffer-theme-payload payload)
                    (ignore-errors (org-writenotes--display-inline-images t t)))
                (let ((matched-ov nil)
                      (buf-dir (if (buffer-file-name)
                                   (file-name-directory (buffer-file-name))
                                 default-directory)))
                  (when (bound-and-true-p org-inline-image-overlays)
                    (dolist (ov (copy-sequence org-inline-image-overlays))
                      (when (and (overlayp ov) (overlay-buffer ov))
                        (let* ((ov-beg (overlay-start ov))
                               (ov-end (overlay-end ov))
                               (ov-text (buffer-substring-no-properties ov-beg ov-end)))
                          (when (and (string-match-p (regexp-quote bare-saved) ov-text)
                                     (or (not (string-match "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)" ov-text))
                                         (equal (expand-file-name (match-string 1 ov-text) buf-dir) abs-saved)
                                         (equal (file-name-nondirectory (match-string 1 ov-text)) bare-saved)))
                            (setq matched-ov t)
                            (when (fboundp 'image-flush)
                              (let ((disp (overlay-get ov 'display)))
                                (when (and (consp disp) (eq (car disp) 'image))
                                  (ignore-errors (image-flush disp)))))
                            (ignore-errors (org-writenotes--display-inline-images t t ov-beg ov-end)))))))
                  (unless matched-ov
                    (save-excursion
                      (goto-char (point-min))
                      (while (search-forward bare-saved nil t)
                        (ignore-errors
                          (org-writenotes--display-inline-images
                           t t (line-beginning-position) (line-end-position)))))))))))))
    (when abs-saved
      (redisplay))))

(defun org-writenotes--slugify (title)
  "Convert Org heading TITLE into a clean filename slug."
  (let* ((clean (downcase (replace-regexp-in-string "[^a-zA-Z0-9]+" "-" (or title "note"))))
         (trimmed (replace-regexp-in-string "\\`-+\\|-+\\'" "" clean)))
    (if (string-empty-p trimmed)
        "note"
      (substring trimmed 0 (min 28 (length trimmed))))))

(defun org-writenotes--create-blank-svgz (filepath width height &optional x-ruling y-ruling)
  "Write a blank Stylus Labs Write SVG/SVGZ template to FILEPATH.
WIDTH and HEIGHT set the canvas size; X-RULING and Y-RULING the grid."
  (let* ((w (or width org-writenotes-default-canvas-width))
         (h (or height org-writenotes-default-canvas-height))
         (xr (or x-ruling 40))
         (yr (or y-ruling 40))
         (svg-xml
          (format
           (concat
            "<svg id=\"write-document\" xmlns=\"http://www.w3.org/2000/svg\" "
            "xmlns:xlink=\"http://www.w3.org/1999/xlink\" "
            "width=\"%dpx\" height=\"%dpx\" viewBox=\"0 0 %d %d\">\n"
            "  <svg class=\"write-page\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">\n"
            "    <g class=\"write-content write-v3\" xruling=\"%d\" yruling=\"%d\" marginLeft=\"0\" papercolor=\"#FFFDF8\" rulecolor=\"#4A90E233\">\n"
            "      <g class=\"ruleline\">\n"
            "        <rect class=\"pagebg\" x=\"0\" y=\"0\" width=\"%d\" height=\"%d\" fill=\"#FFFDF8\"/>\n"
            "      </g>\n"
            "    </g>\n"
            "  </svg>\n"
            "</svg>\n")
           w h w h w h w h xr yr w h))
         (raw-bytes
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert (encode-coding-string svg-xml 'utf-8))
            (when (executable-find "gzip")
              (call-process-region (point-min) (point-max) "gzip" t t nil "-c" "-9"))
            (buffer-string))))
    (org-writenotes--write-raw-bytes filepath raw-bytes)
    filepath))

(defun org-writenotes--file-stat (path)
  "Return `(MTIME . SIZE)' for PATH, or nil."
  (let ((attrs (file-attributes path)))
    (when attrs
      (cons (file-attribute-modification-time attrs) (file-attribute-size attrs)))))

(defun org-writenotes--svgz-cache-get (path)
  "Return cached `(STAT META BASE64 ETAG)' for PATH if the file is unchanged."
  (let ((hit (gethash path org-writenotes--svgz-cache)))
    (when (and hit (equal (car hit) (org-writenotes--file-stat path)))
      hit)))

(defun org-writenotes--svgz-cache-put (path meta b64 &optional etag)
  "Remember META, B64, and ETAG for the current on-disk state of PATH."
  (when (> (hash-table-count org-writenotes--svgz-cache) 64)
    (clrhash org-writenotes--svgz-cache))
  (when-let* ((stat (org-writenotes--file-stat path)))
    (puthash path (list stat meta b64 etag) org-writenotes--svgz-cache)))

(provide 'org-writenotes-svgz)
;;; org-writenotes-svgz.el ends here
