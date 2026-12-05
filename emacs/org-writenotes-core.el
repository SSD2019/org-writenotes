;;; org-writenotes-core.el --- Org-WriteNotes: Shared settings, state and helpers -*- lexical-binding: t; -*-

;;; Commentary:

;; Customization options, internal state, and helpers used by every
;; Org-WriteNotes module.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'org-id)
(require 'image)
(require 'image-file)
(require 'json)
(require 'url-util)

(defgroup org-writenotes nil
  "Handwritten stylus notes companion app for Org-mode."
  :group 'org
  :prefix "org-writenotes-")

(defcustom org-writenotes-port 9876
  "TCP port for the Org-WriteNotes WebSocket JSON-RPC server."
  :type 'integer
  :group 'org-writenotes)

(defcustom org-writenotes-host "127.0.0.1"
  "Host interface to bind the server to.
Use \"127.0.0.1\" for ADB USB debugging, or \"0.0.0.0\" for LAN/Tailscale."
  :type 'string
  :group 'org-writenotes)

(defcustom org-writenotes-require-session-token nil
  "Whether loopback clients must also present the session token.
Non-loopback `org-writenotes-host' bindings always require a valid token.
When non-nil, loopback clients (`127.0.0.1', `localhost', `::1') must
present `org-writenotes--session-token' as well."
  :type 'boolean
  :group 'org-writenotes)

(defcustom org-writenotes-allowed-origins nil
  "Origin header values accepted in the WebSocket handshake.
Web browsers always send an Origin header, and native tablet apps
normally send none.  A handshake that carries an Origin not listed here
is refused.  This stops web pages from driving Emacs through
the server on localhost."
  :type '(repeat string)
  :group 'org-writenotes)

(defcustom org-writenotes-image-dir "./writenotes"
  "Common directory for storing `.svgz' handwritten ink files.
Can be a path relative to the `.org' file (e.g., \"./writenotes\") or an
absolute directory path (e.g., \"~/org/writenotes\").
All nodes share this directory so per-node subdirectories are not required."
  :type 'string
  :group 'org-writenotes)

(defcustom org-writenotes-adb-executable
  (or (executable-find "adb")
      (let ((home-adb (expand-file-name "~/.android-sdk/platform-tools/adb")))
        (if (file-executable-p home-adb) home-adb "adb")))
  "Path to the `adb' executable used for USB reverse port forwarding."
  :type 'string
  :group 'org-writenotes)

(defcustom org-writenotes-default-canvas-width 1200
  "Default initial width (in px) for newly inserted `.svgz' ink blocks."
  :type 'integer
  :group 'org-writenotes)

(defcustom org-writenotes-default-canvas-height 600
  "Default initial height (in px) for newly inserted `.svgz' ink blocks."
  :type 'integer
  :group 'org-writenotes)

(defvar org-writenotes--server-proc nil
  "Listening network process for the Org-WriteNotes WebSocket server.")

(defvar org-writenotes--clients nil
  "List of connected client process objects.")

(defvar org-writenotes--bound-host nil
  "Host the running server is actually bound to; drives token enforcement.")

(defvar org-writenotes--rpc-json-cache nil
  "`(TEXT . PARSED)' cell, bound only while one message is dispatched.
Lets the core and every advice around `org-writenotes--dispatch-rpc'
share one parse; nil outside dispatch, so no message is retained.")

(defvar org-writenotes--ws-frame-cache nil
  "`(PAYLOAD-PLIST . FRAME)' bound only during one broadcast.
Lets `org-writenotes--ws-send-json' frame a broadcast payload once for
all clients; nil otherwise, so a mutated plist can never hit a stale frame.")

(defvar org-writenotes--in-rpc-client nil
  "Client process currently executing a JSON-RPC request, or nil.")

(defvar org-writenotes--node-etags (make-hash-table :test 'equal)
  "Maps node ID strings to their most recently parsed `:etag' value.")

(defvar org-writenotes--changed-buffers nil
  "List of Org buffers modified since the last debounce broadcast tick.")

(defvar org-writenotes--decoded-b64 nil
  "Optional `(B64 . BYTES)' pair so `ink.commit' decodes its payload once.")

(defvar org-writenotes--svgz-cache (make-hash-table :test 'equal)
  "Map sketch path to `(STAT META BASE64)' so unchanged sketches aren't re-encoded.")

(defvar org-writenotes--session-token nil
  "Random 256-bit hex authentication token for network pairing.")

(defvar org-writenotes--active-node-id nil
  "Identifier (`file:<path>::<line-or-id>') of the currently focused Org node.")

(defvar org-writenotes--pushed-history nil
  "Recent history of pushed Org node summary plists (most recent first).")

(defcustom org-writenotes-history-limit 50
  "Maximum number of pushed Org nodes to keep in history."
  :type 'integer
  :group 'org-writenotes)

(defcustom org-writenotes-auto-start t
  "If non-nil, automatically start the WebSocket server and ADB tunnel when loaded."
  :type 'boolean
  :group 'org-writenotes)

(defcustom org-writenotes-auto-assign-id t
  "If non-nil, automatically create a stable Org `:ID:' when pushing a node."
  :type 'boolean
  :group 'org-writenotes)

(defcustom org-writenotes-inline-theme 'auto
  "Theme behavior for inline .svgz rendering in Emacs.
- `auto': Adapt colors if the Emacs background is dark
  (soft dark paper, light strokes)
- `paper': Always render as drawn (cream paper, dark ink)
- `transparent': Remove paper background rect entirely."
  :type '(choice (const :tag "Auto-adapt to Emacs theme" auto)
                 (const :tag "Always paper appearance" paper)
                 (const :tag "Transparent background" transparent))
  :group 'org-writenotes)

(defcustom org-writenotes-inline-max-width 760
  "Default maximum pixel width for inline `.svgz' images in Emacs buffers.
Set to nil to render at native SVG width, unless overridden by
`#+ATTR_ORG: :width N'."
  :type '(choice integer (const nil))
  :group 'org-writenotes)

(defcustom org-writenotes-live-stroke-preview nil
  "If non-nil, splice incoming `ink.delta' strokes into an in-memory SVG preview."
  :type 'boolean
  :group 'org-writenotes)

(defcustom org-writenotes-capture-file nil
  "Optional default `.org' file for quick-capture notes created on the tablet."
  :type '(choice file (const nil))
  :group 'org-writenotes)

(defcustom org-writenotes-auto-sync-ocr-drawer nil
  "If non-nil, insert or update folded `:WRITENOTES_OCR:' drawers on ink commit.
When nil (the default), drawing on canvas updates the `.svgz' file and
inline preview without inserting `:WRITENOTES_OCR:' sections into the
Org buffer unless an OCR drawer
already exists under the sketch link."
  :type 'boolean
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-enabled nil
  "If non-nil, recognise handwriting in sketches with the local TrOCR helper.
Recognition never runs per commit.  Each commit queues the sketch, and it is
processed only once Emacs has been idle, and the sketch left untouched, for
`org-writenotes-ocr-idle-seconds'.  The result is written to the sketch's
`:WRITENOTES_OCR:' drawer.  Nothing happens unless the helper is installed
\(see `org-writenotes-ocr-python' and `org-writenotes-ocr-script')."
  :type 'boolean
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-idle-seconds 180
  "Seconds of Emacs idle time and sketch inactivity before OCR runs."
  :type 'number
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-python
  (expand-file-name "~/.cache/org-writenotes-ocr/venv/bin/python")
  "Python interpreter that runs the OCR helper.
It needs torch, transformers and cairosvg installed."
  :type 'file
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-script
  (expand-file-name "../ocr/recognize.py"
                    (file-name-directory (or load-file-name buffer-file-name
                                             default-directory)))
  "Path to the `recognize.py' OCR helper script."
  :type 'file
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-device "auto"
  "Device the OCR helper runs the model on."
  :type '(choice (const "auto") (const "cuda") (const "cpu"))
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-model nil
  "TrOCR model the OCR helper loads, or nil for the helper's default.
Pick one of the listed Hugging Face models, or choose Other and enter any
TrOCR-compatible Hugging Face id or local path.
A model is downloaded on first use."
  :type '(choice
          (const :tag "Default (microsoft/trocr-base-handwritten)" nil)
          (const :tag "Base handwritten, English (~1.3 GB)" "microsoft/trocr-base-handwritten")
          (const :tag "Large handwritten, English, more accurate but slower"
                 "microsoft/trocr-large-handwritten")
          (const :tag "Small handwritten, English, fastest" "microsoft/trocr-small-handwritten")
          (const :tag "Swedish historical handwriting" "Riksarkivet/trocr-base-handwritten-hist-swe-2")
          (const :tag "Korean (small)" "team-lucid/trocr-small-korean")
          (string :tag "Other (Hugging Face id or local path)"))
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-daemon-idle-timeout 900
  "Seconds of inactivity before stopping the warm TrOCR daemon process.
Set to nil or 0 to keep the daemon running until the server stops."
  :type '(choice number (const nil))
  :group 'org-writenotes)

(defcustom org-writenotes-ocr-rpc-timeout 60
  "Maximum seconds `ink.recognizeSvg' waits for a reply from the OCR helper."
  :type 'number
  :group 'org-writenotes)

(defvar org-writenotes--last-theme-is-dark nil
  "Last known background mode of Emacs (t for dark, nil for light).")

(defvar org-writenotes--last-theme-payload nil
  "Last applied theme payload plist.")

(defvar org-writenotes--theme-change-timer nil
  "Idle timer for coalescing rapid theme-change hook invocations.")

(defvar-local org-writenotes--buffer-theme-payload nil
  "Theme payload under which this buffer's inline images were last rendered.")

(defvar org-writenotes--last-active-etag nil
  "Last broadcast `:etag' of `org-writenotes--active-node-id'.")

(defvar org-writenotes--change-debounce-timer nil
  "Idle timer for debounced live buffer change notifications.")

(defvar org-writenotes--live-svg-cache (make-hash-table :test 'equal)
  "SVG XML cache keyed by absolute `.svgz' path, for live `ink.delta' splicing.")

(defun org-writenotes--json-truthy-p (val)
  "Return non-nil if JSON value VAL represents a truthy value."
  (and val (not (eq val :json-false)) (not (eq val :false))))

(defun org-writenotes--release-loc (loc)
  "Release any marker in LOC `(buffer . marker-or-pos)'."
  (when (and (consp loc) (markerp (cdr loc)))
    (set-marker (cdr loc) nil)))

(defun org-writenotes--unibyte (string)
  "Return STRING as a unibyte string of its bytes.
Raw-byte characters in a multibyte STRING become the bytes they stand for."
  (if (multibyte-string-p string)
      (encode-coding-string string 'utf-8-emacs t)
    string))

(defun org-writenotes--display-inline-images (&rest args)
  "Show inline images, passing ARGS to the preview function of this Org.
Uses `org-link-preview-region' (Org 9.8+), else `org-display-inline-images'."
  (if (fboundp 'org-link-preview-region)
      (apply #'org-link-preview-region args)
    (with-no-warnings (apply #'org-display-inline-images args))))

(defmacro org-writenotes--with-node (loc &rest body)
  "Run BODY in the buffer of LOC, widened, with point at its marker.
LOC is a `(buffer . marker)' pair from `org-writenotes--locate-node'.
Point and restriction are restored and LOC's marker is released afterwards."
  (declare (indent 1) (debug (form body)))
  (let ((l (make-symbol "loc")))
    `(let ((,l ,loc))
       (unwind-protect
           (with-current-buffer (car ,l)
             (save-restriction
               (widen)
               (save-excursion
                 (goto-char (cdr ,l))
                 ,@body)))
         (org-writenotes--release-loc ,l)))))

(defconst org-writenotes-rpc-invalid-params -32602
  "JSON-RPC error code for invalid method parameters.")

(defconst org-writenotes-rpc-method-not-found -32601
  "JSON-RPC error code for an unknown method.")

(defconst org-writenotes-rpc-internal-error -32603
  "JSON-RPC error code for any other failure.")

(defconst org-writenotes-rpc-unauthenticated -32001
  "JSON-RPC error code for a missing or failed `session.hello'.")

(defconst org-writenotes-rpc-cancelled -32002
  "JSON-RPC error code when an operation is cancelled in Emacs via `quit'.")

(defconst org-writenotes-rpc-unavailable -32003
  "JSON-RPC error code when an optional local helper is not installed.")

(define-error 'org-writenotes-rpc-error "Org-WriteNotes RPC error")

(defun org-writenotes--rpc-error (code format-string &rest args)
  "Signal an `org-writenotes-rpc-error' with JSON-RPC CODE.
The message is FORMAT-STRING formatted with ARGS."
  (signal 'org-writenotes-rpc-error
          (list code (apply #'format-message format-string args))))

(defun org-writenotes--rpc-invalid-params (format-string &rest args)
  "Signal an invalid-parameters (`-32602') RPC error.
The message is FORMAT-STRING formatted with ARGS."
  (apply #'org-writenotes--rpc-error
         org-writenotes-rpc-invalid-params format-string args))

(defun org-writenotes--rpc-error-object (err)
  "Return the JSON-RPC `error' plist for the condition ERR."
  (if (eq (car err) 'org-writenotes-rpc-error)
      `(:code ,(nth 1 err) :message ,(nth 2 err))
    `(:code ,org-writenotes-rpc-internal-error
      :message ,(error-message-string err))))

(defun org-writenotes--loopback-host-p (host)
  "Return non-nil if HOST names a loopback interface."
  (member (downcase (string-trim (or host "127.0.0.1")))
          '("127.0.0.1" "localhost" "::1")))

(defun org-writenotes--loopback-peer-p (proc)
  "Return non-nil if network client PROC connected from a loopback address."
  (let ((remote (and (processp proc)
                     (ignore-errors (process-contact proc :remote)))))
    (cond
     ((vectorp remote)
      (or (and (= (length remote) 5)
               (= (aref remote 0) 127))
          (and (= (length remote) 9)
               (= (aref remote 0) 0) (= (aref remote 1) 0)
               (= (aref remote 2) 0) (= (aref remote 3) 0)
               (= (aref remote 4) 0) (= (aref remote 5) 0)
               (= (aref remote 6) 0) (= (aref remote 7) 1))))
     ((and (consp remote) (stringp (car remote)))
      (org-writenotes--loopback-host-p (car remote)))
     (t nil))))

(defun org-writenotes--token-required-p (&optional proc)
  "Return non-nil when clients must present the session token.
Required when `org-writenotes-require-session-token' is non-nil or when
`org-writenotes-host' is not a loopback address (unless PROC connected
from a loopback peer, e.g. over `adb reverse')."
  (or org-writenotes-require-session-token
      (and (not (org-writenotes--loopback-host-p org-writenotes-host))
           (not (org-writenotes--loopback-peer-p proc)))))

(defun org-writenotes--require-svgz-filename (filename &optional context)
  "Validate that FILENAME has a non-empty `.svgz' basename and return it.
Signal `-32602' with optional CONTEXT when FILENAME is missing, traverses
parent directories, or does not end with `.svgz'."
  (let ((bare (and (stringp filename) (file-name-nondirectory filename))))
    (unless (and (stringp bare)
                 (not (string-empty-p bare))
                 (not (string-match-p
                       "\\(?:\\`\\|[/\\\\]\\)\\.\\.\\(?:[/\\\\]\\|\\'\\)"
                       filename))
                 (string-match-p "\\.svgz\\'" (downcase bare)))
      (org-writenotes--rpc-invalid-params
       "Invalid .svgz fileName%s: %s"
       (if context (format " in %s" context) "")
       filename))
    bare))

(provide 'org-writenotes-core)
;;; org-writenotes-core.el ends here
