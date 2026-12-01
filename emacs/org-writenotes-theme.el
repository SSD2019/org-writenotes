;;; org-writenotes-theme.el --- Org-WriteNotes: Theme detection and SVG colour adaptation -*- lexical-binding: t; -*-

;;; Commentary:

;; Detects whether Emacs uses a dark theme and recolours sketch SVGs to match.

;;; Code:

(require 'org-writenotes-core)

(defun org-writenotes--hex-color-dark-p (hex-str)
  "Return t if HEX-STR (e.g. \"#1E293B\") has dark relative luminance (< 128)."
  (save-match-data
    (when (and (stringp hex-str)
               (string-match "\\`#\\([0-9A-Fa-f]\\{2\\}\\)\\([0-9A-Fa-f]\\{2\\}\\)\\([0-9A-Fa-f]\\{2\\}\\)" hex-str))
      (let* ((r (string-to-number (match-string 1 hex-str) 16))
             (g (string-to-number (match-string 2 hex-str) 16))
             (b (string-to-number (match-string 3 hex-str) 16))
             (lum (/ (+ (* r 299) (* g 587) (* b 114)) 1000)))
        (< lum 128)))))

(defun org-writenotes--normalize-hex-color (color &optional fallback)
  "Normalize COLOR to a 6-digit `#RRGGBB' hex string, or return FALLBACK."
  (save-match-data
    (cond
     ((or (null color)
          (not (stringp color))
          (string-empty-p color)
          (string-prefix-p "unspecified" (downcase color)))
      fallback)
     ((string-match "\\`#\\([0-9A-Fa-f]\\{6\\}\\)\\(?:[0-9A-Fa-f]\\{2\\}\\)?\\'" color)
      (concat "#" (upcase (match-string 1 color))))
     ((string-match "\\`#\\([0-9A-Fa-f]\\)\\([0-9A-Fa-f]\\)\\([0-9A-Fa-f]\\)\\'" color)
      (let ((r (upcase (match-string 1 color)))
            (g (upcase (match-string 2 color)))
            (b (upcase (match-string 3 color))))
        (concat "#" r r g g b b)))
     ((and (fboundp 'color-values)
           (ignore-errors (color-values color)))
      (let ((rgb (ignore-errors (color-values color))))
        (if (and (consp rgb) (>= (length rgb) 3))
            (format "#%02X%02X%02X"
                    (ash (nth 0 rgb) -8)
                    (ash (nth 1 rgb) -8)
                    (ash (nth 2 rgb) -8))
          fallback)))
     (t fallback))))

(defun org-writenotes--gui-frame ()
  "Return an active graphic frame if one exists (for `emacs --daemon'), or nil."
  (if (display-graphic-p (selected-frame))
      (selected-frame)
    (cl-find-if #'display-graphic-p (frame-list))))

(defun org-writenotes--emacs-is-dark-p ()
  "Return t if the current Emacs frame has a dark background."
  (let* ((frame (org-writenotes--gui-frame))
         (bg-hex (org-writenotes--normalize-hex-color
                  (face-background 'default frame t) nil)))
    (if bg-hex
        (org-writenotes--hex-color-dark-p bg-hex)
      (eq (frame-parameter frame 'background-mode) 'dark))))

(defun org-writenotes--replace-pagerect-fill (svg-xml new-fill)
  "Replace the `fill' attribute on `.pagebg', `.pagerect', `.write-background', and `#write-doc-background' `<rect>' tags in SVG-XML with NEW-FILL."
  (save-match-data
    (replace-regexp-in-string
     "<rect\\b[^>]*\\(?:\\bclass=\"[^\"]*\\(?:pagebg\\|pagerect\\|write-background\\)[^\"]*\"\\|\\bid=\"write-doc-background\"\\)[^>]*>"
     (lambda (rect-tag)
       (save-match-data
         (if (string-match "\\bfill=\"[^\"]*\"" rect-tag)
             (replace-regexp-in-string "\\bfill=\"[^\"]*\"" (format "fill=\"%s\"" new-fill) rect-tag t t)
           (replace-regexp-in-string "<rect\\b" (format "<rect fill=\"%s\"" new-fill) rect-tag t t))))
     svg-xml t t)))

(defun org-writenotes--current-theme-payload ()
  "Return a plist describing the active Emacs color theme."
  (let* ((frame (org-writenotes--gui-frame))
         (dark-p (org-writenotes--emacs-is-dark-p))
         (raw-bg (org-writenotes--normalize-hex-color
                  (face-background 'default frame t)
                  (if dark-p "#1E293B" "#FFFDF8")))
         (bg (if dark-p
                 (if (org-writenotes--hex-color-dark-p raw-bg) raw-bg "#1E293B")
               (if (org-writenotes--hex-color-dark-p raw-bg) "#FFFDF8" raw-bg)))
         (raw-fg (org-writenotes--normalize-hex-color
                  (face-foreground 'default frame t)
                  (if dark-p "#F8FAFC" "#1E293B")))
         (fg (if dark-p
                 (if (org-writenotes--hex-color-dark-p raw-fg) "#F8FAFC" raw-fg)
               (if (org-writenotes--hex-color-dark-p raw-fg) raw-fg "#1E293B")))
         (accent (org-writenotes--normalize-hex-color
                  (or (face-foreground 'font-lock-keyword-face frame t)
                      (face-foreground 'font-lock-function-name-face frame t))
                  "#38BDF8")))
    `(:isDark ,(if dark-p t :false)
      :bgColor ,bg
      :fgColor ,fg
      :accentColor ,accent)))

(defun org-writenotes--adapt-svg-xml-for-theme (svg-xml)
  "Adapt SVG-XML string to match Emacs's active light/dark theme according to `org-writenotes-inline-theme'."
  (save-match-data
    (let ((clean-xml (if (and (stringp svg-xml) (not (multibyte-string-p svg-xml)))
                         (decode-coding-string svg-xml 'utf-8)
                       svg-xml)))
      (if (or (not (stringp clean-xml))
              (eq org-writenotes-inline-theme 'paper))
          clean-xml
        (let* ((frame (org-writenotes--gui-frame))
               (dark-p (org-writenotes--emacs-is-dark-p))
               (raw-bg (org-writenotes--normalize-hex-color
                        (face-background 'default frame t)
                        (if dark-p "#1E293B" "#FFFDF8")))
               (frame-bg (if dark-p
                             (if (org-writenotes--hex-color-dark-p raw-bg) raw-bg "#1E293B")
                           (if (org-writenotes--hex-color-dark-p raw-bg) "#FFFDF8" raw-bg)))
               (raw-fg (org-writenotes--normalize-hex-color
                        (face-foreground 'default frame t)
                        (if dark-p "#F8FAFC" "#1E293B")))
               (frame-fg (if dark-p
                             (if (org-writenotes--hex-color-dark-p raw-fg) "#F8FAFC" raw-fg)
                           (if (org-writenotes--hex-color-dark-p raw-fg) raw-fg "#1E293B")))
               (paper-color (if (string-match "papercolor=\"\\(#[0-9A-Fa-f]+\\)\"" clean-xml)
                                (org-writenotes--normalize-hex-color (match-string 1 clean-xml) "#FFFDF8")
                              "#FFFDF8"))
               (page-is-dark (org-writenotes--hex-color-dark-p paper-color))
               (adapted clean-xml))
          (cond
           ((eq org-writenotes-inline-theme 'transparent)
            ;; 1. Make .pagebg and .pagerect fill="none" without duplicate attributes
            (setq adapted (org-writenotes--replace-pagerect-fill adapted "none"))
            ;; 2. Adapt strokes so they remain visible against the active Emacs background
            (if dark-p
                (unless page-is-dark
                  (setq adapted (replace-regexp-in-string
                                 "fill=\"\\(?:#\\(?:1[eE]293[bB]\\|000000\\|000\\)\\|black\\)\""
                                 (format "fill=\"%s\"" frame-fg) adapted t t))
                  (setq adapted (replace-regexp-in-string
                                 "stroke=\"\\(?:#\\(?:1[eE]293[bB]\\|000000\\|000\\)\\|black\\)\""
                                 (format "stroke=\"%s\"" frame-fg) adapted t t))
                  (setq adapted (replace-regexp-in-string
                                 "stroke=\"#\\(?:4[aA]90[eE]2\\|0000[fF][fF]\\)\""
                                 "stroke=\"#334155\"" adapted t t)))
              (setq adapted (replace-regexp-in-string
                             "fill=\"\\(?:#\\(?:[fF]\\{6\\}\\|[fF]\\{3\\}\\|[fF]8[fF][aA][fF][cC]\\|[cC][dD][dD]6[fF]4\\|[bB]2[bB]2[bB]2\\)\\|white\\)\""
                             (format "fill=\"%s\"" frame-fg) adapted t t))
              (setq adapted (replace-regexp-in-string
                             "stroke=\"\\(?:#\\(?:[fF]\\{6\\}\\|[fF]\\{3\\}\\|[fF]8[fF][aA][fF][cC]\\|[cC][dD][dD]6[fF]4\\|[bB]2[bB]2[bB]2\\)\\|white\\)\""
                             (format "stroke=\"%s\"" frame-fg) adapted t t))
              (setq adapted (org-writenotes--replace-pagerect-fill adapted "none"))))

           ((and (eq org-writenotes-inline-theme 'auto) dark-p)
            ;; 1. First adapt standard black/dark strokes to light frame foreground
            ;;    (before changing .pagerect so dark frame-bg on .pagerect is never re-matched)
            (setq adapted (replace-regexp-in-string
                           "fill=\"\\(?:#\\(?:1[eE]293[bB]\\|000000\\|000\\)\\|black\\)\""
                           (format "fill=\"%s\"" frame-fg) adapted t t))
            (setq adapted (replace-regexp-in-string
                           "stroke=\"\\(?:#\\(?:1[eE]293[bB]\\|000000\\|000\\)\\|black\\)\""
                           (format "stroke=\"%s\"" frame-fg) adapted t t))
            ;; 2. Always restore page background rects (.pagebg / .pagerect / #write-doc-background)
            ;;    so neither light paper nor dark .pagerect (fill="#000000") stays clobbered with frame-fg
            (setq adapted (org-writenotes--replace-pagerect-fill
                           adapted (if page-is-dark paper-color frame-bg)))
            (unless page-is-dark
              (setq adapted (replace-regexp-in-string
                             "papercolor=\"#[0-9A-Fa-f]+\""
                             (format "papercolor=\"%s\"" frame-bg) adapted t t))
              ;; 3. Soften ruling lines in dark mode
              (setq adapted (replace-regexp-in-string
                             "stroke=\"#\\(?:4[aA]90[eE]2\\|0000[fF][fF]\\)\""
                             "stroke=\"#334155\"" adapted t t))
              (setq adapted (replace-regexp-in-string
                             "rulecolor=\"#4[aA]90[eE]2[0-9A-Fa-f]*\""
                             "rulecolor=\"#33415544\"" adapted t t))))

           ((and (eq org-writenotes-inline-theme 'auto) (not dark-p))
            ;; In light mode, ensure white/light-foreground strokes remain visible on light paper,
            ;; then always restore .pagerect / .pagebg / #write-doc-background so fill="#FFFFFF"
            ;; on the page background rect is never left replaced with frame-fg.
            (setq adapted (replace-regexp-in-string
                           "fill=\"\\(?:#\\(?:[fF]\\{6\\}\\|[fF]\\{3\\}\\|[fF]8[fF][aA][fF][cC]\\|[cC][dD][dD]6[fF]4\\|[bB]2[bB]2[bB]2\\)\\|white\\)\""
                           (format "fill=\"%s\"" frame-fg) adapted t t))
            (setq adapted (replace-regexp-in-string
                           "stroke=\"\\(?:#\\(?:[fF]\\{6\\}\\|[fF]\\{3\\}\\|[fF]8[fF][aA][fF][cC]\\|[cC][dD][dD]6[fF]4\\|[bB]2[bB]2[bB]2\\)\\|white\\)\""
                           (format "stroke=\"%s\"" frame-fg) adapted t t))
            (setq adapted (org-writenotes--replace-pagerect-fill
                           adapted (if page-is-dark frame-bg paper-color)))
            (when page-is-dark
              (setq adapted (replace-regexp-in-string
                             "papercolor=\"#[0-9A-Fa-f]+\""
                             (format "papercolor=\"%s\"" frame-bg) adapted t t)))))
          adapted)))))

(defun org-writenotes--extract-svg-meta (svg-xml)
  "Extract width, height, xRuling, yRuling from SVG-XML string.
Returns `(WIDTH HEIGHT XRULING YRULING PAPERCOLOR RULECOLOR RULINGSTYLE)'."
  (save-match-data
    (let ((w org-writenotes-default-canvas-width)
          (h org-writenotes-default-canvas-height)
          (xr 40)
          (yr 40)
          (paper nil)
          (rule nil)
          (style nil))
      (when (stringp svg-xml)
        ;; Match <svg ... width="1200px" height="600px" ...> or viewBox
        (if (string-match "<svg[^>]+width=\"\\([0-9]+\\)\\(?:px\\)?\"[^>]+height=\"\\([0-9]+\\)\\(?:px\\)?\"" svg-xml)
            (setq w (string-to-number (match-string 1 svg-xml))
                  h (string-to-number (match-string 2 svg-xml)))
          (when (string-match "viewBox=\"[0-9.]+\\s-+[0-9.]+\\s-+\\([0-9.]+\\)\\s-+\\([0-9.]+\\)\"" svg-xml)
            (setq w (truncate (string-to-number (match-string 1 svg-xml)))
                  h (truncate (string-to-number (match-string 2 svg-xml))))))
        ;; Match write-content attributes
        (when (string-match "xruling=\"\\([0-9]+\\)\"" svg-xml)
          (setq xr (string-to-number (match-string 1 svg-xml))))
        (when (string-match "yruling=\"\\([0-9]+\\)\"" svg-xml)
          (setq yr (string-to-number (match-string 1 svg-xml))))
        (when (string-match "papercolor=\"\\(#[0-9A-Fa-f]+\\)\"" svg-xml)
          (setq paper (match-string 1 svg-xml)))
        (when (string-match "rulecolor=\"\\(#[0-9A-Fa-f]+\\)\"" svg-xml)
          (setq rule (match-string 1 svg-xml)))
        (when (string-match "rulingstyle=\"\\([a-zA-Z0-9_]+\\)\"" svg-xml)
          (setq style (match-string 1 svg-xml))))
      (list w h xr yr paper rule style))))

(defcustom org-writenotes-adb-watchdog-interval 10
  "Interval in seconds to asynchronously maintain `adb reverse' when no client is connected.
Set to nil to disable periodic ADB tunnel maintenance."
  :type '(choice integer (const nil))
  :group 'org-writenotes)

(defvar org-writenotes--pushed-history nil
  "Recent history of pushed Org node summary plists (most recent first).")

(defvar org-writenotes--adb-watchdog-timer nil
  "Background timer that keeps `adb reverse' active while waiting for tablet connection.")

(defvar org-writenotes--adb-proc nil
  "In-flight async process for `adb reverse'.")

(provide 'org-writenotes-theme)
;;; org-writenotes-theme.el ends here
