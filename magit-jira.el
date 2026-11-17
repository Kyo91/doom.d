;;; magit-jira.el --- Start Jira branches from magit -*- lexical-binding: t; -*-

;;; Commentary:
;; `my/magit-jira-branch' checks out the main branch, pulls it, and creates a
;; new branch named after a Jira ticket.  Candidates come from the vulpea
;; notes written by jira.el (tag `jira'), using the file-level JIRA_*
;; properties.  Notes generated before those properties existed need one
;; `my/jira-refresh' before they show up.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

;; vulpea (deferred until `doom-first-input-hook'), magit, and marginalia are
;; all lazy-loaded.  Nothing at the top level of this file may touch their
;; functions or variables.  Configuration goes in `after!' blocks, and commands
;; `require' what they use at call time.

(declare-function vulpea-db-query-by-tags-some "vulpea-db-query")
(declare-function vulpea-note-properties "vulpea-note")
(declare-function vulpea-note-title "vulpea-note")
(declare-function magit-main-branch "magit-git")
(declare-function magit-toplevel "magit-git")
(declare-function magit-get-current-branch "magit-git")
(declare-function magit-branch-p "magit-git")
(declare-function magit-git-success "magit-git")
(declare-function magit-call-git "magit-process")
(declare-function magit-run-git "magit-process")
(declare-function magit-run-git-async "magit-process")
(declare-function magit-process-sentinel "magit-process")
(declare-function magit-process-buffer "magit-process")
(defvar magit-this-process)
(defvar magit-process-raise-error)

