;;; org-writenotes.el --- Companion tablet handwriting app integration for Org-mode -*- lexical-binding: t; -*-

;; Author: Org-WriteNotes Contributors
;; Maintainer: Org-WriteNotes Contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (org "9.5"))
;; Keywords: outlines, hypermedia, multimedia, tools
;; URL: https://github.com/styluslabs/Write

;;; Commentary:
;;
;; `org-writenotes' pairs GNU Emacs with the Org-WriteNotes Android tablet
;; companion app (powered by the Stylus Labs Write C++ engine).
;;
;; Features:
;; - Built-in zero-dependency RFC 6455 WebSocket + JSON-RPC 2.0 server
;; - One-command ADB USB reverse port forwarding (`M-x org-writenotes-connect-adb')
;; - Network QR pairing (`M-x org-writenotes-pair-qr')
;; - Common-directory `.svgz' storage with native Emacs inline image rendering
;; - Block-interleaved Org AST serializer & mutator (headings, checklists,
;;   paragraphs, and expanding `.svgz' ink blocks)
;; - Live `org-writenotes-follow-mode' to push the current Org subtree to the tablet.

;;; Code:

;; Make the sibling modules loadable even when this file is loaded by path.
(eval-and-compile
  (let ((dir (file-name-directory (or load-file-name byte-compile-current-file
                                      buffer-file-name))))
    (when dir (add-to-list 'load-path dir))))

;; `require' skips modules that are already loaded, so loading this file again
;; (e.g. with `load-file' after an update) has to reload them itself.
(when (featurep 'org-writenotes)
  (let ((load-prefer-newer t))
    (dolist (module '(core theme svgz parse ws ocr handlers server))
      (load (format "org-writenotes-%s" module) nil t))))

(require 'org-writenotes-core)
(require 'org-writenotes-theme)
(require 'org-writenotes-svgz)
(require 'org-writenotes-parse)
(require 'org-writenotes-ws)
(require 'org-writenotes-ocr)
(require 'org-writenotes-handlers)
(require 'org-writenotes-server)

(declare-function bookmark-get-filename "bookmark" (bookmark-name-or-record))
(declare-function bookmark-get-position "bookmark" (bookmark-name-or-record))

(defvar org-writenotes--last-followed-node nil
  "Node id last pushed by `org-writenotes-follow-mode'.")

(defun org-writenotes--apply-theme-change (&optional force)
  "Apply the current Emacs theme to visible inline sketches and notify tablets.
When FORCE is nil, skip the refresh if the theme payload has not changed."
  (setq org-writenotes--theme-change-timer nil)
  (let* ((payload (org-writenotes--current-theme-payload))
         (current-dark (eq (plist-get payload :isDark) t)))
    (when (or force (not (equal payload org-writenotes--last-theme-payload)))
      (setq org-writenotes--last-theme-is-dark current-dark
            org-writenotes--last-theme-payload payload)
      (org-writenotes--refresh-inline-image)
      (when org-writenotes--clients
        (org-writenotes--broadcast-notification
         "emacs.themeChanged"
         payload)))))

(defun org-writenotes-notify-theme-changed (&rest _)
  "Coalesce theme-change hooks and broadcast `emacs.themeChanged' to tablets."
  (if noninteractive
      (org-writenotes--apply-theme-change t)
    (when (timerp org-writenotes--theme-change-timer)
      (cancel-timer org-writenotes--theme-change-timer))
    (setq org-writenotes--theme-change-timer
          (run-with-idle-timer 0 nil #'org-writenotes--apply-theme-change))))

(defun org-writenotes--register-theme-hooks ()
  "Register theme-change hooks and advices so inline `.svgz' previews stay in sync."
  (if (and (boundp 'enable-theme-functions)
           (boundp 'disable-theme-functions))
      (progn
        (add-hook 'enable-theme-functions #'org-writenotes-notify-theme-changed)
        (add-hook 'disable-theme-functions #'org-writenotes-notify-theme-changed)
        (advice-remove 'load-theme #'org-writenotes-notify-theme-changed)
        (advice-remove 'enable-theme #'org-writenotes-notify-theme-changed)
        (advice-remove 'disable-theme #'org-writenotes-notify-theme-changed))
    (when (boundp 'after-load-theme-hook)
      (add-hook 'after-load-theme-hook #'org-writenotes-notify-theme-changed))
    (advice-add 'load-theme :after #'org-writenotes-notify-theme-changed)
    (advice-add 'enable-theme :after #'org-writenotes-notify-theme-changed)
    (advice-add 'disable-theme :after #'org-writenotes-notify-theme-changed))
  (when (boundp 'window-buffer-change-functions)
    (add-hook 'window-buffer-change-functions #'org-writenotes--refresh-stale-window-buffers)))

;;;###autoload
(defun org-writenotes-enable-svgz-inline-images ()
  "Register `.svgz' in Emacs image mode and Org inline image regexps."
  (interactive)
  ;; Register .svgz with Emacs's librsvg image loader and magic header table
  (when (boundp 'image-type-file-name-regexps)
    (add-to-list 'image-type-file-name-regexps '("\\.svgz\\'" . svg)))
  (when (boundp 'image-type-header-regexps)
    (add-to-list 'image-type-header-regexps '("\\`\x1f\x8b" . svg)))
  (add-to-list 'image-file-name-extensions "svgz")
  (when (and (boundp 'org-image-file-name-regexp)
             (fboundp 'image-file-name-regexp))
    (setq org-image-file-name-regexp (image-file-name-regexp)))
  (advice-add 'create-image :around #'org-writenotes--create-image-svgz-advice)
  (add-hook 'org-open-at-point-functions #'org-writenotes--open-at-point-h)
  (when (boundp 'org-export-before-parsing-functions)
    (add-hook 'org-export-before-parsing-functions #'org-writenotes--org-export-unpack-svgz))
  (org-writenotes--register-theme-hooks)
  (let ((gui-frame (org-writenotes--gui-frame))
        (payload (org-writenotes--current-theme-payload)))
    (setq org-writenotes--last-theme-payload payload)
    (when gui-frame
      (with-selected-frame gui-frame
        (dolist (buf (buffer-list))
          (with-current-buffer buf
            (when (and (derived-mode-p 'org-mode)
                       (get-buffer-window buf 'visible))
              (setq org-writenotes--buffer-theme-payload payload)
              (ignore-errors (org-writenotes--display-inline-images t t))))))))
  (when (called-interactively-p 'interactive)
    (message "[Org-WriteNotes] Enabled inline .svgz rendering.")))

(defun org-writenotes--ensure-server-and-adb ()
  "Ensure the WebSocket server is listening and ADB reverse forwarding is active."
  (unless (and org-writenotes--server-proc
               (process-live-p org-writenotes--server-proc))
    (org-writenotes-start-server))
  (unless (timerp org-writenotes--adb-watchdog-timer)
    (org-writenotes--start-adb-watchdog))
  (setq org-writenotes--clients
        (cl-remove-if-not #'process-live-p org-writenotes--clients))
  (when (null org-writenotes--clients)
    (org-writenotes--ensure-adb-reverse-async nil)))

(defun org-writenotes--generate-token ()
  "Generate a 256-bit (64 lowercase hex character) random session token.
Read 32 random bytes from `/dev/urandom' when available, falling back to
a SHA-256 hash on non-POSIX systems."
  (or (when (file-readable-p "/dev/urandom")
        (ignore-errors
          (let ((file-name-handler-alist nil)
                (coding-system-for-read 'no-conversion))
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert-file-contents-literally "/dev/urandom" nil nil 32)
              (let ((bytes (buffer-string)))
                (when (= (length bytes) 32)
                  (mapconcat (lambda (b) (format "%02x" b)) bytes "")))))))
      (secure-hash 'sha256
                   (format "%s-%s-%s-%s"
                           (random t) (float-time)
                           (current-time-string) (emacs-pid)))))

;;;###autoload
(defun org-writenotes-start-server ()
  "Start the Org-WriteNotes WebSocket JSON-RPC server."
  (interactive)
  (org-writenotes-enable-svgz-inline-images)
  (when (and org-writenotes--server-proc
             (process-live-p org-writenotes--server-proc))
    (delete-process org-writenotes--server-proc))
  (unless (and (stringp org-writenotes--session-token)
               (not (string-empty-p org-writenotes--session-token)))
    (setq org-writenotes--session-token (org-writenotes--generate-token)))
  (setq org-writenotes--server-proc
        (make-network-process
         :name "org-writenotes-server"
         :server t
         :host org-writenotes-host
         :service org-writenotes-port
         :family 'ipv4
         :coding 'binary
         :noquery t
         :filter #'org-writenotes--client-filter
         :sentinel #'org-writenotes--client-sentinel))
  (setq org-writenotes--bound-host org-writenotes-host)
  (org-writenotes--start-adb-watchdog)
  (org-writenotes--ensure-adb-reverse-async nil)
  (message "[Org-WriteNotes] Server listening on ws://%s:%d"
           org-writenotes-host org-writenotes-port))

;;;###autoload
(defun org-writenotes-stop-server ()
  "Stop the Org-WriteNotes server and disconnect clients."
  (interactive)
  (org-writenotes--ocr-shutdown)
  (when (timerp org-writenotes--adb-watchdog-timer)
    (cancel-timer org-writenotes--adb-watchdog-timer)
    (setq org-writenotes--adb-watchdog-timer nil))
  (dolist (c org-writenotes--clients)
    (when (process-live-p c) (delete-process c)))
  (setq org-writenotes--clients nil)
  (when (and org-writenotes--server-proc
             (process-live-p org-writenotes--server-proc))
    (delete-process org-writenotes--server-proc))
  (setq org-writenotes--server-proc nil)
  (message "[Org-WriteNotes] Server stopped."))

;;;###autoload
(defun org-writenotes-connect-adb ()
  "Start the server and configure `adb reverse' for zero-config USB tablet pairing."
  (interactive)
  (unless (and org-writenotes--server-proc
               (process-live-p org-writenotes--server-proc))
    (org-writenotes-start-server))
  (org-writenotes--ensure-adb-reverse-async t))

;;;###autoload
(defun org-writenotes-pair-qr ()
  "Show a LAN / Tailscale pairing QR code and JSON payload for a wireless tablet."
  (interactive)
  (unless (and (stringp org-writenotes--session-token)
               (not (string-empty-p org-writenotes--session-token)))
    (setq org-writenotes--session-token (org-writenotes--generate-token)))
  (setq org-writenotes-host "0.0.0.0")
  (unless (and org-writenotes--server-proc
               (process-live-p org-writenotes--server-proc)
               (equal org-writenotes--bound-host "0.0.0.0"))
    (org-writenotes-start-server))
  (let* ((ip (or (org-writenotes--detect-lan-ip) "127.0.0.1"))
         (ws-url (format "ws://%s:%d" ip org-writenotes-port))
         (qr-json (json-serialize
                   `(:v 1 :url ,ws-url :token ,(or org-writenotes--session-token ""))))
         (buf (get-buffer-create "*Org-WriteNotes Pairing*")))
    (with-current-buffer buf
      (read-only-mode -1)
      (erase-buffer)
      (insert "=== Org-WriteNotes Wireless LAN / Tailscale Pairing ===\n\n")
      (insert (format "WebSocket URL : %s\n" ws-url))
      (insert (format "Session Token : %s\n" (or org-writenotes--session-token "")))
      (insert (format "QR Payload    : %s\n\n" qr-json))
      (when (executable-find "qrencode")
        (insert (shell-command-to-string
                 (format "qrencode -t UTF8 %s" (shell-quote-argument qr-json))))
        (insert "\n"))
      (read-only-mode 1))
    (pop-to-buffer buf)))

(defun org-writenotes--refile-advice (orig-fun &rest args)
  "Keep the tablet's active node in sync when ORIG-FUN (`org-refile') relocates it.
ARGS are passed to ORIG-FUN unchanged.  A refile changes the node id
\(file and/or line), so pending sketch commits from the tablet would
otherwise be resolved against the previous location.  The heading is
given a stable :ID: before the move and the new id is pushed after."
  (let ((src-id (and org-writenotes--clients
                     (derived-mode-p 'org-mode)
                     org-writenotes--active-node-id
                     (ignore-errors
                       (save-excursion
                         (org-back-to-heading t)
                         (let ((cur-id (org-writenotes--node-id-at-point nil)))
                           (when (equal cur-id org-writenotes--active-node-id)
                             (org-writenotes--node-id-at-point t))))))))
    (prog1 (apply orig-fun args)
      (when (and src-id (not (car args)))
        (ignore-errors
          (when (and (fboundp 'bookmark-get-bookmark)
                     (bookmark-get-bookmark "org-refile-last-stored" 'noerror))
            (let* ((rec (bookmark-get-bookmark "org-refile-last-stored"))
                   (file (bookmark-get-filename rec))
                   (pos (bookmark-get-position rec)))
              (with-current-buffer (find-file-noselect file)
                (save-excursion
                  (save-restriction
                    (widen)
                    (goto-char pos)
                    (org-back-to-heading t)
                    (let ((nid (org-writenotes--node-id-at-point t)))
                      (setq org-writenotes--active-node-id nid
                            org-writenotes--last-followed-node nid)
                      (org-writenotes--broadcast-notification
                       "emacs.focusNode" (org-writenotes--parse-subtree-at-point)))))))))))))

(advice-add 'org-refile :around #'org-writenotes--refile-advice)

;;;###autoload
(defun org-writenotes-push-node ()
  "Push the Org subtree at point to the connected Android tablet."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "Not in an org-mode buffer"))
  (org-writenotes--ensure-server-and-adb)
  (save-excursion
    (org-back-to-heading t)
    (setq org-writenotes--active-node-id (org-writenotes--node-id-at-point t))
    (setq org-writenotes--last-followed-node org-writenotes--active-node-id)
    (let ((snapshot (org-writenotes--parse-subtree-at-point)))
      (org-writenotes--broadcast-notification "emacs.focusNode" snapshot)
      (message "[Org-WriteNotes] Pushed node '%s' to tablet."
               (plist-get (plist-get snapshot :header) :title)))))

;;;###autoload
(defun org-writenotes-insert-sketch ()
  "Insert a new `.svgz' sketch block at point and open it on the tablet."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "Not in an org-mode buffer"))
  (org-writenotes--ensure-server-and-adb)
  (let ((cursor-pos (point)))
    (save-excursion
      (org-back-to-heading t)
      (let* ((node-id (org-writenotes--node-id-at-point t))
             (beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end))
             (body-start (save-excursion (org-writenotes--goto-body-start beg body-end) (point)))
             (after-line (cond
                          ((< cursor-pos body-start) 0)
                          ((< cursor-pos body-end) (line-number-at-pos cursor-pos))
                          (t nil)))
             (params (if after-line
                         `((nodeId . ,node-id) (afterLine . ,after-line))
                       `((nodeId . ,node-id)))))
        (org-writenotes--handle-insert-ink-block params)
        (message "[Org-WriteNotes] Created .svgz sketch and pushed to tablet!")))))

;;;###autoload
(defun org-writenotes-delete-sketch-at-point ()
  "Delete the `.svgz' sketch under point: its link in the buffer and file on disk."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "Not in an org-mode buffer"))
  (let* ((line-beg (line-beginning-position))
         (line-end (line-end-position))
         (line-str (buffer-substring-no-properties line-beg line-end))
         (matched (string-match "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" line-str)))
    (unless matched
      (user-error "No .svgz sketch link found on current line"))
    (let* ((m-beg (match-beginning 0))
           (m-end (match-end 0))
           (rel-path (match-string 1 line-str))
           (filename (file-name-nondirectory rel-path))
           (link-beg (+ line-beg m-beg))
           (link-end (+ line-beg m-end))
           (org-file (buffer-file-name))
           (img-dir (org-writenotes--resolve-image-dir org-file))
           (abs-path (expand-file-name filename img-dir)))
      (when (yes-or-no-p (format "Delete sketch image '%s' and remove file from disk? " filename))
        (goto-char link-beg)
        (let ((trimmed (string-trim line-str)))
          (if (string= trimmed (buffer-substring-no-properties link-beg link-end))
              (if (< line-end (point-max))
                  (delete-region line-beg (1+ line-end))
                (delete-region (if (> line-beg (point-min)) (1- line-beg) line-beg) line-end))
            (delete-region link-beg link-end)))
        ;; Remove any immediately following :WRITENOTES_OCR: drawer or OCR heading
        (org-writenotes--remove-associated-ocr-at-point filename)
        (when (file-exists-p abs-path)
          (ignore-errors (delete-file abs-path)))
        (save-buffer)
        (org-writenotes--refresh-inline-image abs-path)
        (save-excursion
          (when (org-back-to-heading t)
            (let ((snapshot (org-writenotes--parse-subtree-at-point)))
              (org-writenotes--broadcast-notification "emacs.focusNode" snapshot))))
        (message "[Org-WriteNotes] Deleted sketch '%s'." filename)))))

;;;###autoload
(defun org-writenotes-open-sketch-at-point ()
  "Push the Org subtree and open this line's `.svgz' sketch zoomed on the tablet."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "Not in an org-mode buffer"))
  (let* ((line-str (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
         (matched (string-match "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" line-str)))
    (unless matched
      (user-error "No .svgz sketch link found on current line"))
    (let ((filename (file-name-nondirectory (match-string 1 line-str))))
      (org-writenotes--ensure-server-and-adb)
      (save-excursion
        (org-back-to-heading t)
        (setq org-writenotes--active-node-id (org-writenotes--node-id-at-point t))
        (let ((snapshot (org-writenotes--parse-subtree-at-point)))
          (org-writenotes--broadcast-notification "emacs.focusNode" snapshot)
          (org-writenotes--broadcast-notification
           "emacs.zoomInkBlock"
           `(:nodeId ,(plist-get snapshot :nodeId)
             :fileName ,filename
             :snapshot ,snapshot))
          (message "[Org-WriteNotes] Opened '%s' in full-screen editor on tablet." filename))))))

(defun org-writenotes--open-at-point-h ()
  "Open `.svgz' links on the connected tablet; for `org-open-at-point-functions'."
  (when (and (derived-mode-p 'org-mode)
             org-writenotes--clients)
    (let ((line-str (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
      (when (string-match-p "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" line-str)
        (org-writenotes-open-sketch-at-point)
        t))))

;;;###autoload
(defun org-writenotes-annotate-image-at-point (&optional image-path)
  "Wrap an image link at point (or IMAGE-PATH) in a new `.svgz' sketch.
The image becomes a background layer and the sketch opens on the
connected tablet for stylus annotation."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "Not in an org-mode buffer"))
  (org-writenotes--ensure-server-and-adb)
  (let* ((org-file (buffer-file-name))
         (line-str (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
         (detected-path
          (when (string-match "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.\\(?:png\\|jpe?g\\|webp\\|gif\\)\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" line-str)
            (expand-file-name (match-string 1 line-str)
                              (if org-file (file-name-directory org-file) default-directory))))
         (src-path (or image-path
                       detected-path
                       (read-file-name "Image to annotate: " nil nil t))))
    (unless (and src-path (file-exists-p src-path))
      (user-error "Image file not found: %s" src-path))
    (save-excursion
      (org-back-to-heading t)
      (let* ((beg (point))
             (sub-end (save-excursion (org-end-of-subtree t t) (point)))
             (body-end (org-writenotes--body-end-pos beg sub-end))
             (node-id (org-writenotes--node-id-at-point t))
             (title (or (nth 4 (org-heading-components)) "annotation"))
             (slug (org-writenotes--slugify title))
             (timestamp (format-time-string "%Y%m%d-%H%M%S"))
             (filename (format "%s-annotated-%s.svgz" slug timestamp))
             (img-dir (org-writenotes--resolve-image-dir org-file))
             (abs-path (expand-file-name filename img-dir))
             (link-str (org-writenotes--format-file-link org-file filename))
             (ext (downcase (or (file-name-extension src-path) "png")))
             (mime (cond
                    ((member ext '("jpg" "jpeg")) "image/jpeg")
                    ((string= ext "webp") "image/webp")
                    ((string= ext "gif") "image/gif")
                    (t "image/png")))
             (img-b64 (org-writenotes--file-to-base64 src-path))
             (w org-writenotes-default-canvas-width)
             (h org-writenotes-default-canvas-height)
             (svg-xml
              (format (concat "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"no\"?>\n"
                              "<svg xmlns=\"http://www.w3.org/2000/svg\" "
                              "xmlns:xlink=\"http://www.w3.org/1999/xlink\" "
                              "width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">\n"
                              "<svg class=\"write-doc\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">\n"
                              "<g class=\"write-page\" width=\"%d\" height=\"%d\" xruling=\"0\" yruling=\"0\" marginLeft=\"0\" color=\"#FFFFFFFF\">\n"
                              "<rect class=\"write-background\" x=\"0\" y=\"0\" width=\"%d\" height=\"%d\" fill=\"#FFFFFF\"/>\n"
                              "<image class=\"write-template-image\" x=\"20\" y=\"20\" width=\"%d\" height=\"%d\" preserveAspectRatio=\"xMidYMid meet\" href=\"data:%s;base64,%s\" xlink:href=\"data:%s;base64,%s\"/>\n"
                              "</g>\n"
                              "<g class=\"write-content\">\n"
                              "</g>\n"
                              "</svg>\n"
                              "</svg>\n")
                      w h w h w h w h w h w h (- w 40) (- h 40) mime img-b64 mime img-b64)))
        (org-writenotes--write-svgz-xml abs-path svg-xml)
        (org-writenotes--goto-body-start beg body-end)
        (unless (bolp) (insert "\n"))
        (insert (format "%s\n\n" link-str))
        (goto-char beg)
        (save-buffer)
        (org-writenotes--refresh-inline-image abs-path)
        (setq org-writenotes--active-node-id node-id)
        (let ((snapshot (org-writenotes--parse-subtree-at-point)))
          (org-writenotes--broadcast-notification "emacs.focusNode" snapshot)
          (org-writenotes--broadcast-notification
           "emacs.zoomInkBlock"
           `(:nodeId ,node-id :fileName ,filename :snapshot ,snapshot))
          (message "[Org-WriteNotes] Created annotated sketch '%s' and opened on tablet!" filename))))))

;;;###autoload
(defun org-writenotes-gallery ()
  "Open a gallery buffer of all `.svgz' sketches with links to their headings."
  (interactive)
  (let* ((gallery-res (org-writenotes--handle-list-gallery '((omitBytes . t))))
         (sketches (append (plist-get gallery-res :sketches) nil))
         (buf (get-buffer-create "*Org-WriteNotes Gallery*")))
    (with-current-buffer buf
      (read-only-mode -1)
      (erase-buffer)
      (org-mode)
      (insert "#+TITLE: Org-WriteNotes Sketch Gallery\n\n")
      (if (null sketches)
          (insert "No `.svgz` sketches found in `org-writenotes-image-dir`.\n")
        (dolist (item sketches)
          (let ((fname (plist-get item :fileName))
                (fpath (plist-get item :filePath))
                (nid (plist-get item :nodeId))
                (ntitle (plist-get item :nodeTitle))
                (mtime (plist-get item :modifiedTime))
                (w (plist-get item :width))
                (h (plist-get item :height)))
            (insert (format "* %s (%s)\n" ntitle fname))
            (insert (format "  - Modified: %s | Size: %dx%d\n" mtime w h))
            (when (and nid (stringp nid) (not (eq nid :null)))
              (cond
               ((string-match "::id:\\(.+\\)\\'" nid)
                (insert (format "  - Node: [[id:%s][Jump to Heading (%s)]]\n"
                                (match-string 1 nid) ntitle)))
               ((string-match "\\`file:\\(.*\\)::line:\\([0-9]+\\)\\'" nid)
                (insert (format "  - Node: [[file:%s::%s][Jump to Heading (%s)]]\n"
                                (match-string 1 nid) (match-string 2 nid) ntitle)))))
            (insert (format "  [[file:%s]]\n\n" fpath)))))
      (goto-char (point-min))
      (ignore-errors (org-writenotes--display-inline-images t t))
      (read-only-mode 1))
    (pop-to-buffer buf)))

;;;###autoload
(defun org-writenotes-clean-orphans ()
  "Offer to clean up `.svgz' sketches no `.org' file in this directory links to."
  (interactive)
  (let* ((org-file (or (buffer-file-name) (expand-file-name "dummy.org" default-directory)))
         (base-dir (file-name-directory (expand-file-name org-file)))
         (img-dir (org-writenotes--resolve-image-dir org-file t))
         (all-svgz (when (file-directory-p img-dir)
                     (directory-files img-dir nil "\\.svgz\\'" t)))
         (org-files (directory-files-recursively base-dir "\\.org\\'" nil))
         (referenced (make-hash-table :test 'equal)))
    (dolist (f org-files)
      (with-temp-buffer
        (insert-file-contents f)
        (goto-char (point-min))
        (while (re-search-forward "\\[\\[\\(?:file:\\|attachment:\\)?\\([^]\n]+\\.svgz?\\)\\(?:\\]\\[[^]\n]*\\)?\\]\\]" nil t)
          (puthash (file-name-nondirectory (match-string 1)) t referenced))))
    (let ((orphans (cl-remove-if (lambda (fname) (gethash fname referenced)) all-svgz)))
      (if (null orphans)
          (message "[Org-WriteNotes] All %d .svgz sketches in %s are referenced!" (length all-svgz) img-dir)
        (when (yes-or-no-p
               (format "Found %d orphaned .svgz sketch(es) in %s (%s).  Move them to .trash/? "
                       (length orphans)
                       img-dir
                       (mapconcat #'identity (cl-subseq orphans 0 (min 4 (length orphans))) ", ")))
          (let ((trash-dir (expand-file-name ".trash" img-dir)))
            (unless (file-directory-p trash-dir)
              (make-directory trash-dir t))
            (dolist (fname orphans)
              (rename-file (expand-file-name fname img-dir)
                           (expand-file-name fname trash-dir)
                           t))
            (message "[Org-WriteNotes] Moved %d orphaned sketch(es) to %s."
                     (length orphans) trash-dir)))))))

(defvar org-writenotes--last-follow-key nil
  "`(BUFFER . HEADING-POS)' of the last follow check, to skip redundant work.")

(defun org-writenotes--follow-post-command ()
  "Automatically push the Org node at point when moving between headings."
  (condition-case err
      (when (and (derived-mode-p 'org-mode)
                 org-writenotes--clients)
        (let ((hpos (save-excursion
                      (when (ignore-errors (org-back-to-heading t))
                        (point)))))
          (when hpos
            (let* ((key (cons (current-buffer) hpos))
                   (nid (unless (equal key org-writenotes--last-follow-key)
                          (setq org-writenotes--last-follow-key key)
                          (save-excursion
                            (goto-char hpos)
                            (ignore-errors (org-writenotes--node-id-at-point))))))
              (when (and nid (not (equal nid org-writenotes--last-followed-node)))
                (setq org-writenotes--last-followed-node nid)
                (save-excursion
                  (goto-char hpos)
                  (setq org-writenotes--active-node-id nid)
                  (let ((snapshot (org-writenotes--parse-subtree-at-point t)))
                    (setq org-writenotes--last-active-etag (plist-get snapshot :etag))
                    (org-writenotes--broadcast-notification "emacs.focusNode" snapshot))))))))
    (error
     (message "[Org-WriteNotes] follow-mode warning: %s" (error-message-string err)))))

(defun org-writenotes--watched-node-ids ()
  "Return the distinct node IDs watched by Emacs or by any live client."
  (let ((ids nil))
    (when org-writenotes--active-node-id
      (push org-writenotes--active-node-id ids))
    (dolist (client org-writenotes--clients)
      (when (process-live-p client)
        (let ((nid (process-get client 'active-node)))
          (when (stringp nid)
            (cl-pushnew nid ids :test #'equal)))))
    (nreverse ids)))

(defun org-writenotes--change-debounce-tick ()
  "Broadcast `emacs.nodeModified' for watched Org nodes whose `:etag' changed."
  (setq org-writenotes--change-debounce-timer nil)
  (let ((changed-bufs org-writenotes--changed-buffers))
    (setq org-writenotes--changed-buffers nil)
    (setq org-writenotes--clients
          (cl-remove-if-not #'process-live-p org-writenotes--clients))
    (when org-writenotes--clients
      (dolist (nid (org-writenotes--watched-node-ids))
        (let ((loc (org-writenotes--locate-node nid)))
          (unwind-protect
              (when (and loc
                         (or (null changed-bufs)
                             (memq (car loc) changed-bufs)))
                (with-current-buffer (car loc)
                  (save-restriction
                    (widen)
                    (save-excursion
                      (goto-char (cdr loc))
                      (let* ((prev-etag (or (gethash nid org-writenotes--node-etags)
                                            (and (equal nid org-writenotes--active-node-id)
                                                 org-writenotes--last-active-etag)))
                             (snapshot (org-writenotes--parse-subtree-at-point t))
                             (new-etag (plist-get snapshot :etag)))
                        (when (and new-etag (not (equal new-etag prev-etag)))
                          (org-writenotes--broadcast-to-node-peers
                           "emacs.nodeModified" snapshot nid)))))))
            (org-writenotes--release-loc loc)))))))

(defun org-writenotes--on-buffer-changed (_beg _end _len)
  "Schedule a broadcast of live edits in watched Org nodes (debounced).
For `after-change-functions'."
  (when (and (null org-writenotes--in-rpc-client)
             org-writenotes--clients
             (derived-mode-p 'org-mode)
             (org-writenotes--watched-node-ids))
    (cl-pushnew (current-buffer) org-writenotes--changed-buffers)
    (when (timerp org-writenotes--change-debounce-timer)
      (cancel-timer org-writenotes--change-debounce-timer))
    (setq org-writenotes--change-debounce-timer
          (run-with-idle-timer 0.6 nil #'org-writenotes--change-debounce-tick))))

(defun org-writenotes--on-buffer-saved ()
  "Broadcast `emacs.nodeModified' for watched Org nodes in the saved buffer."
  (when (and (null org-writenotes--in-rpc-client)
             org-writenotes--clients
             (derived-mode-p 'org-mode))
    (let ((saved-buf (current-buffer)))
      (setq org-writenotes--changed-buffers
            (delq saved-buf org-writenotes--changed-buffers))
      (dolist (nid (org-writenotes--watched-node-ids))
        (let ((loc (org-writenotes--locate-node nid)))
          (unwind-protect
              (when (and loc (eq (car loc) saved-buf))
                (save-restriction
                  (widen)
                  (save-excursion
                    (goto-char (cdr loc))
                    (org-back-to-heading t)
                    (let* ((prev-etag (or (gethash nid org-writenotes--node-etags)
                                          (and (equal nid org-writenotes--active-node-id)
                                               org-writenotes--last-active-etag)))
                           (snapshot (org-writenotes--parse-subtree-at-point t))
                           (new-etag (plist-get snapshot :etag)))
                      (when (or (null prev-etag) (not (equal new-etag prev-etag)))
                        (org-writenotes--broadcast-to-node-peers
                         "emacs.nodeModified" snapshot nid))))))
            (org-writenotes--release-loc loc)))))))

;;;###autoload
(define-minor-mode org-writenotes-follow-mode
  "Minor mode to automatically sync the tablet view with the Org heading at point."
  :global t
  :lighter " [OrgWrite✍️]"
  :group 'org-writenotes
  (if org-writenotes-follow-mode
      (progn
        (org-writenotes--ensure-server-and-adb)
        (add-hook 'post-command-hook #'org-writenotes--follow-post-command)
        (add-hook 'after-change-functions #'org-writenotes--on-buffer-changed)
        (add-hook 'after-save-hook #'org-writenotes--on-buffer-saved)
        (org-writenotes--register-theme-hooks))
    (remove-hook 'post-command-hook #'org-writenotes--follow-post-command)
    (remove-hook 'after-change-functions #'org-writenotes--on-buffer-changed)
    (remove-hook 'after-save-hook #'org-writenotes--on-buffer-saved)))

(org-writenotes-enable-svgz-inline-images)

(when org-writenotes-auto-start
  (ignore-errors
    (org-writenotes--ensure-server-and-adb)))

(provide 'org-writenotes)

;; Extended roadmap features (docs/roadmap-extended.md), loaded via advice.
(if (featurep 'org-writenotes-extras)
    (let ((load-prefer-newer t))
      (load "org-writenotes-extras" nil t))
  (require 'org-writenotes-extras nil t))
;;; org-writenotes.el ends here
