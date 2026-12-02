;;; org-writenotes-ws.el --- Org-WriteNotes: RFC 6455 WebSocket framing and client broadcasts -*- lexical-binding: t; -*-

;;; Commentary:

;; Encodes and decodes WebSocket frames and sends JSON-RPC messages to
;; connected tablets.

;;; Code:

(require 'org-writenotes-core)
(require 'org-writenotes-parse)

(defun org-writenotes--ws-accept-key (client-key)
  "Compute the RFC 6455 `Sec-WebSocket-Accept' value for CLIENT-KEY."
  (base64-encode-string
   (secure-hash 'sha1
                (concat (string-trim client-key)
                        "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                nil nil t)
   t))

(defun org-writenotes--ws-encode-frame (text)
  "Encode UTF-8 TEXT into an unmasked RFC 6455 WebSocket text frame."
  (let* ((payload (encode-coding-string text 'utf-8))
         (len (length payload))
         (header
          (cond
           ((< len 126)
            (unibyte-string #x81 len))
           ((< len 65536)
            (unibyte-string #x81 126
                            (logand (ash len -8) #xff)
                            (logand len #xff)))
           (t
            (unibyte-string #x81 127
                            (logand (ash len -56) #xff)
                            (logand (ash len -48) #xff)
                            (logand (ash len -40) #xff)
                            (logand (ash len -32) #xff)
                            (logand (ash len -24) #xff)
                            (logand (ash len -16) #xff)
                            (logand (ash len -8) #xff)
                            (logand len #xff))))))
    (concat header payload)))

(defconst org-writenotes--ws-max-frame-bytes (* 64 1024 1024)
  "Largest WebSocket frame or reassembled message accepted from a client.")

(defun org-writenotes--ws-try-decode-frame (buffer-bytes)
  "Try to parse a single RFC 6455 frame from unibyte BUFFER-BYTES.
Returns `(opcode payload remaining-bytes fin masked)', `too-large' if the
declared payload exceeds `org-writenotes--ws-max-frame-bytes', or nil if
the frame is incomplete."
  (setq buffer-bytes (org-writenotes--unibyte buffer-bytes))
  (let ((total (length buffer-bytes)))
    (when (>= total 2)
      (let* ((b0 (logand (aref buffer-bytes 0) #xff))
             (b1 (logand (aref buffer-bytes 1) #xff))
             (fin (not (zerop (logand b0 #x80))))
             (opcode (logand b0 #x0f))
             (masked (/= (logand b1 #x80) 0))
             (len-indicator (logand b1 #x7f))
             (offset 2)
             (payload-len nil)
             (too-large nil))
        (cond
         ((< len-indicator 126)
          (setq payload-len len-indicator
                offset 2))
         ((= len-indicator 126)
          (when (>= total 4)
            (setq payload-len (+ (ash (logand (aref buffer-bytes 2) #xff) 8)
                                 (logand (aref buffer-bytes 3) #xff))
                  offset 4)))
         ((= len-indicator 127)
          (when (>= total 10)
            (if (or (/= (logand (aref buffer-bytes 2) #xff) 0)
                    (/= (logand (aref buffer-bytes 3) #xff) 0)
                    (/= (logand (aref buffer-bytes 4) #xff) 0)
                    (/= (logand (aref buffer-bytes 5) #xff) 0))
                (setq too-large t)
              (setq payload-len (+ (ash (logand (aref buffer-bytes 6) #xff) 24)
                                   (ash (logand (aref buffer-bytes 7) #xff) 16)
                                   (ash (logand (aref buffer-bytes 8) #xff) 8)
                                   (logand (aref buffer-bytes 9) #xff))
                    offset 10)))))
        (cond
         ((or too-large
              (and payload-len (> payload-len org-writenotes--ws-max-frame-bytes)))
          'too-large)
         (payload-len
          (let ((mask-len (if masked 4 0)))
            (when (>= total (+ offset mask-len payload-len))
              (let* ((data-start (+ offset mask-len))
                     (data-end (+ data-start payload-len))
                     (unmasked
                      (if masked
                          (let ((out (make-string payload-len 0 nil))
                                (m0 (aref buffer-bytes offset))
                                (m1 (aref buffer-bytes (+ offset 1)))
                                (m2 (aref buffer-bytes (+ offset 2)))
                                (m3 (aref buffer-bytes (+ offset 3)))
                                (i 0)
                                (limit (- payload-len 3)))
                            (while (< i limit)
                              (let ((src (+ data-start i)))
                                (aset out i       (logxor (aref buffer-bytes src) m0))
                                (aset out (+ i 1) (logxor (aref buffer-bytes (+ src 1)) m1))
                                (aset out (+ i 2) (logxor (aref buffer-bytes (+ src 2)) m2))
                                (aset out (+ i 3) (logxor (aref buffer-bytes (+ src 3)) m3)))
                              (setq i (+ i 4)))
                            (while (< i payload-len)
                              (let ((mask-b (aref buffer-bytes (+ offset (logand i 3)))))
                                (aset out i (logxor (aref buffer-bytes (+ data-start i)) mask-b)))
                              (setq i (1+ i)))
                            out)
                        (substring buffer-bytes data-start data-end)))
                     (rest (substring buffer-bytes data-end)))
                (list opcode
                      (if (and fin (= opcode 1))
                          (decode-coding-string unmasked 'utf-8)
                        unmasked)
                      rest
                      fin
                      masked))))))))))

(defun org-writenotes--ws-send-json (proc payload-plist)
  "Serialize PAYLOAD-PLIST to JSON and send over WebSocket PROC."
  (when (and proc (process-live-p proc))
    (process-send-string
     proc
     (if (eq (car org-writenotes--ws-frame-cache) payload-plist)
         (cdr org-writenotes--ws-frame-cache)
       (org-writenotes--ws-json-frame payload-plist)))))

(defun org-writenotes--ws-json-frame (payload-plist)
  "Serialize PAYLOAD-PLIST to JSON and return it as a WebSocket text frame."
  (org-writenotes--ws-encode-frame
   (json-serialize payload-plist :null-object :null :false-object :false)))

(defun org-writenotes--record-pushed-etags (clients snapshot)
  "Record each `ink_canvas' block `:etag' in SNAPSHOT on CLIENTS."
  (let ((blocks (and (listp snapshot) (plist-get snapshot :blocks))))
    (when (vectorp blocks)
      (cl-loop for blk across blocks
               when (equal (plist-get blk :type) "ink_canvas")
               do (let ((fn (plist-get blk :fileName))
                        (et (plist-get blk :etag)))
                    (when (and (stringp fn) (stringp et))
                      (let ((bare (file-name-nondirectory fn)))
                        (dolist (client clients)
                          (when (processp client)
                            (let ((ht (or (process-get client 'pushed-etags)
                                          (let ((new-ht (make-hash-table :test 'equal)))
                                            (process-put client 'pushed-etags new-ht)
                                            new-ht))))
                              (puthash bare et ht)))))))))))

(defun org-writenotes--broadcast-notification (method params-plist)
  "Send JSON-RPC notification METHOD with PARAMS-PLIST to all connected tablets."
  (setq org-writenotes--clients
        (cl-remove-if-not #'process-live-p org-writenotes--clients))
  (when (equal method "emacs.focusNode")
    (org-writenotes--record-pushed-etags org-writenotes--clients params-plist)
    (let ((focused-nid (and (listp params-plist) (plist-get params-plist :nodeId))))
      (when (stringp focused-nid)
        (dolist (client org-writenotes--clients)
          (process-put client 'active-node focused-nid)))))
  (when org-writenotes--clients
    ;; Serialize and frame once; the cache lives only for this loop.
    (let* ((payload `(:jsonrpc "2.0" :method ,method :params ,params-plist))
           (org-writenotes--ws-frame-cache
            (cons payload (org-writenotes--ws-json-frame payload))))
      (dolist (client org-writenotes--clients)
        (condition-case err
            (org-writenotes--ws-send-json client payload)
          (error
           (message "[Org-WriteNotes] Send failed for %s: %s"
                    (if (processp client) (process-name client) client)
                    (error-message-string err))))))))

(defun org-writenotes--client-watching-node-p (client node-id)
  "Return non-nil if CLIENT is currently viewing NODE-ID."
  (let ((client-node (and (processp client) (process-get client 'active-node))))
    (or (equal client-node node-id)
        (and (null client-node)
             (equal node-id org-writenotes--active-node-id)))))

(defun org-writenotes--peers-for-node (node-id &optional exclude-proc)
  "Return live connected clients viewing NODE-ID, excluding EXCLUDE-PROC."
  (setq org-writenotes--clients
        (cl-remove-if-not #'process-live-p org-writenotes--clients))
  (cl-loop for client in org-writenotes--clients
           when (and (not (eq client exclude-proc))
                     (org-writenotes--client-watching-node-p client node-id))
           collect client))

(defun org-writenotes--broadcast-to-node-peers (method params-plist node-id &optional exclude-proc)
  "Send METHOD with PARAMS-PLIST to live clients viewing NODE-ID.
EXCLUDE-PROC, if non-nil, is skipped."
  (when node-id
    (let ((peers (org-writenotes--peers-for-node node-id exclude-proc)))
      (when peers
        (let ((org-writenotes--clients peers))
          (org-writenotes--broadcast-notification method params-plist))))))

(defun org-writenotes--notify-node-peers (node-id &optional exclude-proc)
  "Push `emacs.nodeModified' to live clients viewing NODE-ID, except EXCLUDE-PROC."
  (when node-id
    (let ((peers (org-writenotes--peers-for-node node-id exclude-proc)))
      (when peers
        (when-let* ((loc (org-writenotes--locate-node node-id)))
          (org-writenotes--with-node loc
            (let ((snapshot (org-writenotes--parse-subtree-at-point t))
                  (org-writenotes--clients peers))
              (org-writenotes--record-pushed-etags peers snapshot)
              (org-writenotes--broadcast-notification "emacs.nodeModified" snapshot))))))))

(defun org-writenotes--read-rpc-json (text)
  "Parse JSON-RPC TEXT into an alist.
Within `org-writenotes--handle-message' the parse of TEXT is reused."
  (let ((cache org-writenotes--rpc-json-cache))
    (if (and cache (eq (car cache) text))
        (cdr cache)
      (let ((parsed (json-parse-string text :object-type 'alist :array-type 'list
                                       :null-object nil :false-object :json-false)))
        (when cache
          (setcar cache text)
          (setcdr cache parsed))
        parsed))))

(defun org-writenotes--handshake-origin-allowed-p (headers)
  "Return non-nil if the HTTP upgrade HEADERS may open a WebSocket.
A request without an Origin header (native apps) is allowed; one with an
Origin (any web page) must match `org-writenotes-allowed-origins'."
  (let ((case-fold-search t))
    (if (string-match "^Origin:[ \t]*\\([^\r\n]*\\)" headers)
        (let ((origin (string-trim (match-string 1 headers))))
          (or (member origin org-writenotes-allowed-origins)
              (progn
                (message "[Org-WriteNotes] Refused WebSocket from origin %s" origin)
                nil)))
      t)))

(defun org-writenotes--ws-frame-needed (buf)
  "Return the byte length of the frame starting BUF.
Return nil if its header is incomplete."
  (when (>= (length buf) 2)
    (let* ((b1 (logand (aref buf 1) #xff))
           (len-indicator (logand b1 #x7f))
           (mask-len (if (/= (logand b1 #x80) 0) 4 0)))
      (cond
       ((< len-indicator 126) (+ 2 mask-len len-indicator))
       ((= len-indicator 126)
        (when (>= (length buf) 4)
          (+ 4 mask-len (ash (logand (aref buf 2) #xff) 8) (logand (aref buf 3) #xff))))
       (t
        (when (>= (length buf) 10)
          (if (or (/= (logand (aref buf 2) #xff) 0)
                  (/= (logand (aref buf 3) #xff) 0)
                  (/= (logand (aref buf 4) #xff) 0)
                  (/= (logand (aref buf 5) #xff) 0))
              (1+ org-writenotes--ws-max-frame-bytes)
            (+ 10 mask-len
               (ash (logand (aref buf 6) #xff) 24) (ash (logand (aref buf 7) #xff) 16)
               (ash (logand (aref buf 8) #xff) 8) (logand (aref buf 9) #xff)))))))))

(provide 'org-writenotes-ws)
;;; org-writenotes-ws.el ends here