(defgroup my/magit-jira nil
  "Create magit branches from Jira notes."
  :group 'magit)

(defcustom my/magit-jira-assignee "Sam Blumenthal"
  "Jira display name treated as \"me\" when choosing branch candidates."
  :type 'string)

(defcustom my/magit-jira-excluded-statuses
  '("Done" "Closed" "Trash" "Canceled" "Cancelled" "Change Cancelled")
  "Jira statuses that are not offered as branch candidates."
  :type '(repeat string))

(defcustom my/magit-jira-status-order
  '("In Progress" "Validation" "Next" "On Deck" "New" "Backlog")
  "Statuses listed first, in this order, in the branch prompt."
  :type '(repeat string))

(defcustom my/magit-jira-pull-arguments '("--ff-only")
  "Extra arguments passed to `git pull' when updating the main branch."
  :type '(repeat string))

;;; Candidates

(defun my/magit-jira--slug (key summary)
  "Return a lower kebab-case branch name for Jira KEY and SUMMARY."
  (let ((slug (downcase (concat key " " (or summary "")))))
    (setq slug (replace-regexp-in-string "[^a-z0-9]+" "-" slug))
    (string-trim slug "-+" "-+")))

(defun my/magit-jira--summary (note key)
  "Return NOTE's Jira summary, stripping the leading KEY from its title."
  (let ((title (vulpea-note-title note)))
    (if (string-prefix-p key title)
        (string-trim-left (substring title (length key)) "[ \t—–:-]+")
      title)))

(defun my/magit-jira--status-rank (status)
  "Return the sort rank of STATUS."
  (or (seq-position my/magit-jira-status-order status)
      (length my/magit-jira-status-order)))

(defun my/magit-jira--key-number (key)
  "Return the numeric part of Jira KEY."
  (string-to-number (car (last (split-string key "-")))))

(defun my/magit-jira--candidates ()
  "Return branch candidates as (SLUG . PLIST), best first.
Candidates are open issues assigned to `my/magit-jira-assignee', or open
issues whose parent is an Epic assigned to them."
  (require 'vulpea)
  (let* ((entries
          (delq nil
                (mapcar
                 (lambda (note)
                   (let* ((props (vulpea-note-properties note))
                          (key (cdr (assoc "JIRA_KEY" props))))
                     (when key
                       (list :key key
                             :summary (my/magit-jira--summary note key)
                             :type (cdr (assoc "JIRA_TYPE" props))
                             :status (cdr (assoc "JIRA_STATUS" props))
                             :assignee (cdr (assoc "JIRA_ASSIGNEE" props))
                             :parent (cdr (assoc "JIRA_PARENT" props))))))
                 (vulpea-db-query-by-tags-some '("jira")))))
         (mine-p (lambda (e)
                   (equal (plist-get e :assignee) my/magit-jira-assignee)))
         (my-epics
          (mapcar (lambda (e) (plist-get e :key))
                  (seq-filter (lambda (e)
                                (and (funcall mine-p e)
                                     (equal (plist-get e :type) "Epic")))
                              entries)))
         (selected
          (seq-filter
           (lambda (e)
             (and (not (member (plist-get e :status)
                               my/magit-jira-excluded-statuses))
                  (or (funcall mine-p e)
                      (member (plist-get e :parent) my-epics))))
           entries)))
    (unless entries
      (message "No Jira notes have file-level JIRA_* properties yet; run M-x my/jira-refresh"))
    (setq selected
          (sort selected
                (lambda (a b)
                  (let ((ra (my/magit-jira--status-rank (plist-get a :status)))
                        (rb (my/magit-jira--status-rank (plist-get b :status))))
                    (if (/= ra rb)
                        (< ra rb)
                      (> (my/magit-jira--key-number (plist-get a :key))
                         (my/magit-jira--key-number (plist-get b :key))))))))
    (mapcar (lambda (e)
              (cons (my/magit-jira--slug (plist-get e :key)
                                         (plist-get e :summary))
                    e))
            selected)))

;;; Annotation (marginalia)

(defvar my/magit-jira--current-candidates nil
  "Alist of candidates for the active branch prompt.")

(defun my/magit-jira--tag (value)
  "Return VALUE as a #CamelCase tag, e.g. \"In Progress\" -> \"#InProgress\"."
  (concat "#" (replace-regexp-in-string "[^[:alnum:]]+" "" (or value "?"))))

(defun my/magit-jira--annotate (candidate)
  "Return the marginalia annotation for branch CANDIDATE."
  (when-let* ((entry (cdr (assoc candidate my/magit-jira--current-candidates))))
    (let ((type (my/magit-jira--tag (plist-get entry :type)))
          (status (my/magit-jira--tag (plist-get entry :status)))
          (parent (plist-get entry :parent)))
      (concat
       "  "
       (propertize (format "%-14s" type) 'face 'font-lock-type-face)
       " "
       (propertize (format "%-16s" status) 'face 'font-lock-keyword-face)
       (if parent
           (concat " " (propertize (concat "^" parent)
                                   'face 'font-lock-comment-face))
         "")))))

;; The completion table also provides `annotation-function' directly, so
;; annotations work before marginalia loads.  This entry makes marginalia
;; (and `marginalia-cycle') use them for the `jira-branch' category.
;;
;; marginalia renamed `marginalia-annotator-registry' to `marginalia-annotators'.
;; An error inside this `after!' body would abort loading marginalia itself,
;; so look up whichever variable exists and never signal.
(after! marginalia
  (when-let* ((var (seq-find #'boundp '(marginalia-annotators
                                        marginalia-annotator-registry))))
    (set var (cons '(jira-branch my/magit-jira--annotate builtin none)
                   (assq-delete-all 'jira-branch (symbol-value var))))))

(defun my/magit-jira-read-branch-name ()
  "Read a new branch name, completing from Jira tickets.
Any input is accepted.  To submit edited text that still matches a
candidate, use `vertico-exit-input' (M-RET) instead of RET."
  (let* ((my/magit-jira--current-candidates (my/magit-jira--candidates))
         (names (mapcar #'car my/magit-jira--current-candidates))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      `(metadata (category . jira-branch)
                                 (annotation-function . my/magit-jira--annotate)
                                 (display-sort-function . identity)
                                 (cycle-sort-function . identity))
                    (complete-with-action action names string pred))))
         (name (string-trim
                (completing-read "New Jira branch (M-RET: use input as typed): "
                                 table nil nil))))
    (when (string-empty-p name)
      (user-error "Branch name must not be empty"))
    name))

;;; Command

(defun my/magit-jira--create-branch (branch)
  "Create and check out BRANCH at the current HEAD."
  (magit-run-git "checkout" "-b" branch)
  (message "Checked out new branch %s" branch))

(defun my/magit-jira-branch (branch)
  "Check out and pull the main branch, then create and check out BRANCH.
Interactively, BRANCH is read with Jira ticket completion."
  (interactive
   (progn
     (require 'magit)
     (unless (magit-toplevel)
       (user-error "Not inside a Git repository"))
     (list (my/magit-jira-read-branch-name))))
  (require 'magit)
  (let ((directory default-directory)
        (main (or (magit-main-branch)
                  (user-error "Cannot determine the main branch"))))
    (unless (magit-git-success "check-ref-format" "--branch" branch)
      (user-error "Invalid branch name: %s" branch))
    (when (magit-branch-p branch)
      (user-error "Branch %s already exists" branch))
    (unless (equal (magit-get-current-branch) main)
      (unless (zerop (magit-call-git "checkout" main))
        (magit-process-buffer)
        (user-error "Could not check out %s (see the magit process buffer)"
                    main)))
    (message "Pulling %s..." main)
    (apply #'magit-run-git-async "pull" my/magit-jira-pull-arguments)
    (set-process-sentinel
     magit-this-process
     (lambda (process event)
       (when (memq (process-status process) '(exit signal))
         (let ((magit-process-raise-error t))
           (magit-process-sentinel process event))
         (when (and (eq (process-status process) 'exit)
                    (zerop (process-exit-status process)))
           (let ((default-directory directory))
             (my/magit-jira--create-branch branch))))))))

(after! magit-branch
  (transient-append-suffix 'magit-branch "c"
    '("j" "new Jira branch from main" my/magit-jira-branch)))

(provide 'my-magit-jira)
;;; magit-jira.el ends here
