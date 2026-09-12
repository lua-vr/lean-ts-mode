;;; lean-ts-math-org.el --- Org LaTeX preview backend for lean-ts-math -*- lexical-binding: t -*-

;; Author: Lua <me@lua.blog.br>
;; Version: 0.1
;; Package-Requires: ((emacs "31.1") (org "9.8pre"))
;; Keywords: languages, tex

;;; Commentary:

;; The `org' backend of `lean-ts-math-mode', rendering with
;; `org-latex-preview-place'.  The images follow the `org-latex-preview'
;; options: `org-latex-preview-process-default',
;; `org-latex-preview-appearance-options', `org-latex-preview-preamble'...
;; Uses internals of org-latex-preview.el (Org 9.8).

;;; Code:

(require 'lean-ts-math)
(require 'org-latex-preview)

(defcustom lean-ts-math-org-face 'font-lock-doc-face
  "Face whose foreground colors the previews."
  :type 'face
  :group 'lean-ts-math)

(defcustom lean-ts-math-org-compiler "xelatex"
  "LaTeX compiler for the previews.
unicode-math needs \"xelatex\" or \"lualatex\"."
  :type 'string
  :group 'lean-ts-math)

(defcustom lean-ts-math-org-preamble-extra "\\usepackage{unicode-math}"
  "LaTeX appended to the Org preview preamble."
  :type 'string
  :group 'lean-ts-math)

(defvar lean-ts-math-org--preamble nil
  "Cached LaTeX preamble.  Set to nil to recompute it.")

(defun lean-ts-math-org--preamble ()
  "Return the preamble of an empty Org buffer, cached.
It is made for `lean-ts-math-org-compiler' and ends with
`lean-ts-math-org-preamble-extra'."
  (or lean-ts-math-org--preamble
      (setq lean-ts-math-org--preamble
            (concat
             (with-temp-buffer
               (let ((org-mode-hook nil)
                     (org-latex-compiler lean-ts-math-org-compiler))
                 (org-mode)
                 (org-latex-preview--get-preamble)))
             lean-ts-math-org-preamble-extra "\n"))))

(defun lean-ts-math-org--place (entries)
  "Preview ENTRIES with `org-latex-preview-place'.
The foreground is that of `lean-ts-math-org-face', not of the text
around the math, which depends on whether it is fontified yet."
  (let ((org-latex-compiler lean-ts-math-org-compiler)
        ;; Precompilation only works with pdflatex.
        (org-latex-preview-process-precompile
         (and (equal lean-ts-math-org-compiler "pdflatex")
              org-latex-preview-process-precompile))
        (org-latex-preview-appearance-options
         (plist-put (copy-sequence org-latex-preview-appearance-options)
                    :foreground
                    (face-attribute lean-ts-math-org-face :foreground nil 'default))))
    (org-latex-preview-place
     org-latex-preview-process-default
     (mapcar (pcase-lambda (`(,beg ,end ,tex ,display))
               (list beg end (format (if display "\\[%s\\]" "\\(%s\\)") tex)))
             entries)
     nil (lean-ts-math-org--preamble))))

(defun lean-ts-math-org--overlay-p (ov)
  "Non-nil if OV is an Org LaTeX preview overlay."
  (eq (overlay-get ov 'org-overlay-type) 'org-latex-overlay))

;; As `org-latex-preview-mode--open-this-overlay'.
(defun lean-ts-math-org--reveal (ov)
  "Show the source under OV."
  (overlay-put ov 'display nil)
  (overlay-put ov 'org-view-text t)
  (when-let* ((f (overlay-get ov 'face)))
    (overlay-put ov 'org-hidden-face f)
    (overlay-put ov 'face nil)))

;; As `org-latex-preview-mode--close-previous-overlay'.
(defun lean-ts-math-org--conceal (ov)
  "Show the image of OV."
  (overlay-put ov 'org-view-text nil)
  (when-let* ((f (overlay-get ov 'org-hidden-face)))
    (unless (eq f 'org-latex-preview-processing-face)
      (overlay-put ov 'face f))
    (overlay-put ov 'org-hidden-face nil))
  (overlay-put ov 'display (overlay-get ov 'org-preview-image)))

(defun lean-ts-math-org--image (ov)
  "Return the image spec of OV."
  (overlay-get ov 'org-preview-image))

(defun lean-ts-math-org--recolor (ov)
  "Give the preview OV the face `lean-ts-math-org-face'.
SVG images take their color from the overlay face, which Org sets to
the face of the text around OV."
  (when (lean-ts-math-org--overlay-p ov)
    (dolist (prop '(face org-hidden-face))
      (let ((f (overlay-get ov prop)))
        (when (and f (not (memq f '(error org-latex-preview-processing-face))))
          (overlay-put ov prop (list lean-ts-math-org-face 'default)))))))

(defun lean-ts-math-org--setup ()
  "Recolor arriving images and report them to `lean-ts-math'."
  (add-hook 'org-latex-preview-overlay-update-functions
            #'lean-ts-math-org--recolor -10 t)
  (add-hook 'org-latex-preview-overlay-update-functions
            #'lean-ts-math-image-updated nil t))

(defun lean-ts-math-org--teardown ()
  "Undo `lean-ts-math-org--setup'."
  (remove-hook 'org-latex-preview-overlay-update-functions
               #'lean-ts-math-org--recolor t)
  (remove-hook 'org-latex-preview-overlay-update-functions
               #'lean-ts-math-image-updated t))

(lean-ts-math-define-backend
 'org
 :place #'lean-ts-math-org--place
 :overlay-p #'lean-ts-math-org--overlay-p
 :reveal #'lean-ts-math-org--reveal
 :conceal #'lean-ts-math-org--conceal
 :image #'lean-ts-math-org--image
 :setup #'lean-ts-math-org--setup
 :teardown #'lean-ts-math-org--teardown)

(provide 'lean-ts-math-org)
;;; lean-ts-math-org.el ends here
