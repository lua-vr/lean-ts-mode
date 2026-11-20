;;; lean-ts-server.el --- Eglot server class definition for lean-ts-mode  -*- lexical-binding: t; -*-

;; Copyright (c) 2025 Lua Viana Reis. All rights reserved.

;; Author: Lua <me@lua.blog.br>
;; Keywords: languages 

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; 

;;; Code:

(require 'eglot)
(require 'xdg)
(require 'lean-ts-data)

;;; Server plugin

;; A Lean plugin's compiled library is only ABI-compatible with the
;; exact Lean version that built it; loading a mismatched one can
;; silently crash the server.  The plugin is therefore built on demand,
;; once per Lean version (and per revision of its sources), into
;; `lean-ts-server-plugin-directory'.

(defconst lean-ts-server--plugin-source-directory
  (expand-file-name "plugin/" (file-name-directory
                               (or load-file-name (buffer-file-name))))
  "Directory holding the Lake project of the server plugin.")

(defcustom lean-ts-server-plugin-directory
  (expand-file-name "lean-ts-mode/plugin/"
                    (or (xdg-cache-home) user-emacs-directory))
  "Directory in which the server plugin is built and stored.
It holds one Lake build directory per Lean version, named after
the version, and the resulting libraries."
  :type 'directory
  :group 'eglot)

(defcustom lean-ts-server-plugin-auto-build t
  "Whether to build the server plugin when none matches the Lean version.
If non-nil, starting the server waits for the build to finish,
and fails if the build fails.  If nil, a server for which no
plugin has been built starts without it."
  :type 'boolean
  :group 'eglot)

(defvar lean-ts-server--plugin-builds (make-hash-table :test #'equal)
  "Table from plugin library paths to the processes building them.")

(defun lean-ts--lean-version (&optional dir)
  "Return the Lean version string reported by \"lean --version\" in DIR.
Return nil if `lean' can't be run or its version can't be parsed."
  (let ((default-directory (or dir default-directory)))
    (ignore-errors
      (with-temp-buffer
        (when (zerop (call-process "lean" nil t nil "--version"))
          (goto-char (point-min))
          ;; E.g. "4.22.0", "4.23.0-rc2", "4.24.0-nightly-2025-09-01".
          (when (re-search-forward "version \\([0-9][^, \n]*\\)" nil t)
            (match-string 1)))))))

(defun lean-ts-server--plugin-source-files ()
  "Return the plugin's source files, relative to its source directory.
Dot files and directories (among them the Lake build directory)
and the plugin's own \"lean-toolchain\" are excluded; the latter
is supplied separately for each build."
  (let ((default-directory lean-ts-server--plugin-source-directory))
    (sort (seq-remove
           (lambda (f)
             (or (string-match-p "\\(?:\\`\\|/\\)\\." f)
                 (equal f "lean-toolchain")))
           (mapcar #'file-relative-name
                   (directory-files-recursively
                    "." "" nil
                    (lambda (d)
                      (not (string-prefix-p "." (file-name-nondirectory d)))))))
          #'string<)))

(defun lean-ts-server--plugin-source-hash ()
  "Return a short hash identifying the current plugin sources."
  (let ((default-directory lean-ts-server--plugin-source-directory))
    (with-temp-buffer
      (dolist (f (lean-ts-server--plugin-source-files))
        (insert f "\0")
        (goto-char (point-max))
        (insert-file-contents-literally f)
        (goto-char (point-max)))
      (substring (secure-hash 'sha1 (current-buffer)) 0 12))))

(defconst lean-ts-server--plugin-library "libplugin_ServerPlugin.so"
  "File name of the plugin library, as Lake builds it.
Lean derives the name of the plugin's initializer from the file
name (\"initialize_plugin_ServerPlugin\"), so the library must keep
this name when stored.")

(defun lean-ts-server--plugin-store-regexp (version)
  "Return a regexp matching the names of stored plugins for Lean VERSION.
The hash is matched exactly, so that the pattern for, say, 4.35.0
does not match the directories for 4.35.0-rc1."
  (format "\\`lib-v%s-[0-9a-f]\\{12\\}\\'" (regexp-quote version)))

(defun lean-ts-server--plugin-file (version)
  "Return the path of the plugin library for Lean VERSION.
The library lies in a directory whose name records VERSION and the
hash of the plugin sources, so that a change of the sources
invalidates earlier builds; the file name itself is fixed, see
`lean-ts-server--plugin-library'."
  (expand-file-name
   lean-ts-server--plugin-library
   (expand-file-name (format "lib-v%s-%s" version
                             (lean-ts-server--plugin-source-hash))
                     lean-ts-server-plugin-directory)))

(defun lean-ts-server-plugin-build (dir &optional callback)
  "Build the server plugin for the Lean version active in DIR.

The build runs asynchronously, in a copy of the plugin sources
under `lean-ts-server-plugin-directory', with the toolchain named
by DIR's \"lean-toolchain\" file, or, if there is none, the
release matching the Lean version.  On success, call CALLBACK
with the path of the library.  Return the build process.

Interactively, build for the current project."
  (interactive
   (list (if-let* ((p (project-current))) (project-root p) default-directory)
         (lambda (so)
           (message "lean-ts: built %s; restart the server with `M-x eglot' \
to load it" so))))
  (let* ((dir (expand-file-name dir))
         (version (or (lean-ts--lean-version dir)
                      (user-error "Cannot determine the Lean version in %s" dir)))
         (so (lean-ts-server--plugin-file version))
         (build-dir (file-name-as-directory
                     (expand-file-name (concat "v" version)
                                       lean-ts-server-plugin-directory)))
         (project-toolchain (expand-file-name "lean-toolchain" dir))
         (running (gethash so lean-ts-server--plugin-builds)))
    (if (process-live-p running)
        running
      ;; Copy the sources, pinning the toolchain of the build to DIR's.
      (let ((default-directory lean-ts-server--plugin-source-directory))
        (dolist (f (lean-ts-server--plugin-source-files))
          (let ((target (expand-file-name f build-dir)))
            (make-directory (file-name-directory target) t)
            (copy-file f target t))))
      (if (file-exists-p project-toolchain)
          (copy-file project-toolchain
                     (expand-file-name "lean-toolchain" build-dir) t)
        (with-temp-file (expand-file-name "lean-toolchain" build-dir)
          (insert "leanprover/lean4:v" version "\n")))
      (let* ((default-directory build-dir)
             (buffer (get-buffer-create
                      (format "*lean-ts-plugin-build v%s*" version)))
             (proc
              (progn
                (with-current-buffer buffer
                  (let ((inhibit-read-only t))
                    (erase-buffer)
                    (insert (format "Building the server plugin for Lean %s in %s\n\n"
                                    version build-dir))))
                (make-process
                 :name (format "lean-ts-plugin-build-v%s" version)
                 :buffer buffer
                 :command (list "lake" "build")
                 :connection-type 'pipe
                 :noquery t
                 :sentinel
                 (lambda (proc _event)
                   (unless (process-live-p proc)
                     (remhash so lean-ts-server--plugin-builds)
                     (if (not (zerop (process-exit-status proc)))
                         (message "lean-ts: building the server plugin for Lean %s \
failed; see buffer %s" version (buffer-name (process-buffer proc)))
                       ;; Remove libraries built from earlier plugin sources.
                       (dolist (old (directory-files
                                     lean-ts-server-plugin-directory t
                                     (lean-ts-server--plugin-store-regexp
                                      version)))
                         (unless (equal old (directory-file-name
                                             (file-name-directory so)))
                           (delete-directory old t)))
                       (make-directory (file-name-directory so) t)
                       (copy-file (expand-file-name
                                   (concat ".lake/build/lib/"
                                           lean-ts-server--plugin-library)
                                   build-dir)
                                  so t)
                       (when callback (funcall callback so)))))))))
        (puthash so proc lean-ts-server--plugin-builds)
        (message "lean-ts: building the server plugin for Lean %s..." version)
        proc))))

(defun lean-ts-server--plugin-wait (so proc version)
  "Wait until PROC, the build of the plugin library SO, has finished.
Return SO if the build produced it; otherwise signal an error.
The build is considered finished once its sentinel has removed it
from `lean-ts-server--plugin-builds'.  Quitting stops the wait,
not the build, which a later call can wait for again."
  (let ((reporter (make-progress-reporter
                   (format "lean-ts: building the server plugin for Lean %s..."
                           version))))
    (while (eq (gethash so lean-ts-server--plugin-builds) proc)
      (accept-process-output proc 0.2)
      (progress-reporter-update reporter))
    (if (file-exists-p so)
        (progn (progress-reporter-done reporter) so)
      (error "Building the server plugin for Lean %s failed; see buffer %s \
\(set `lean-ts-server-plugin-auto-build' to nil to start the server without it)"
             version (buffer-name (process-buffer proc))))))

(defun lean-ts-server-plugin-path (&optional dir)
  "Return the path of the server plugin for the Lean version active in DIR.
If no such plugin has been built and `lean-ts-server-plugin-auto-build'
is non-nil, build it and wait for the build to finish, signaling an
error if it fails.  Return nil if the Lean version in DIR cannot be
determined, or if the plugin is missing and auto-building is off."
  (let ((dir (or dir default-directory)))
    (when-let* ((version (lean-ts--lean-version dir)))
      (let ((so (lean-ts-server--plugin-file version)))
        (cond ((file-exists-p so) so)
              (lean-ts-server-plugin-auto-build
               (lean-ts-server--plugin-wait
                so (lean-ts-server-plugin-build dir) version)))))))

;; Eglot subclass definition
(defclass lean-ts-eglot-server (eglot-lsp-server) ()
  :documentation "Lean server class for Eglot.")

(cl-defmethod eglot-client-capabilities ((server lean-ts-eglot-server))
  (plist-put (cl-call-next-method server)
             :lean '(:silentDiagnosticSupport t)))

;; 2. Define an overlay category that places text in the left margin
(put 'my-margin-category 'before-string
     (propertize "!!" 'display '((margin left-margin) face error)))

;; 3. Apply properties directly to your custom diagnostic symbol
(put 'lean-accomplished 'flymake-margin-string "✓")
(put 'lean-accomplished 'flymake-severity 0)

(defvar-local lean-ts--accomplished-diags nil
  "Buffer-local storage for Lean goal diagnostics.")

(cl-defmethod eglot-handle-notification
  ((server lean-ts-eglot-server)
   (method (eql textDocument/publishDiagnostics))
   &key uri diagnostics version &allow-other-keys)
  (let (standard-diags lean-diags)
    (cl-loop for diag across diagnostics do
             (if-let* ((tags (plist-get diag :leanTags))
                       ((seq-contains-p tags 2 #'eq)))
                 (push diag lean-diags)
               (push diag standard-diags)))
    (when-let* ((path (eglot-uri-to-path uri))
                (buf (find-buffer-visiting path)))
      (with-current-buffer buf
        (setq lean-ts--accomplished-diags lean-diags)))
    (lean-ts-server--publish-dependency-diagnostics
     server uri diagnostics
     (lambda (uri diagnostics)
       (cl-call-next-method server method :uri uri :diagnostics diagnostics)))
    (cl-call-next-method server method
                         :uri uri
                         :version version
                         :diagnostics (vconcat standard-diags))))

;;; Errors in dependencies
;;
;; When the imports of a file fail to build, the server reports Lake's
;; whole output as one error on the file's first line.  The messages in
;; it for other files are published again on those files, so that
;; Flymake lists them for the project (`flymake-show-project-diagnostics')
;; and jumps to them.  Files open in Eglot are skipped: their own worker
;; reports on them.

(defconst lean-ts-server--setup-failure-regexp
  (rx bos "`" (* (not (any "`\n"))) " setup-file "
      (* (not (any "`\n"))) "` failed:")
  "Regexp matching the message of a failed `lake setup-file'.")

(defconst lean-ts-server--lake-message-regexp
  (rx bol (group (or "error" "warning" "info")) ": "
      (group (+? nonl) ".lean")
      (? ":" (group (+ digit)) ":" (group (+ digit)))
      ": ")
  "Regexp matching the first line of a message of Lake on a Lean file.")

(defconst lean-ts-server--lake-entry-regexp
  (rx bol (or (seq (or "error" "warning" "info" "trace") ": ")
              (seq (any "✖⚠✔") " [")
              "Some required targets logged failures:"
              "Failed to build module dependencies."))
  "Regexp matching the first line of an entry of Lake's output.")

(defun lean-ts-server--lake-file (file output root)
  "Return the absolute name of FILE, named in the Lake OUTPUT.
Lake names files relative to their package: look the file up in the
`lean' command lines of OUTPUT, or else take it relative to ROOT."
  (expand-file-name
   (if (and (not (file-name-absolute-p file))
            (string-match (rx " " (group "/" (*? (not (any " \n"))) "/"
                                         (literal file))
                              (or " " eol))
                          output))
       (match-string 1 output)
     file)
   root))

(defun lean-ts-server--lake-diagnostics (output root)
  "Return the messages on Lean files in the Lake OUTPUT as LSP diagnostics.
Return a list of (FILE . DIAGNOSTIC), with FILE absolute; see
`lean-ts-server--lake-file' for ROOT."
  (with-temp-buffer
    (insert output)
    (goto-char (point-min))
    (let (diags)
      (while (re-search-forward lean-ts-server--lake-message-regexp nil t)
        (let* ((severity (pcase (match-string 1)
                           ("error" 1) ("warning" 2) (_ 3)))
               (file (match-string 2))
               (pos (list :line (if (match-beginning 3)
                                    (1- (string-to-number (match-string 3)))
                                  0)
                          :character (if (match-beginning 4)
                                         (string-to-number (match-string 4))
                                       0)))
               (start (point)))
          (forward-line)
          (while (not (or (eobp)
                          (looking-at lean-ts-server--lake-entry-regexp)))
            (forward-line))
          (push (cons (lean-ts-server--lake-file file output root)
                      (list :range (list :start pos :end pos)
                            :severity severity
                            :source "Lake"
                            :message (string-trim-right
                                      (buffer-substring-no-properties
                                       start (point)))))
                diags)))
      (nreverse diags))))

(defvar lean-ts-server--dependency-diagnostics
  (make-hash-table :test #'eq :weakness 'key)
  "Diagnostics published on dependencies, per server.
Each server maps to a hash table from the URI of a file whose imports
failed to build to an alist (URI . DIAGNOSTICS) of what was published
for its dependencies.")

(defun lean-ts-server--publish-dependency-diagnostics
    (server uri diagnostics publish)
  "Publish the messages on other files in DIAGNOSTICS on those files.
DIAGNOSTICS are those SERVER published for URI; the ones published
before for URI are withdrawn.  PUBLISH is called with a URI and a
vector of diagnostics to publish for it."
  (let ((table (with-memoization
                   (gethash server lean-ts-server--dependency-diagnostics)
                 (make-hash-table :test #'equal)))
        (root (project-root (eglot--project server)))
        (new nil))
    (seq-doseq (diag diagnostics)
      (when (string-match-p lean-ts-server--setup-failure-regexp
                            (plist-get diag :message))
        (pcase-dolist (`(,file . ,dep-diag)
                       (lean-ts-server--lake-diagnostics
                        (plist-get diag :message) root))
          (when (file-exists-p file)
            (push dep-diag
                  (alist-get (eglot-path-to-uri file) new nil nil #'equal))))))
    (let ((old (gethash uri table)))
      (if new (puthash uri new table) (remhash uri table))
      (dolist (dep (seq-union (mapcar #'car old) (mapcar #'car new)))
        ;; Several files may fail on the same dependency.
        (let ((diags (seq-uniq
                      (cl-loop for alist being the hash-values of table
                               append (alist-get dep alist nil nil #'equal))))
              (path (expand-file-name (eglot-uri-to-path dep))))
          (cond
           ((null diags)
            ;; Not through PUBLISH: on an open file, that would also
            ;; erase the diagnostics of the file's own worker.
            (setq flymake-list-only-diagnostics
                  (cl-delete path flymake-list-only-diagnostics
                             :key #'car :test #'equal)))
           ((not (eglot--find-buffer-visiting server path))
            (funcall publish dep (vconcat diags)))))))))

(defun my-lean-flymake-backend (report-fn &rest _args)
  "Flymake backend for Lean accomplished goals."
  (let ((diags nil))
    ;; Iterate over the saved buffer-local JSON diagnostics
    (dolist (diag-json lean-ts--accomplished-diags)
      (let* ((range (plist-get diag-json :range))
             ;; Eglot provides a helper to convert LSP ranges to buffer positions
             (bounds (eglot-range-region range)) 
             (message (plist-get diag-json :message)))
        (push (flymake-make-diagnostic
               (current-buffer)
               (car bounds) (cdr bounds)
               'lean-accomplished ;; Your custom type with the checkmark
               message)
              diags)))
    ;; Report them to Flymake
    (funcall report-fn diags)))

;; Setup Eglot.  `setf' on `alist-get' adds the entry if it is missing
;; (as in a fresh Emacs) and replaces it otherwise.
(setf (alist-get 'lean-ts-mode eglot-server-programs)
      (lambda (_interactive project)
        (let ((plugin (lean-ts-server-plugin-path
                       (and project (project-root project)))))
          `(lean-ts-eglot-server "lake" "serve"
                                 ,@(when plugin (list "--" "--plugin" plugin))))))

(add-to-list 'eglot-semantic-token-types "leanSorryLike")

(defface eglot-semantic-leanSorryLike
  '((t (:inherit font-lock-warning-face)))
  "Face for painting a `leanSorryLike' LSP semantic token."
  :group 'eglot-semantic-fontification)

(cl-defmethod eglot-handle-request
  ((server lean-ts-eglot-server) (_method (eql workspace/semanticTokens/refresh)))
  "Handle a semanticTokens/refresh request from SERVER."
  (dolist (buffer (eglot--managed-buffers server))
    (eglot--when-live-buffer buffer
      (setf (plist-get eglot--semtok-state :docver) nil)
      (eglot--widening (font-lock-flush)))))

;; Commands (requests)
(defun lean-ts-restart-file ()
  "Refresh the file dependencies.

This function restarts the server subprocess for the current
file, recompiling, and reloading all imports."
  (interactive)
  (when eglot--managed-mode
    (eglot--signal-textDocument/didClose)
    (eglot--signal-textDocument/didOpen)))


(provide 'lean-ts-server)
;;; lean-ts-server.el ends here
