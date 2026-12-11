;;; jira.el -*- lexical-binding: t; -*-

;; Jira Data Center support.  Everything is read-only except
;; `my/update-program-status', which edits a Program's Status Update and
;; Health fields.

(require 'auth-source)
(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'url)
(require 'url-http)
(require 'url-util)

(defvar url-http-end-of-headers)
(defvar url-http-response-status)

(defgroup my-jira nil
  "Access to Jira from Emacs."
  :group 'tools)

(defcustom my/jira-base-url "https://jira.drwholdings.com"
  "Base URL for the Jira Data Center instance, without a trailing slash."
  :type 'string
  :group 'my-jira)

(defcustom my/jira-auth-user "jira-pat"
  "Login used to find the Jira PAT in `auth-source'."
  :type 'string
  :group 'my-jira)

(defcustom my/jira-assigned-projects '(UPCMP UPORC)
  "Projects searched for issues assigned to the current Jira user."
  :type '(repeat symbol)
  :group 'my-jira)

(defcustom my/jira-watched-projects
  '(UPCMP UPORC CMP HELP UPSUP UPPI PROJ UPXD)
  "Projects searched for issues watched by the current Jira user."
  :type '(repeat symbol)
  :group 'my-jira)

(defcustom my/jira-excluded-statuses
  '("Canceled" "Change Cancelled" "Trash" "Cancelled")
  "Jira status names excluded from assigned and watched seed searches.

This does not filter one-hop context issues."
  :type '(repeat string)
  :group 'my-jira)

(defcustom my/jira-seed-max-age-days 365
  "Maximum age in days of issues included in seed searches.

This does not limit one-hop context issues."
  :type 'integer
  :group 'my-jira)

(defcustom my/jira-request-timeout 30
  "Seconds to wait for a Jira request before giving up."
  :type 'integer
  :group 'my-jira)

(defcustom my/jira-page-size 100
  "Number of issues requested from Jira in each search page."
  :type 'integer
  :group 'my-jira)

(defcustom my/jira-key-batch-size 50
  "Maximum number of Jira keys interpolated into one JQL query."
  :type 'integer
  :group 'my-jira)

(defcustom my/jira-node-directory
  (expand-file-name
   "work/jira/"
   (if (boundp 'my/notes-directory)
       my/notes-directory
     "~/agenda/roam/"))
  "Directory containing generated Jira issue notes."
  :type 'directory
  :group 'my-jira)

(defcustom my/jira-epic-link-field "customfield_10010"
  "Jira custom field ID containing a story's epic key.

The default is the Epic Link field reported by `my/jira-diagnose'."
  :type '(choice (const :tag "Not configured" nil) string)
  :group 'my-jira)

(defcustom my/jira-parent-link-field "customfield_14202"
  "Jira custom field ID containing an Advanced Roadmaps parent."
  :type '(choice (const :tag "Not configured" nil) string)
  :group 'my-jira)

(defcustom my/jira-dashboard-file
  (expand-file-name
   "work/jira-dashboard.org"
   (if (boundp 'my/notes-directory)
       my/notes-directory
     "~/agenda/roam/"))
  "Generated Org dashboard for Jira issues."
  :type 'file
  :group 'my-jira)

(defcustom my/jira-confirm-write-count 250
  "Ask before an interactive refresh writes more than this many nodes."
  :type 'integer
  :group 'my-jira)

(defcustom my/jira-write-batch-size 25
  "Number of Org files written before yielding back to Emacs."
  :type 'integer
  :group 'my-jira)

(defcustom my/jira-write-batch-delay 0.01
  "Seconds to yield between batches of generated Org files."
  :type 'number
  :group 'my-jira)

(defcustom my/jira-index-written-nodes t
  "When non-nil, incrementally update the vulpea database after each write."
  :type 'boolean
  :group 'my-jira)

(defcustom my/jira-cleanup-trash-nodes-after-refresh nil
  "When non-nil, move Jira nodes with status Trash to the system Trash.

Cleanup runs after a successful refresh has written its dashboard. This is
disabled by default because generated nodes can contain user-owned Notes."
  :type 'boolean
  :group 'my-jira)

(defconst my/jira--diagnostic-buffer "*Jira Diagnostic*")

(cl-defstruct (my/jira-operation
               (:constructor my/jira--make-operation))
  id kind phase canceled request-buffer request-timer work-timer
  issues pending-issues written-files started-at)

(defvar my/jira--active-operation nil
  "The currently running Jira operation, or nil.")

(defun my/jira--host ()
  "Return the hostname from `my/jira-base-url'."
  (or (url-host (url-generic-parse-url my/jira-base-url))
      (user-error "Invalid `my/jira-base-url': %s" my/jira-base-url)))

(defun my/jira--pat ()
  "Return the Jira PAT obtained from `auth-source'."
  (let* ((entry (car (auth-source-search
                      :host (my/jira--host)
                      :user my/jira-auth-user
                      :require '(:secret)
                      :max 1)))
         (secret (plist-get entry :secret))
         (value (if (functionp secret) (funcall secret) secret)))
    (unless (and (stringp value) (not (string-empty-p value)))
      (user-error
       "No Jira PAT found for host %s and login %s"
       (my/jira--host) my/jira-auth-user))
    value))

(defun my/jira--url (path &optional query)
  "Build a Jira URL for PATH and optional QUERY alist."
  (concat (string-remove-suffix "/" my/jira-base-url)
          "/" (string-remove-prefix "/" path)
          (when query
            (concat "?" (url-build-query-string query)))))

(defun my/jira--operation-live-p (operation)
  "Return non-nil when OPERATION is active and has not been canceled."
  (and (eq operation my/jira--active-operation)
       (not (my/jira-operation-canceled operation))))

(defun my/jira--cancel-timer (timer)
  "Cancel TIMER when it is a live timer."
  (when (timerp timer)
    (cancel-timer timer)))

(defun my/jira--clear-request (operation)
  "Clear OPERATION's current HTTP request bookkeeping."
  (my/jira--cancel-timer (my/jira-operation-request-timer operation))
  (setf (my/jira-operation-request-buffer operation) nil
        (my/jira-operation-request-timer operation) nil))

(defun my/jira--finish-operation (operation message-text)
  "Finish OPERATION successfully and display MESSAGE-TEXT."
  (when (eq operation my/jira--active-operation)
    (my/jira--clear-request operation)
    (my/jira--cancel-timer (my/jira-operation-work-timer operation))
    (setf (my/jira-operation-work-timer operation) nil)
    (setq my/jira--active-operation nil)
    (message "%s" message-text)))

(defun my/jira--fail-operation (operation error-text)
  "Stop OPERATION and report ERROR-TEXT without modifying the dashboard."
  (when (eq operation my/jira--active-operation)
    (my/jira--clear-request operation)
    (my/jira--cancel-timer (my/jira-operation-work-timer operation))
    (setf (my/jira-operation-canceled operation) t
          (my/jira-operation-work-timer operation) nil)
    (setq my/jira--active-operation nil)
    (message "Jira %s failed: %s"
             (my/jira-operation-kind operation) error-text)))

(defun my/jira--request-timeout (operation buffer path on-error)
  "Cancel OPERATION's request BUFFER for PATH and call ON-ERROR."
  (when (and (my/jira--operation-live-p operation)
             (eq buffer (my/jira-operation-request-buffer operation)))
    (when (buffer-live-p buffer)
      (kill-buffer buffer))
    (my/jira--clear-request operation)
    (funcall on-error (format "Request timed out after %ss: %s"
                              my/jira-request-timeout path))))

(defun my/jira--handle-json-response
    (status operation buffer path on-success on-error)
  "Handle an asynchronous Jira response in BUFFER.

STATUS is supplied by `url-retrieve'. OPERATION owns the request. PATH is used
only for sanitized errors. ON-SUCCESS receives parsed JSON; ON-ERROR receives
an error string."
  (when (buffer-live-p buffer)
    (let (result error-text)
      (unwind-protect
          (when (my/jira--operation-live-p operation)
            (cond
             ((plist-get status :error)
              (setq error-text (format "Network error requesting %s: %s"
                                       path (plist-get status :error))))
             ((not (and (integerp url-http-response-status)
                        (<= 200 url-http-response-status)
                        (< url-http-response-status 300)))
              (let ((detail (my/jira--response-error-detail)))
                (setq error-text
                      (format "Request %s returned HTTP %s%s"
                              path (or url-http-response-status "unknown")
                              (if detail (concat ": " detail) "")))))
             (t
              (condition-case err
                  (setq result (my/jira--response-json))
                (error
                 (setq error-text
                       (format "Invalid JSON from %s: %s"
                               path (error-message-string err))))))))
        (when (eq buffer (my/jira-operation-request-buffer operation))
          (my/jira--clear-request operation))
        (kill-buffer buffer))
      (when (my/jira--operation-live-p operation)
        (condition-case err
            (if error-text
                (funcall on-error error-text)
              (funcall on-success result))
          (quit
           (my/jira--fail-operation operation "Canceled by user"))
          (error
           (my/jira--fail-operation operation
                                    (error-message-string err))))))))

(defun my/jira--response-json ()
  "Parse the JSON body of the current URL response buffer.

Return nil when the body is empty, as for HTTP 204 No Content."
  (goto-char url-http-end-of-headers)
  (skip-chars-forward " \t\r\n")
  (unless (eobp)
    (json-parse-buffer :object-type 'alist
                       :array-type 'list
                       :null-object nil
                       :false-object nil)))

(defun my/jira--response-error-detail ()
  "Return Jira's error messages from the current response buffer, or nil."
  (condition-case nil
      (let* ((json (my/jira--response-json))
             (messages
              (append
               (seq-filter #'stringp (alist-get 'errorMessages json))
               (mapcar (lambda (entry)
                         (format "%s: %s" (car entry) (cdr entry)))
                       (alist-get 'errors json)))))
        (when messages
          (string-join messages "; ")))
    (error nil)))

(defun my/jira--encode-json (value)
  "Return VALUE serialized as a unibyte UTF-8 JSON string."
  (let ((json (json-serialize value)))
    (if (multibyte-string-p json)
        (encode-coding-string json 'utf-8 t)
      json)))

(defun my/jira--get-json-async
    (operation path query on-success on-error)
  "Asynchronously GET Jira PATH with QUERY for OPERATION.

ON-SUCCESS receives parsed JSON. ON-ERROR receives a sanitized error string."
  (my/jira--request-json-async
   operation "GET" path query nil on-success on-error))

(defun my/jira--request-json-async
    (operation method path query body on-success on-error)
  "Asynchronously send an HTTP METHOD request to Jira PATH for OPERATION.

QUERY is an optional query alist. BODY, when non-nil, is serialized as JSON.
ON-SUCCESS receives parsed JSON, or nil for an empty response. ON-ERROR
receives a sanitized error string. The credential and response are never
written to disk."
  (when (my/jira--operation-live-p operation)
    (condition-case err
        (let* ((url-request-method method)
               (url-request-extra-headers
                `(("Authorization" . ,(concat "Bearer " (my/jira--pat)))
                  ("Accept" . "application/json")
                  ,@(when body
                      '(("Content-Type" . "application/json")))))
               (url-request-data (and body (my/jira--encode-json body)))
               (url-user-agent "Emacs Jira client")
               (request-url (my/jira--url path query))
               buffer)
          (setq buffer
                (url-retrieve
                 request-url
                 (lambda (status)
                   (my/jira--handle-json-response
                    status operation (current-buffer) path
                    on-success on-error))
                 nil t t))
          (unless (buffer-live-p buffer)
            (error "Could not start request"))
          (setf (my/jira-operation-request-buffer operation) buffer
                (my/jira-operation-request-timer operation)
                (run-at-time my/jira-request-timeout nil
                             #'my/jira--request-timeout
                             operation buffer path on-error)))
      (error
       (funcall on-error
                (format "Could not request %s: %s"
                        path (error-message-string err)))))))

(defun my/jira--search-fields ()
  "Return the Jira fields needed by the importer."
  (string-join
   (append '("summary" "description" "status" "issuetype" "assignee"
             "updated" "parent" "issuelinks" "project")
           (delq nil (list my/jira-epic-link-field
                           my/jira-parent-link-field)))
   ","))

(defun my/jira--search-all-async
    (operation jql label on-success on-error &optional start issues)
  "Asynchronously retrieve every Jira issue matching JQL.

LABEL describes this search in progress messages. ON-SUCCESS receives all
issues and ON-ERROR receives an error string. START and ISSUES are internal
pagination state."
  (let ((start (or start 0))
        (issues (or issues nil)))
    (my/jira--get-json-async
     operation "/rest/api/2/search"
     `(("jql" ,jql)
       ("startAt" ,(number-to-string start))
       ("maxResults" ,(number-to-string my/jira-page-size))
       ("fields" ,(my/jira--search-fields)))
     (lambda (response)
       (let* ((page (alist-get 'issues response))
              (total (or (alist-get 'total response) 0))
              (next-issues (nconc issues (copy-sequence page)))
              (next-start (+ start (length page))))
         (message "Jira refresh: %s %d/%d" label next-start total)
         (cond
          ((>= next-start total)
           (funcall on-success next-issues))
          ((null page)
           (funcall on-error
                    (format "Jira returned an empty page at %d/%d for %s"
                            next-start total label)))
          (t
           (my/jira--search-all-async
            operation jql label on-success on-error next-start next-issues)))))
     on-error)))

(defun my/jira--issue-key (issue)
  "Return ISSUE's Jira key."
  (alist-get 'key issue))

(defun my/jira--valid-key-p (key)
  "Return non-nil when KEY has the shape of a Jira issue key."
  (let ((case-fold-search nil))
    (and (stringp key)
         (string-match (rx string-start
                           upper
                           (+ (or upper digit "_"))
                           "-" (group (+ digit))
                           string-end)
                       key)
         (> (string-to-number (match-string 1 key)) 0))))

(defun my/jira--valid-project-p (project)
  "Return non-nil when PROJECT is a safe Jira project symbol."
  (let ((case-fold-search nil))
    (and (symbolp project)
         (not (keywordp project))
         (string-match-p (rx string-start upper
                             (* (or upper digit "_")) string-end)
                         (symbol-name project)))))

(defun my/jira--jql-project-list (projects)
  "Format PROJECTS for a JQL `project IN (...)' expression.

Only uppercase Jira project symbols are accepted."
  (unless (and projects (seq-every-p #'my/jira--valid-project-p projects))
    (user-error
     "Jira projects must be a non-empty list of uppercase project symbols"))
  (string-join (mapcar #'symbol-name projects) ", "))

(defun my/jira--jql-string (value)
  "Return VALUE as a safely quoted JQL string."
  (unless (and (stringp value)
               (not (string-empty-p value))
               (not (string-match-p (rx (or control "\n" "\r")) value)))
    (user-error "Jira status names must be non-empty strings without controls"))
  (json-encode-string value))

(defun my/jira--seed-filter-jql (projects)
  "Return project, status, and age seed filters for PROJECTS."
  (unless (and (integerp my/jira-seed-max-age-days)
               (> my/jira-seed-max-age-days 0))
    (user-error "`my/jira-seed-max-age-days' must be a positive integer"))
  (let ((clauses
         (list
          (format "project IN (%s)" (my/jira--jql-project-list projects))
          (when my/jira-excluded-statuses
            (format "status NOT IN (%s)"
                    (string-join
                     (mapcar #'my/jira--jql-string my/jira-excluded-statuses)
                     ", ")))
          (format "created >= -%dd" my/jira-seed-max-age-days))))
    (string-join (delq nil clauses) " AND ")))

(defun my/jira--assigned-jql ()
  "Return JQL selecting configured projects assigned to the current user."
  (format "assignee = currentUser() AND %s"
          (my/jira--seed-filter-jql my/jira-assigned-projects)))

(defun my/jira--watched-jql ()
  "Return JQL selecting configured projects watched by the current user."
  (format "watcher = currentUser() AND %s"
          (my/jira--seed-filter-jql my/jira-watched-projects)))

(defun my/jira--seed-jql ()
  "Return the complete configured seed JQL."
  (format "(%s) OR (%s)" (my/jira--assigned-jql) (my/jira--watched-jql)))

(defun my/jira--mark-seeds (issues relationship)
  "Return copies of ISSUES marked with seed RELATIONSHIP."
  (mapcar (lambda (issue)
            (cons (cons 'my/jira-relationship relationship) issue))
          issues))

(defun my/jira--issue-relationship (issue)
  "Return ISSUE's seed relationship, either `assigned', `watching', or nil."
  (alist-get 'my/jira-relationship issue))

(defun my/jira--issue-link-keys (issue)
  "Return keys of issues explicitly linked to ISSUE."
  (let* ((fields (alist-get 'fields issue))
         (links (alist-get 'issuelinks fields)))
    (delete-dups
     (delq nil
           (mapcar
            (lambda (link)
              (my/jira--issue-key
               (or (alist-get 'inwardIssue link)
                   (alist-get 'outwardIssue link))))
            links)))))

(defun my/jira--field-issue-key (value)
  "Extract a Jira issue key from custom field VALUE."
  (cond ((and (stringp value) (my/jira--valid-key-p value)) value)
        ((listp value)
         (let ((key (alist-get 'key value)))
           (and (my/jira--valid-key-p key) key)))))

(defun my/jira--issue-type (issue)
  "Return ISSUE's issue type name."
  (alist-get 'name (alist-get 'issuetype (alist-get 'fields issue))))

(defun my/jira--epic-p (issue)
  "Return non-nil when ISSUE is an Epic."
  (string-equal (downcase (or (my/jira--issue-type issue) "")) "epic"))

(defun my/jira--jql-key-list (keys)
  "Format KEYS for a JQL `key in (...)' expression."
  (unless (seq-every-p #'my/jira--valid-key-p keys)
    (error "Refusing to interpolate an invalid Jira key into JQL"))
  (concat "key in (" (string-join keys ", ") ")"))

(defun my/jira--normalize-explicit-keys (keys)
  "Validate and deduplicate explicit Jira KEYS, preserving order."
  (unless (and keys (proper-list-p keys))
    (user-error "Jira keys must be a non-empty proper list"))
  (unless (seq-every-p #'my/jira--valid-key-p keys)
    (user-error "Every Jira key must have an uppercase PROJECT-NUMBER form"))
  (delete-dups (copy-sequence keys)))

(defun my/jira--explicit-fetch-jobs (keys)
  "Return batched, unfiltered search jobs for explicit Jira KEYS."
  (mapcar
   (lambda (chunk)
     (list :label "explicit issues" :jql (my/jira--jql-key-list chunk)))
   (my/jira--chunks keys my/jira-key-batch-size)))

(defun my/jira--custom-field-number (field)
  "Return the numeric suffix from a Jira custom FIELD ID."
  (when (and field
             (string-match (rx string-start "customfield_" (group (+ digit))
                               string-end)
                           field))
    (match-string 1 field)))

(defun my/jira--epic-children-jql (epic-keys)
  "Return JQL selecting children of EPIC-KEYS."
  (let ((number (my/jira--custom-field-number my/jira-epic-link-field)))
    (unless number
      (user-error "`my/jira-epic-link-field' is not configured"))
    (concat "cf[" number "] in (" (string-join epic-keys ", ") ")")))

(defun my/jira--chunks (items size)
  "Split ITEMS into lists containing at most SIZE elements."
  (unless (and (integerp size) (> size 0))
    (user-error "Jira batch size must be a positive integer"))
  (let (chunks)
    (while items
      (let ((chunk nil))
        (dotimes (_ size)
          (when items
            (push (pop items) chunk)))
        (push (nreverse chunk) chunks)))
    (nreverse chunks)))

(defun my/jira--deduplicate-issues (issues)
  "Return ISSUES once each, preserving their first occurrence."
  (let ((seen (make-hash-table :test #'equal))
        result)
    (dolist (issue issues (nreverse result))
      (let ((key (my/jira--issue-key issue)))
        (unless (gethash key seen)
          (puthash key t seen)
          (push issue result))))))

(defun my/jira--run-search-jobs-async
    (operation jobs issues completed total on-success on-error)
  "Run asynchronous search JOBS sequentially for OPERATION.

Accumulate results after ISSUES. COMPLETED and TOTAL drive progress reporting.
ON-SUCCESS receives the complete issue list. ON-ERROR receives an error
string."
  (if (or (not (my/jira--operation-live-p operation)) (null jobs))
      (when (my/jira--operation-live-p operation)
        (funcall on-success issues))
    (let* ((job (car jobs))
           (jql (plist-get job :jql))
           (label (format "%s batch %d/%d"
                          (plist-get job :label) (1+ completed) total)))
      (my/jira--search-all-async
       operation jql label
       (lambda (job-issues)
         (my/jira--run-search-jobs-async
          operation (cdr jobs) (nconc issues job-issues)
          (1+ completed) total on-success on-error))
       on-error))))

(defun my/jira--fetch-one-hop-relations-async
    (operation seeds on-success on-error)
  "Fetch one-hop context for SEEDS and pass the complete graph to ON-SUCCESS."
  (let* ((seed-keys (mapcar #'my/jira--issue-key seeds))
         (linked-keys (delete-dups (mapcan #'my/jira--issue-link-keys seeds)))
         (parent-keys (delq nil (mapcar #'my/jira--issue-parent-key seeds)))
         (neighbor-keys (delete-dups (append linked-keys parent-keys)))
         (missing-keys (seq-remove (lambda (key) (member key seed-keys))
                                   neighbor-keys))
         (epic-keys (mapcar #'my/jira--issue-key
                            (seq-filter #'my/jira--epic-p seeds)))
         (neighbor-jobs
          (mapcar (lambda (keys)
                    (list :label "linked/parent issues"
                          :jql (my/jira--jql-key-list keys)))
                  (my/jira--chunks missing-keys my/jira-key-batch-size)))
         (child-jobs
          (mapcar (lambda (keys)
                    (list :label "Epic children"
                          :jql (my/jira--epic-children-jql keys)))
                  (my/jira--chunks epic-keys my/jira-key-batch-size)))
         (jobs (append neighbor-jobs child-jobs)))
    (setf (my/jira-operation-phase operation) 'fetching-relations)
    (if jobs
        (my/jira--run-search-jobs-async
         operation jobs seeds 0 (length jobs)
         (lambda (issues)
           (funcall on-success (my/jira--deduplicate-issues issues)))
         on-error)
      (funcall on-success seeds))))

(defun my/jira-fetch-one-hop-graph-async
    (operation on-success on-error)
  "Asynchronously fetch the one-hop Jira graph for OPERATION.

Assigned and watched seeds are fetched separately so their dashboard
relationship is exact.  Assigned classification takes precedence when an
issue matches both searches.  Context includes explicit links, seed parents,
and all children of seed Epics.  ON-SUCCESS receives the deduplicated issue
list; ON-ERROR receives an error string."
  (setf (my/jira-operation-phase operation) 'fetching-assigned-seeds)
  (my/jira--search-all-async
   operation (my/jira--assigned-jql) "assigned seed issues"
   (lambda (assigned)
     (when (my/jira--operation-live-p operation)
       (setf (my/jira-operation-phase operation) 'fetching-watched-seeds)
       (my/jira--search-all-async
        operation (my/jira--watched-jql) "watched seed issues"
        (lambda (watched)
          (when (my/jira--operation-live-p operation)
            (let ((seeds
                   (my/jira--deduplicate-issues
                    (append (my/jira--mark-seeds assigned 'assigned)
                            (my/jira--mark-seeds watched 'watching)))))
              (my/jira--fetch-one-hop-relations-async
               operation seeds on-success on-error))))
        on-error)))
   on-error))

(defun my/jira--single-line (value)
  "Return VALUE as trimmed single-line text."
  (string-trim
   (replace-regexp-in-string "[\n\r]+" " " (or value ""))))

(defun my/jira--structured-description-text (document)
  "Extract readable text from a structured Jira description DOCUMENT."
  (cond
   ((stringp document) document)
   ((not (listp document)) "")
   ((stringp (alist-get 'text document))
    (alist-get 'text document))
   ((equal (alist-get 'type document) "hardBreak") "\n")
   ((alist-get 'content document)
    (let* ((type (alist-get 'type document))
           (separator (if (member type '("bulletList" "orderedList")) "\n" ""))
           (text
            (mapconcat #'my/jira--structured-description-text
                       (alist-get 'content document) separator)))
      (if (member type '("paragraph" "heading" "listItem" "blockquote"))
          (concat text "\n")
        text)))
   (t "")))

(defun my/jira--description-text (value)
  "Return Jira description VALUE as normalized text."
  (string-trim-right
   (replace-regexp-in-string
    "\r\n?" "\n"
    (if (stringp value)
        value
      (my/jira--structured-description-text value)))))

(defun my/jira--render-description (value)
  "Render Jira description VALUE safely beneath an Org subheading."
  (let ((text (my/jira--description-text value)))
    (if (string-empty-p text)
        "  _No description._\n"
      (concat
       (mapconcat (lambda (line)
                    (if (string-empty-p line) "" (concat "  " line)))
                  (split-string text "\n" nil)
                  "\n")
       "\n"))))

(defun my/jira--node-id (key)
  "Return the stable Org ID for Jira KEY."
  (concat "jira-" key))

(defun my/jira--browse-url (key)
  "Return the browser URL for Jira KEY."
  (my/jira--url (concat "/browse/" key)))

(defun my/jira--node-file (key)
  "Return the note filename for Jira KEY."
  (unless (my/jira--valid-key-p key)
    (error "Invalid Jira key: %S" key))
  (expand-file-name (concat key ".org") my/jira-node-directory))

(defun my/jira--existing-notes (file)
  "Return the user-owned Notes subtree from FILE, if present."
  (when (file-readable-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (when (re-search-forward (rx line-start "* Notes" line-end) nil t)
        (buffer-substring-no-properties (match-beginning 0) (point-max))))))

(defun my/jira--issue-parent-key (issue)
  "Return ISSUE's parent or configured epic key, if present."
  (let* ((fields (alist-get 'fields issue))
         (parent (alist-get 'parent fields))
         (epic-key
          (and my/jira-epic-link-field
               (alist-get (intern my/jira-epic-link-field) fields)))
         (portfolio-parent
          (and my/jira-parent-link-field
               (alist-get (intern my/jira-parent-link-field) fields))))
    (or (my/jira--issue-key parent)
        (my/jira--field-issue-key epic-key)
        (my/jira--field-issue-key portfolio-parent))))

(defun my/jira--render-node (issue &optional notes)
  "Render ISSUE as a note while retaining NOTES."
  (let* ((key (my/jira--issue-key issue))
         (fields (alist-get 'fields issue))
         (summary (my/jira--single-line (alist-get 'summary fields)))
         (description (alist-get 'description fields))
         (status (my/jira--single-line
                  (alist-get 'name (alist-get 'status fields))))
         (issue-type (my/jira--single-line
                      (alist-get 'name (alist-get 'issuetype fields))))
         (assignee (my/jira--single-line
                    (alist-get 'displayName (alist-get 'assignee fields))))
         (updated (my/jira--single-line (alist-get 'updated fields)))
         (project (or (alist-get 'key (alist-get 'project fields))
                      (car (split-string key "-"))))
         (parent-key (my/jira--issue-parent-key issue))
         (related-keys (my/jira--issue-link-keys issue))
         (jira-url (my/jira--browse-url key)))
    (concat
     "#    -*- mode: org -*-\n"
     ":PROPERTIES:\n"
     ":ID:       " (my/jira--node-id key) "\n"
     ":ROAM_REFS: " jira-url "\n"
     ;; Duplicated from the `* Jira' drawer so vulpea indexes them as
     ;; file-level note properties (used by `my/magit-jira-branch').
     ":JIRA_KEY: " key "\n"
     ":JIRA_PROJECT: " project "\n"
     ":JIRA_TYPE: " issue-type "\n"
     ":JIRA_STATUS: " status "\n"
     ":JIRA_ASSIGNEE: " assignee "\n"
     (if parent-key (concat ":JIRA_PARENT: " parent-key "\n") "")
     ":END:\n"
     "#+title: " key " — " summary "\n"
     "#+filetags: :jira:" (downcase project) ":\n\n"
     "* Jira\n"
     ":PROPERTIES:\n"
     ":JIRA_KEY: " key "\n"
     ":JIRA_PROJECT: " project "\n"
     ":JIRA_TYPE: " issue-type "\n"
     ":JIRA_STATUS: " status "\n"
     ":JIRA_ASSIGNEE: " assignee "\n"
     ":JIRA_UPDATED: " updated "\n"
     (if parent-key (concat ":JIRA_PARENT: " parent-key "\n") "")
     ":END:\n"
     "- Jira: [[" jira-url "][" key "]]\n"
     (if parent-key
         (concat "- Parent: [[id:" (my/jira--node-id parent-key)
                 "][" parent-key "]]\n")
       "")
     (if related-keys
         (concat "- Related:\n"
                 (mapconcat
                  (lambda (related-key)
                    (concat "  - [[id:" (my/jira--node-id related-key)
                            "][" related-key "]]"))
                  related-keys "\n")
                 "\n")
       "")
     "\n** Description\n"
     (my/jira--render-description description)
     "\n"
     (or notes "* Notes\n"))))

(defun my/jira--write-node (issue)
  "Write ISSUE to its note, preserving its Notes subtree."
  (let* ((key (my/jira--issue-key issue))
         (file (my/jira--node-file key))
         (notes (my/jira--existing-notes file))
         (content (my/jira--render-node issue notes))
         temporary-file)
    (make-directory my/jira-node-directory t)
    (setq temporary-file
          (make-temp-file (expand-file-name ".jira-node-"
                                           my/jira-node-directory)))
    (unwind-protect
        (progn
          (with-temp-file temporary-file
            (insert content))
          (rename-file temporary-file file t)
          (setq temporary-file nil))
      (when (and temporary-file (file-exists-p temporary-file))
        (delete-file temporary-file)))
    file))

(defun my/jira--node-file-status (file)
  "Return the generated Jira status property from node FILE, or nil.

Only the property drawer below the generated `* Jira' heading is inspected;
status-like text in the user-owned Notes subtree is ignored."
  (my/jira--node-file-property file "JIRA_STATUS"))

(defun my/jira--node-file-property (file property)
  "Return generated PROPERTY from node FILE's `* Jira' drawer, or nil.

The drawer's `JIRA_KEY' must match FILE's base name. Text in the user-owned
Notes subtree is ignored."
  (when (file-readable-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (let ((case-fold-search nil))
        (when (re-search-forward (rx line-start "* Jira" line-end) nil t)
          (let ((section-start (point))
                (expected-key (file-name-base file))
                (section-end
                 (or (save-excursion
                       (when (re-search-forward (rx line-start "* Notes"
                                                    line-end)
                                                nil t)
                         (match-beginning 0)))
                     (point-max)))
                key status)
            (when (re-search-forward
                   (rx line-start ":JIRA_KEY:" (+ blank)
                       (group (+ (not blank))) (* blank) line-end)
                   section-end t)
              (setq key (match-string-no-properties 1)))
            (goto-char section-start)
            (when (re-search-forward
                   (rx line-start ":" (literal property) ":" (+ blank)
                       (group (* nonl)) line-end)
                   section-end t)
              (setq status (string-trim (match-string-no-properties 1))))
            (and (equal key expected-key) status)))))))

(defun my/jira--trash-node-files ()
  "Return generated Jira node files whose exact status is Trash."
  (when (file-directory-p my/jira-node-directory)
    (seq-filter
     (lambda (file)
       (and (file-regular-p file)
            (my/jira--valid-key-p (file-name-base file))
            (string-equal (my/jira--node-file-status file) "Trash")))
     (directory-files my/jira-node-directory t
                      (rx string-start upper
                          (+ (or upper digit "_")) "-" (+ digit)
                          ".org" string-end)))))

(defun my/jira--modified-file-buffer-p (file)
  "Return non-nil when FILE is visited by a modified buffer."
  (when-let ((buffer (find-buffer-visiting file)))
    (buffer-modified-p buffer)))

;;;###autoload
(defun my/jira-cleanup-trash-nodes (&optional skip-confirmation)
  "Move generated Jira nodes with exact status Trash to the system Trash.

Only files directly beneath `my/jira-node-directory' with valid Jira-key
filenames, a matching generated `JIRA_KEY', and a generated `JIRA_STATUS'
property equal to `Trash' are eligible.
Files visited by modified buffers are skipped to protect unsaved Notes.

Interactively, ask before moving any files. When SKIP-CONFIRMATION is non-nil,
perform cleanup without prompting; this is used by opt-in post-refresh cleanup.
Return the list of files successfully moved to the system Trash."
  (interactive)
  (let* ((candidates (my/jira--trash-node-files))
         (approved
          (or skip-confirmation
              (null candidates)
              (yes-or-no-p
               (format "Move %d Jira Trash node%s to the system Trash? "
                       (length candidates)
                       (if (= (length candidates) 1) "" "s")))))
         removed
         skipped)
    (unless approved
      (user-error "Jira Trash-node cleanup canceled"))
    (dolist (file candidates)
      (if (my/jira--modified-file-buffer-p file)
          (push file skipped)
        (condition-case err
            (progn
              (delete-file file t)
              (push file removed))
          (error
           (message "Jira cleanup could not trash %s: %s"
                    (file-name-nondirectory file)
                    (error-message-string err))))))
    (setq removed (nreverse removed)
          skipped (nreverse skipped))
    (when (and removed (fboundp 'vulpea-db-sync-full-scan))
      (condition-case err
          ;; A smart scan only drops deleted files and re-reads changed ones.
          (vulpea-db-sync-full-scan)
        (error
         (message "Jira cleanup: vulpea sync failed: %s"
                  (error-message-string err)))))
    (if candidates
        (message "Jira cleanup: moved %d node%s to Trash%s"
                 (length removed) (if (= (length removed) 1) "" "s")
                 (if skipped
                     (format "; skipped %d modified buffer%s"
                             (length skipped)
                             (if (= (length skipped) 1) "" "s"))
                   ""))
      (message "Jira cleanup: no Trash nodes found"))
    removed))

(defun my/jira--dashboard-archive-file ()
  "Return the default archive filename for the Jira dashboard."
  (concat my/jira-dashboard-file "_archive"))

(defun my/jira--archived-keys ()
  "Return Jira keys recorded in the dashboard archive file."
  (let ((file (my/jira--dashboard-archive-file))
        keys)
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (re-search-forward
                (rx line-start ":JIRA_KEY:" (+ blank)
                    (group upper (+ (or upper digit "_")) "-" (+ digit))
                    (* blank) line-end)
                nil t)
          (push (match-string-no-properties 1) keys))))
    (delete-dups keys)))

(defun my/jira--issue-project (issue)
  "Return ISSUE's project key."
  (let ((key (my/jira--issue-key issue)))
    (or (alist-get 'key (alist-get 'project (alist-get 'fields issue)))
        (car (split-string key "-")))))

(defun my/jira--issue-summary (issue)
  "Return ISSUE's summary as one line."
  (my/jira--single-line (alist-get 'summary (alist-get 'fields issue))))

(defun my/jira--issue-status (issue)
  "Return ISSUE's status name."
  (my/jira--single-line
   (alist-get 'name (alist-get 'status (alist-get 'fields issue)))))

(defun my/jira--issue-assignee (issue)
  "Return ISSUE's assignee display name."
  (my/jira--single-line
   (alist-get 'displayName (alist-get 'assignee (alist-get 'fields issue)))))

(defun my/jira--insert-dashboard-issue (issue level children-table)
  "Insert ISSUE at Org LEVEL, recursively using CHILDREN-TABLE."
  (let* ((key (my/jira--issue-key issue))
         (summary (my/jira--issue-summary issue))
         (status (my/jira--issue-status issue))
         (assignee (my/jira--issue-assignee issue))
         (related (my/jira--issue-link-keys issue)))
    (insert (make-string level ?*) " " key " — "
            "[[id:" (my/jira--node-id key) "][" summary "]]\n")
    (insert ":PROPERTIES:\n:JIRA_KEY: " key "\n:END:\n")
    (insert "- Type: " (or (my/jira--issue-type issue) "")
            "; Status: " status)
    (unless (string-empty-p assignee)
      (insert "; Assignee: " assignee))
    (insert "\n")
    (when related
      (insert "- Related: ")
      (insert
       (mapconcat
        (lambda (related-key)
          (format "%s ([[id:%s][node]])"
                  related-key (my/jira--node-id related-key)))
        related ", "))
      (insert "\n"))
    (dolist (child (sort (copy-sequence
                          (gethash key children-table))
                         (lambda (a b)
                           (string-lessp (my/jira--issue-key a)
                                         (my/jira--issue-key b)))))
      (my/jira--insert-dashboard-issue child (1+ level) children-table))))

(defun my/jira--context-anchor (context seeds)
  "Return the preferred seed that directly relates to CONTEXT.

SEEDS must have assigned seeds before watched seeds so assigned context wins
when a context issue is related to seeds in both dashboard sections."
  (let ((context-key (my/jira--issue-key context))
        (context-parent (my/jira--issue-parent-key context)))
    (seq-find
     (lambda (seed)
       (let ((seed-key (my/jira--issue-key seed)))
         (or (member context-key (my/jira--issue-link-keys seed))
             (equal context-key (my/jira--issue-parent-key seed))
             (and (my/jira--epic-p seed)
                  (equal context-parent seed-key)))))
     seeds)))

(defun my/jira--render-dashboard (issues)
  "Render ISSUES beneath Assigned and Watching dashboard sections."
  (let ((issue-table (make-hash-table :test #'equal))
        (children-table (make-hash-table :test #'equal))
        (root-table (make-hash-table :test #'equal))
        (archived (my/jira--archived-keys)))
    (dolist (issue issues)
      (unless (member (my/jira--issue-key issue) archived)
        (puthash (my/jira--issue-key issue) issue issue-table)))
    (let* ((seeds
            (sort (seq-filter #'my/jira--issue-relationship
                              (hash-table-values issue-table))
                  (lambda (a b)
                    (let ((a-relation (my/jira--issue-relationship a))
                          (b-relation (my/jira--issue-relationship b)))
                      (if (eq a-relation b-relation)
                          (string-lessp (my/jira--issue-key a)
                                        (my/jira--issue-key b))
                        (eq a-relation 'assigned))))))
           (contexts
            (seq-remove #'my/jira--issue-relationship
                        (hash-table-values issue-table))))
      ;; Preserve Epic-to-story nesting only within the same user relationship.
      (dolist (seed seeds)
        (let* ((parent-key (my/jira--issue-parent-key seed))
               (parent (and parent-key (gethash parent-key issue-table)))
               (same-kind-parent
                (and parent (my/jira--epic-p parent)
                     (eq (my/jira--issue-relationship parent)
                         (my/jira--issue-relationship seed)))))
          (if same-kind-parent
              (puthash parent-key
                       (cons seed (gethash parent-key children-table))
                       children-table)
            (let ((bucket (cons (my/jira--issue-relationship seed)
                                (my/jira--issue-project seed))))
              (puthash bucket (cons seed (gethash bucket root-table))
                       root-table)))))
      ;; Context is displayed under one directly related seed, never as a
      ;; misleading third top-level relationship category.
      (dolist (context contexts)
        (when-let ((anchor (my/jira--context-anchor context seeds)))
          (let ((anchor-key (my/jira--issue-key anchor)))
            (puthash anchor-key
                     (cons context (gethash anchor-key children-table))
                     children-table)))))
    (with-temp-buffer
      (insert "#    -*- mode: org -*-\n"
              "#+title: Jira Dashboard\n"
              "#+startup: overview\n\n"
              "This file is generated by =my/jira-refresh=. "
              "Archive issue subtrees normally; archived keys are not regenerated.\n\n")
      (dolist (section '((assigned . "Assigned to me")
                         (watching . "Watching")))
        (insert "* " (cdr section) "\n")
        (let ((projects
               (sort
                (delq nil
                      (mapcar (lambda (bucket)
                                (and (eq (car bucket) (car section))
                                     (cdr bucket)))
                              (hash-table-keys root-table)))
                #'string-lessp)))
          (dolist (project projects)
            (let ((roots (gethash (cons (car section) project) root-table)))
              (insert "** " project "\n")
              (insert (format "  %d top-level issue%s\n"
                              (length roots)
                              (if (= (length roots) 1) "" "s")))
              (dolist (issue (sort (copy-sequence roots)
                                   (lambda (a b)
                                     (string-lessp (my/jira--issue-key a)
                                                   (my/jira--issue-key b)))))
                (my/jira--insert-dashboard-issue
                 issue 3 children-table))))))
      (buffer-string))))

(defun my/jira--write-dashboard (issues)
  "Atomically write the Jira dashboard for ISSUES."
  (let* ((directory (file-name-directory my/jira-dashboard-file))
         (content (my/jira--render-dashboard issues))
         temporary-file)
    (make-directory directory t)
    (setq temporary-file (make-temp-file
                          (expand-file-name ".jira-dashboard-" directory)))
    (unwind-protect
        (progn
          (with-temp-file temporary-file
            (insert content))
          (rename-file temporary-file my/jira-dashboard-file t)
          (setq temporary-file nil))
      (when (and temporary-file (file-exists-p temporary-file))
        (delete-file temporary-file)))
    my/jira-dashboard-file))

;;;###autoload
(defun my/jira--start-operation (kind)
  "Start and return a Jira operation of KIND."
  (when my/jira--active-operation
    (user-error "A Jira %s is already running; use `my/jira-cancel' first"
                (my/jira-operation-kind my/jira--active-operation)))
  (let ((operation
         (my/jira--make-operation
          :id (format-time-string "%Y%m%dT%H%M%S.%3N")
          :kind kind
          :phase 'starting
          :started-at (float-time))))
    (setq my/jira--active-operation operation)
    operation))

(defun my/jira--call-fetch-callback (callback argument label)
  "Call CALLBACK with ARGUMENT, reporting callback errors using LABEL."
  (when callback
    (condition-case err
        (funcall callback argument)
      (error
       (message "Jira explicit-fetch %s callback failed: %s"
                label (error-message-string err))))))

;;;###autoload
(defun my/jira-fetch-issues (keys &optional on-success on-error)
  "Asynchronously fetch the Jira issues identified by KEYS.

KEYS must be a non-empty list of uppercase Jira issue-key strings. Duplicate
keys are fetched once, and large lists are split according to
`my/jira-key-batch-size'. Explicit fetches use only `key IN (...)' JQL, so they
bypass the seed project, status, and age filters and do not expand one-hop
relationships.

Return a `my/jira-operation' handle immediately. After successful completion,
its `my/jira-operation-issues' slot contains the same issue alists used by the
refresh pipeline. With no ON-SUCCESS callback, write and index those issues as
notes in non-blocking batches. When ON-SUCCESS is non-nil, perform no
writes and call it with the issue alists instead. When ON-ERROR is non-nil, call
it with a sanitized error string. Only one Jira operation may run at a time."
  (let* ((normalized-keys (my/jira--normalize-explicit-keys keys))
         (jobs (my/jira--explicit-fetch-jobs normalized-keys))
         (operation (my/jira--start-operation 'explicit-fetch)))
    (setf (my/jira-operation-phase operation) 'fetching-explicit-issues)
    (message "Jira explicit fetch: requesting %d issue%s asynchronously..."
             (length normalized-keys)
             (if (= (length normalized-keys) 1) "" "s"))
    (condition-case err
        (my/jira--run-search-jobs-async
         operation jobs nil 0 (length jobs)
         (lambda (issues)
           (when (my/jira--operation-live-p operation)
             (let ((result (my/jira--deduplicate-issues issues)))
               (setf (my/jira-operation-issues operation) result)
               (if on-success
                   (progn
                     (setf (my/jira-operation-phase operation) 'completed)
                     (my/jira--finish-operation
                      operation
                      (format "Fetched %d/%d explicit Jira issues"
                              (length result) (length normalized-keys)))
                     (my/jira--call-fetch-callback
                      on-success result "success"))
                 (setf (my/jira-operation-pending-issues operation)
                       (copy-sequence result)
                       (my/jira-operation-phase operation) 'writing-nodes)
                 (message "Jira explicit fetch: writing %d node%s..."
                          (length result)
                          (if (= (length result) 1) "" "s"))
                 (my/jira--schedule-write-batch operation)))))
         (lambda (error-text)
           (my/jira--fail-operation operation error-text)
           (my/jira--call-fetch-callback on-error error-text "error")))
      (quit
       (my/jira-cancel))
      (error
       (let ((error-text (error-message-string err)))
         (my/jira--fail-operation operation error-text)
         (my/jira--call-fetch-callback on-error error-text "error"))))
    operation))

(defun my/jira--index-file (file)
  "Queue FILE for vulpea indexing when configured.
With `vulpea-db-autosync-mode' on, its watchers would see the write anyway;
queueing here just makes the update immediate."
  (when (and my/jira-index-written-nodes
             (fboundp 'vulpea-db-sync-update-file))
    (condition-case err
        (vulpea-db-sync-update-file file)
      (error
       (message "Jira refresh: vulpea could not index %s: %s"
                (file-name-nondirectory file) (error-message-string err))))))

(defun my/jira--schedule-write-batch (operation)
  "Schedule the next non-blocking file-write batch for OPERATION."
  (when (my/jira--operation-live-p operation)
    (setf (my/jira-operation-work-timer operation)
          (run-at-time my/jira-write-batch-delay nil
                       #'my/jira--write-next-batch operation))))

(defun my/jira--write-next-batch (operation)
  "Write one batch of generated nodes for OPERATION, then yield."
  (when (my/jira--operation-live-p operation)
    (setf (my/jira-operation-work-timer operation) nil
          (my/jira-operation-phase operation) 'writing-nodes)
    (condition-case err
        (progn
          (dotimes (_ my/jira-write-batch-size)
            (when (my/jira-operation-pending-issues operation)
              (let* ((issue (pop (my/jira-operation-pending-issues operation)))
                     (file (my/jira--write-node issue)))
                (push file (my/jira-operation-written-files operation))
                (my/jira--index-file file))))
          (let ((written (length (my/jira-operation-written-files operation)))
                (total (length (my/jira-operation-issues operation))))
            (message "Jira %s: wrote %d/%d nodes"
                     (if (eq (my/jira-operation-kind operation)
                             'explicit-fetch)
                         "explicit fetch"
                       "refresh")
                     written total))
          (if (my/jira-operation-pending-issues operation)
              (my/jira--schedule-write-batch operation)
            (if (eq (my/jira-operation-kind operation) 'explicit-fetch)
                (let ((count
                       (length (my/jira-operation-written-files operation))))
                  (setf (my/jira-operation-phase operation) 'completed)
                  (my/jira--finish-operation
                   operation
                   (format "Fetched and imported %d explicit Jira node%s"
                           count (if (= count 1) "" "s"))))
              (setf (my/jira-operation-phase operation) 'writing-dashboard)
              (let ((dashboard
                     (my/jira--write-dashboard
                      (my/jira-operation-issues operation))))
                (my/jira--index-file dashboard))
              (let* ((count
                      (length (my/jira-operation-written-files operation)))
                     (removed
                      (when my/jira-cleanup-trash-nodes-after-refresh
                        (my/jira-cleanup-trash-nodes t)))
                     (elapsed (- (float-time)
                                 (my/jira-operation-started-at operation))))
                (my/jira--finish-operation
                 operation
                 (format "Refreshed %d Jira nodes and dashboard%s in %.1fs"
                         count
                         (if removed
                             (format "; trashed %d stale Trash node%s"
                                     (length removed)
                                     (if (= (length removed) 1) "" "s"))
                           "")
                         elapsed))))))
      (quit
       (my/jira-cancel))
      (error
       (my/jira--fail-operation operation (error-message-string err))))))

;;;###autoload
(defun my/jira-refresh ()
  "Asynchronously refresh Jira notes and the dashboard.

The command returns immediately while paginated GET requests run in the
background. No files are changed unless every required request succeeds.
Node writes are split into batches so Emacs can process input between them.
Each node's `* Notes' subtree survives refreshes."
  (interactive)
  (let ((operation (my/jira--start-operation 'refresh)))
    (message "Jira refresh: fetching seed issues asynchronously...")
    (condition-case err
        (my/jira-fetch-one-hop-graph-async
         operation
         (lambda (issues)
           (when (my/jira--operation-live-p operation)
             (if (and (> (length issues) my/jira-confirm-write-count)
                      (not (yes-or-no-p
                            (format "Refresh %d Jira nodes? "
                                    (length issues)))))
                 (my/jira-cancel)
               (setf (my/jira-operation-issues operation) issues
                     (my/jira-operation-pending-issues operation)
                     (copy-sequence issues)
                     (my/jira-operation-phase operation) 'writing-nodes)
               (message "Jira refresh: all requests succeeded; writing nodes...")
               (my/jira--schedule-write-batch operation))))
         (lambda (error-text)
           (my/jira--fail-operation operation error-text)))
      (quit
       (my/jira-cancel))
      (error
       (my/jira--fail-operation operation (error-message-string err))))
    operation))

(defalias 'my/jira-refresh-nodes #'my/jira-refresh)

;;;###autoload
(defun my/jira-cancel ()
  "Cancel the active Jira request or refresh."
  (interactive)
  (if-let ((operation my/jira--active-operation))
      (progn
        (setf (my/jira-operation-canceled operation) t)
        (when-let ((buffer (my/jira-operation-request-buffer operation)))
          (when (buffer-live-p buffer)
            (kill-buffer buffer)))
        (my/jira--clear-request operation)
        (my/jira--cancel-timer (my/jira-operation-work-timer operation))
        (setf (my/jira-operation-work-timer operation) nil)
        (setq my/jira--active-operation nil)
        (message "Canceled Jira %s during %s"
                 (my/jira-operation-kind operation)
                 (my/jira-operation-phase operation)))
    (message "No Jira operation is running")))

;;;###autoload
(defun my/jira-status ()
  "Describe the active Jira operation."
  (interactive)
  (if-let ((operation my/jira--active-operation))
      (message "Jira %s is running (%s, %.1fs elapsed)"
               (my/jira-operation-kind operation)
               (my/jira-operation-phase operation)
               (- (float-time) (my/jira-operation-started-at operation)))
    (message "No Jira operation is running")))

(defconst my/jira--key-regexp
  (rx word-start upper (+ (or upper digit "_")) "-" (+ digit) word-end))

(defun my/jira--key-bounds-at-point ()
  "Return bounds of a Jira issue key at point, or nil."
  (let ((origin (point))
        (limit (line-end-position)))
    (save-excursion
      (goto-char (line-beginning-position))
      (catch 'bounds
        (while (re-search-forward my/jira--key-regexp limit t)
          (when (and (<= (match-beginning 0) origin)
                     (<= origin (match-end 0)))
            (throw 'bounds (cons (match-beginning 0) (match-end 0)))))))))

(defun my/jira-browse-key-at-point ()
  "Open the Jira issue key at point in the configured browser."
  (interactive)
  (if-let ((bounds (my/jira--key-bounds-at-point)))
      (browse-url
       (my/jira--browse-url
        (buffer-substring-no-properties (car bounds) (cdr bounds))))
    (user-error "No Jira issue key at point")))

(defun my/jira--install-hyperbole-button ()
  "Install the Jira issue-key implicit button type in Hyperbole."
  (eval
   '(defib my-jira-issue-key ()
      "Open a Jira issue key at point in the external browser."
      (when-let ((bounds (my/jira--key-bounds-at-point)))
        (let ((key (buffer-substring-no-properties
                    (car bounds) (cdr bounds))))
          (ibut:label-set key (car bounds) (cdr bounds))
          (hact #'browse-url (my/jira--browse-url key)))))))

(with-eval-after-load 'hyperbole
  (my/jira--install-hyperbole-button))

(defun my/jira--field-candidates (fields)
  "Return hierarchy-related Jira FIELDS."
  (seq-filter
   (lambda (field)
     (string-match-p
      (rx (or "epic" "parent" "portfolio" "initiative"))
      (downcase (or (alist-get 'name field) ""))))
   fields))

(defun my/jira--insert-field-report (fields)
  "Insert a diagnostic summary of hierarchy-related FIELDS."
  (insert "Hierarchy-related fields:\n")
  (if-let ((candidates (my/jira--field-candidates fields)))
      (dolist (field candidates)
        (insert (format "  %-24s %s\n"
                        (or (alist-get 'id field) "<no id>")
                        (or (alist-get 'name field) "<unnamed>"))))
    (insert "  None found\n")))

(defun my/jira--insert-link-type-report (response)
  "Insert issue-link types from RESPONSE."
  (insert "\nIssue link types:\n")
  (if-let ((types (alist-get 'issueLinkTypes response)))
      (dolist (type types)
        (insert (format "  %s: %s / %s\n"
                        (or (alist-get 'name type) "<unnamed>")
                        (or (alist-get 'inward type) "<no inward label>")
                        (or (alist-get 'outward type) "<no outward label>"))))
    (insert "  None returned\n")))

;;;###autoload
(defun my/jira--render-diagnostic (responses)
  "Render a sanitized diagnostic report from RESPONSES."
  (let* ((server (alist-get 'server responses))
         (user (alist-get 'user responses))
         (fields (alist-get 'fields responses))
         (link-types (alist-get 'link-types responses))
         (search (alist-get 'search responses))
         (sample (car (alist-get 'issues search)))
         (sample-fields (alist-get 'fields sample))
         (issue-type (alist-get 'name (alist-get 'issuetype sample-fields)))
         (parent (alist-get 'parent sample-fields))
         (links (alist-get 'issuelinks sample-fields)))
    (with-current-buffer (get-buffer-create my/jira--diagnostic-buffer)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "Jira diagnostic\n===============\n\n")
        (insert (format "Base URL:          %s\n" my/jira-base-url))
        (insert (format "Server title:      %s\n"
                        (or (alist-get 'serverTitle server) "<unknown>")))
        (insert (format "Server version:    %s\n"
                        (or (alist-get 'version server) "<unknown>")))
        (insert (format "Authenticated as:  %s\n"
                        (or (alist-get 'displayName user)
                            (alist-get 'name user)
                            "<unknown>")))
        (insert (format "Seed issue count:  %s\n"
                        (or (alist-get 'total search) 0)))
        (when sample
          (insert (format "Sample issue type: %s\n"
                          (or issue-type "<unknown>")))
          (insert (format "Sample has parent: %s\n" (if parent "yes" "no")))
          (insert (format "Sample link count: %d\n" (length links))))
        (insert "\n")
        (my/jira--insert-field-report fields)
        (my/jira--insert-link-type-report link-types)
        (goto-char (point-min))
        (special-mode))
      (display-buffer (current-buffer)))
    my/jira--diagnostic-buffer))

(defun my/jira--run-json-jobs-async
    (operation jobs responses completed on-success on-error)
  "Run diagnostic JSON JOBS asynchronously for OPERATION.

RESPONSES accumulates keyed results. COMPLETED is used for progress.
ON-SUCCESS receives all responses; ON-ERROR receives an error string."
  (if (or (not (my/jira--operation-live-p operation)) (null jobs))
      (when (my/jira--operation-live-p operation)
        (funcall on-success responses))
    (let* ((job (car jobs))
           (key (plist-get job :key))
           (path (plist-get job :path))
           (query (plist-get job :query))
           (total (+ completed (length jobs))))
      (setf (my/jira-operation-phase operation) key)
      (message "Jira diagnostic: request %d/%d" (1+ completed) total)
      (my/jira--get-json-async
       operation path query
       (lambda (response)
         (my/jira--run-json-jobs-async
          operation (cdr jobs) (cons (cons key response) responses)
          (1+ completed) on-success on-error))
       on-error))))

;;;###autoload
(defun my/jira-diagnose ()
  "Asynchronously verify Jira access and report the relevant schema.

The report includes server metadata, the number of seed issues, hierarchy
field identifiers, and issue-link type names. It never displays the PAT,
issue summaries, descriptions, comments, or issue keys."
  (interactive)
  (let* ((operation (my/jira--start-operation 'diagnostic))
         (jobs
          `((:key server :path "/rest/api/2/serverInfo")
            (:key user :path "/rest/api/2/myself")
            (:key fields :path "/rest/api/2/field")
            (:key link-types :path "/rest/api/2/issueLinkType")
            (:key search :path "/rest/api/2/search"
             :query (("jql" ,(my/jira--seed-jql))
                     ("maxResults" "1")
                     ("fields" "issuetype,parent,issuelinks"))))))
    (message "Checking Jira connectivity and schema asynchronously...")
    (condition-case err
        (my/jira--run-json-jobs-async
         operation jobs nil 0
         (lambda (responses)
           (my/jira--render-diagnostic responses)
           (my/jira--finish-operation operation "Jira diagnostic succeeded"))
         (lambda (error-text)
           (my/jira--fail-operation operation error-text)))
      (quit
       (my/jira-cancel))
      (error
       (my/jira--fail-operation operation (error-message-string err))))
    operation))

;;; Program status updates (writes to Jira)

(declare-function vulpea-db-get-by-id "vulpea-db-query")
(declare-function vulpea-db-query-by-tags-some "vulpea-db-query")
(declare-function vulpea-note-properties "vulpea-note")
(declare-function vulpea-note-title "vulpea-note")
(declare-function org-element-context "org-element")
(declare-function org-element-property "org-element")
(declare-function org-element-type "org-element")
(declare-function evil-insert-state "evil-states")
(declare-function evil-define-key* "evil-core")
(defvar evil-mode)
(defvar embark-general-map)
(defvar embark-target-finders)
(defvar embark-keymap-alist)
(defvar embark-vulpea-note-map)

(defcustom my/jira-program-issue-type "Program"
  "Jira issue type name accepted by `my/update-program-status'."
  :type 'string
  :group 'my-jira)

(defcustom my/jira-program-projects '(UPORC)
  "Projects whose Program notes are offered by `my/update-program-status'."
  :type '(repeat symbol)
  :group 'my-jira)

(defcustom my/jira-program-status-field "customfield_22516"
  "Jira custom field ID of a Program's Status Update text."
  :type 'string
  :group 'my-jira)

(defcustom my/jira-program-health-field "customfield_10103"
  "Jira custom field ID of a Program's Health radio buttons."
  :type 'string
  :group 'my-jira)

(defcustom my/jira-program-status-prefill t
  "When non-nil, start the status buffer with the current Status Update."
  :type 'boolean
  :group 'my-jira)

(defconst my/jira--program-status-scissors
  "# ------------------------ >8 ------------------------"
  "Line separating the status text from ignored help text.")

(defconst my/jira--program-health-none "None"
  "Health choice that clears the Health field.")

(defvar-local my/jira--program-status-context nil
  "Plist describing the Program edited in the current status buffer.")

(defun my/jira--strip-html (value)
  "Return VALUE with HTML tags removed and whitespace trimmed."
  (string-trim (replace-regexp-in-string "<[^>]*>" "" (or value ""))))

(defun my/jira--program-health-options (field-meta)
  "Return Health choices from editmeta FIELD-META as (NAME . ID) pairs.

Jira labels are HTML such as <font color=\"green\">Green</font>, so only
their text is shown."
  (mapcar (lambda (option)
            (cons (my/jira--strip-html (alist-get 'value option))
                  (alist-get 'id option)))
          (alist-get 'allowedValues field-meta)))

(defun my/jira--program-health-name (value)
  "Return the readable name of Health field VALUE, or nil when unset."
  (when value
    (let ((name (my/jira--strip-html (alist-get 'value value))))
      (unless (string-empty-p name) name))))

(defun my/jira--program-status-request-body (text health-id)
  "Return the PUT body setting Status Update TEXT and HEALTH-ID.

HEALTH-ID is an option ID string, `:null' to clear Health, or nil to leave
Health unchanged."
  `((fields
     . ((,(intern my/jira-program-status-field) . ,text)
        ,@(cond ((eq health-id :null)
                 `((,(intern my/jira-program-health-field) . :null)))
                (health-id
                 `((,(intern my/jira-program-health-field)
                    . ((id . ,health-id))))))))))

(defun my/jira--program-node-p (key)
  "Return non-nil when KEY has a cached note for a configured Program."
  (and (my/jira--valid-key-p key)
       (memq (intern (car (split-string key "-"))) my/jira-program-projects)
       (equal (my/jira--node-file-property (my/jira--node-file key)
                                           "JIRA_TYPE")
              my/jira-program-issue-type)))

(defun my/jira--org-jira-link-at-point ()
  "Return (KEY BEG . END) for an Org `id:jira-KEY' link at point, or nil."
  (when (derived-mode-p 'org-mode)
    (let ((context (org-element-context)))
      (when (and (eq (org-element-type context) 'link)
                 (equal (org-element-property :type context) "id"))
        (let ((path (org-element-property :path context)))
          (when (and path (string-prefix-p "jira-" path))
            (let ((key (string-remove-prefix "jira-" path)))
              (when (my/jira--valid-key-p key)
                (cons key
                      (cons (org-element-property :begin context)
                            (- (org-element-property :end context)
                               (or (org-element-property :post-blank
                                                         context)
                                   0))))))))))))

(defun my/jira--issue-target-at-point ()
  "Return (KEY BEG . END) for a Jira link or raw key at point, or nil."
  (or (my/jira--org-jira-link-at-point)
      (when-let* ((bounds (my/jira--key-bounds-at-point)))
        (cons (buffer-substring-no-properties (car bounds) (cdr bounds))
              bounds))))

(defun my/jira--program-key-at-point ()
  "Return the Program key at point or of the visited note, or nil."
  (seq-find #'my/jira--program-node-p
            (delq nil
                  (list (car (my/jira--issue-target-at-point))
                        (and buffer-file-name
                             (file-name-base buffer-file-name))))))

(defun my/jira--program-candidates ()
  "Return completion candidates \"KEY  Summary\" for cached Programs."
  (require 'vulpea)
  (let ((projects (mapcar #'symbol-name my/jira-program-projects))
        candidates)
    (dolist (note (vulpea-db-query-by-tags-some '("jira")))
      (let* ((props (vulpea-note-properties note))
             (key (cdr (assoc "JIRA_KEY" props))))
        (when (and key
                   (equal (cdr (assoc "JIRA_TYPE" props))
                          my/jira-program-issue-type)
                   (member (cdr (assoc "JIRA_PROJECT" props)) projects)
                   (not (member (cdr (assoc "JIRA_STATUS" props))
                                my/jira-excluded-statuses)))
          (push (concat key "  "
                        (string-trim-left
                         (string-remove-prefix key (vulpea-note-title note))
                         "[ \t—–:-]+"))
                candidates))))
    (sort candidates #'string-lessp)))

(defun my/jira--normalize-program-key (input)
  "Return the Jira key at the start of INPUT, accepting `jira-KEY' IDs."
  (let ((key (car (split-string (string-trim (or input ""))))))
    (and key (string-remove-prefix "jira-" key))))

(defun my/jira--read-program-key ()
  "Read a cached Program key, defaulting to the Program at point."
  (let* ((default (my/jira--program-key-at-point))
         (candidates (my/jira--program-candidates))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      '(metadata (category . jira-program))
                    (complete-with-action action candidates string pred)))))
    (my/jira--normalize-program-key
     (completing-read "Update Program status: " table nil nil nil nil
                      (and default
                           (or (seq-find (lambda (candidate)
                                           (string-prefix-p
                                            (concat default " ") candidate))
                                         candidates)
                               default))))))

(defvar my/jira-program-status-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'my/jira-program-status-finish)
    (define-key map (kbd "C-c C-k") #'my/jira-program-status-cancel)
    map)
  "Keymap for `my/jira-program-status-mode'.")

(define-derived-mode my/jira-program-status-mode text-mode "Jira-Status"
  "Major mode for writing a Jira Program Status Update.

Text above the scissors line is sent to Jira. \\<my/jira-program-status-mode-map>\\[my/jira-program-status-finish] chooses Health and submits;
\\[my/jira-program-status-cancel] discards the edit.")

(with-eval-after-load 'evil
  (evil-define-key* 'normal my/jira-program-status-mode-map
    "ZZ" #'my/jira-program-status-finish
    "ZQ" #'my/jira-program-status-cancel))

(defun my/jira--program-status-buffer-text ()
  "Return the status text above the scissors line, normalized."
  (save-excursion
    (goto-char (point-min))
    (let ((end (if (re-search-forward
                    (concat "^" (regexp-quote my/jira--program-status-scissors)
                            "$")
                    nil t)
                   (match-beginning 0)
                 (point-max))))
      (string-trim
       (replace-regexp-in-string
        "[ \t]+$" "" (buffer-substring-no-properties (point-min) end))))))

(defun my/jira--program-status-buffer-name (key)
  "Return the status edit buffer name for KEY."
  (format "*Jira Program Status: %s*" key))

(defun my/jira--open-program-status-buffer (context)
  "Display a status edit buffer for Program CONTEXT, a plist."
  (let ((buffer (get-buffer-create
                 (my/jira--program-status-buffer-name
                  (plist-get context :key))))
        (text (if my/jira-program-status-prefill
                  (plist-get context :status-text)
                "")))
    (with-current-buffer buffer
      (my/jira-program-status-mode)
      (setq my/jira--program-status-context context)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (unless (string-empty-p text)
          (insert text "\n"))
        (insert
         "\n"
         (propertize
          (concat
           my/jira--program-status-scissors "\n"
           "# Do not modify or remove the line above.\n"
           "# Everything below it is ignored.\n"
           "#\n"
           "# Program: " (plist-get context :key) " — "
           (plist-get context :summary) "\n"
           "# Health:  " (or (plist-get context :health)
                             my/jira--program-health-none) "\n"
           (if my/jira-program-status-prefill
               ""
             (concat "#\n# Current Status Update:\n"
                     (mapconcat (lambda (line) (concat "#   " line))
                                (split-string (plist-get context :status-text)
                                              "\n")
                                "\n")
                     "\n"))
           "#\n"
           "# C-c C-c or ZZ: choose Health and update Jira\n"
           "# C-c C-k or ZQ: cancel\n")
          'font-lock-face 'font-lock-comment-face))
        (set-buffer-modified-p nil)
        (goto-char (point-min))))
    (pop-to-buffer buffer)
    (when (and (bound-and-true-p evil-mode) (string-empty-p text))
      (evil-insert-state))
    buffer))

(defun my/jira--close-program-status-buffer (buffer)
  "Close the status edit BUFFER and its window."
  (when (buffer-live-p buffer)
    (if-let* ((window (get-buffer-window buffer)))
        (quit-window t window)
      (kill-buffer buffer))))

(defun my/jira--program-status-context (key response)
  "Validate Jira RESPONSE for Program KEY and return an edit context."
  (let* ((fields (alist-get 'fields response))
         (editmeta (alist-get 'fields (alist-get 'editmeta response)))
         (status-field (intern my/jira-program-status-field))
         (health-field (intern my/jira-program-health-field))
         (type (alist-get 'name (alist-get 'issuetype fields))))
    (unless (equal type my/jira-program-issue-type)
      (error "%s is a %s, not a %s" key type my/jira-program-issue-type))
    (unless (and (assq status-field editmeta) (assq health-field editmeta))
      (error "Jira does not allow you to edit Status Update and Health on %s"
             key))
    (list :key key
          :summary (my/jira--single-line (alist-get 'summary fields))
          :status-text (replace-regexp-in-string
                        "\r\n?" "\n"
                        (string-trim (or (alist-get status-field fields) "")))
          :health (my/jira--program-health-name
                   (alist-get health-field fields))
          :health-options (my/jira--program-health-options
                           (alist-get health-field editmeta)))))

;;;###autoload
(defun my/update-program-status (key)
  "Edit the Status Update and Health of the cached Jira Program KEY.

The current values are fetched, then a buffer opens for the new status.
Type \\<my/jira-program-status-mode-map>\\[my/jira-program-status-finish] (or ZZ) to choose Health, defaulting to its
current value, and update Jira. Type \\[my/jira-program-status-cancel] (or ZQ) to cancel.

Interactively, complete over cached Programs in `my/jira-program-projects',
defaulting to the Program at point."
  (interactive (list (my/jira--read-program-key)))
  (let* ((key (my/jira--normalize-program-key key))
         (existing (and key (get-buffer
                             (my/jira--program-status-buffer-name key)))))
    (unless (my/jira--valid-key-p key)
      (user-error "Invalid Jira key: %S" key))
    (unless (my/jira--program-node-p key)
      (user-error "%s is not a cached %s note in %s"
                  key my/jira-program-issue-type
                  (mapconcat #'symbol-name my/jira-program-projects ", ")))
    (if (buffer-live-p existing)
        (pop-to-buffer existing)
      (let ((operation (my/jira--start-operation 'program-status)))
        (setf (my/jira-operation-phase operation) 'fetching-program)
        (message "Fetching %s status..." key)
        (condition-case err
            (my/jira--get-json-async
             operation (concat "/rest/api/2/issue/" key)
             `(("fields" ,(string-join
                           (list "summary" "issuetype"
                                 my/jira-program-status-field
                                 my/jira-program-health-field)
                           ","))
               ("expand" "editmeta"))
             (lambda (response)
               (let ((context (my/jira--program-status-context key response)))
                 (my/jira--finish-operation
                  operation (format "Editing %s status" key))
                 ;; Leave the URL callback before changing windows.
                 (run-at-time 0 nil #'my/jira--open-program-status-buffer
                              context)))
             (lambda (error-text)
               (my/jira--fail-operation operation error-text)))
          (error
           (my/jira--fail-operation operation (error-message-string err))))
        operation))))

(defun my/jira--read-program-health (context)
  "Read a Health name for CONTEXT and return its option ID or `:null'."
  (let* ((options (plist-get context :health-options))
         (current (or (plist-get context :health)
                      my/jira--program-health-none))
         (choices (cons my/jira--program-health-none (mapcar #'car options)))
         (choice (completing-read
                  (format "Health for %s (default %s): "
                          (plist-get context :key) current)
                  choices nil t nil nil current)))
    (if (equal choice my/jira--program-health-none)
        :null
      (or (cdr (assoc choice options))
          (user-error "Unknown Health: %s" choice)))))

(defun my/jira-program-status-finish ()
  "Choose Health and send the current status buffer to Jira.

The buffer is closed only after Jira accepts the update."
  (interactive)
  (let* ((context (or my/jira--program-status-context
                      (user-error "Not a Jira Program status buffer")))
         (key (plist-get context :key))
         (text (my/jira--program-status-buffer-text)))
    (when (string-empty-p text)
      (user-error "Status Update is empty; type a status or cancel"))
    (let* ((health-id (my/jira--read-program-health context))
           (current-id (or (cdr (assoc (plist-get context :health)
                                       (plist-get context :health-options)))
                           :null))
           (health-changed (not (equal health-id current-id)))
           (body (my/jira--program-status-request-body
                  text (and health-changed health-id)))
           (buffer (current-buffer))
           (operation (my/jira--start-operation 'program-update)))
      (setf (my/jira-operation-phase operation) 'updating-program)
      (message "Updating %s status..." key)
      (condition-case err
          (my/jira--request-json-async
           operation "PUT" (concat "/rest/api/2/issue/" key) nil body
           (lambda (_response)
             (my/jira--finish-operation
              operation
              (format "Updated %s status%s" key
                      (if health-changed
                          (format " and Health (%s)"
                                  (or (car (rassoc health-id
                                                   (plist-get context
                                                              :health-options)))
                                      my/jira--program-health-none))
                        "")))
             (run-at-time 0 nil #'my/jira--close-program-status-buffer buffer))
           (lambda (error-text)
             (my/jira--fail-operation
              operation
              (format "%s (your text is kept in %s)"
                      error-text (buffer-name buffer)))))
        (error
         (my/jira--fail-operation operation (error-message-string err)))))))

(defun my/jira-program-status-cancel ()
  "Discard the current Jira Program status edit."
  (interactive)
  (when (or (not (buffer-modified-p))
            (y-or-n-p "Discard this status update? "))
    (my/jira--close-program-status-buffer (current-buffer))
    (message "Program status update canceled")))

;;; Embark integration

(defun my/jira-embark-program-target ()
  "Embark target finder for cached Jira Programs at point in Org buffers.

Recognizes `id:jira-KEY' links, including dashboard and Related links, and
raw keys such as dashboard headings. Other Jira issues are ignored."
  (when (derived-mode-p 'org-mode)
    (when-let* ((target (my/jira--issue-target-at-point))
                ((my/jira--program-node-p (car target))))
      (cons 'jira-program target))))

(defun my/jira-browse-issue (key)
  "Open Jira KEY, or a \"KEY  Summary\" candidate, in the browser."
  (interactive "sJira key: ")
  (browse-url (my/jira--browse-url (my/jira--normalize-program-key key))))

(defun my/jira-visit-issue-note (key)
  "Visit the cached note for Jira KEY, or a \"KEY  Summary\" candidate."
  (interactive "sJira key: ")
  (find-file (my/jira--node-file (my/jira--normalize-program-key key))))

(defvar my/jira-program-embark-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "u") #'my/update-program-status)
    (define-key map (kbd "o") #'my/jira-browse-issue)
    (define-key map (kbd "RET") #'my/jira-visit-issue-note)
    map)
  "Embark actions for cached Jira Programs.")

(defun my/jira-embark-vulpea-update-program-status (id)
  "Update the status of the Jira Program whose vulpea note ID is ID."
  (interactive "sNote ID: ")
  (my/update-program-status id))

(defun my/jira--leading-key (title)
  "Return the leading Jira issue key from TITLE, or nil."
  (when (stringp title)
    (let ((case-fold-search nil))
      (when (string-match
             (concat "\\`[[:space:]]*\\(" my/jira--key-regexp "\\)")
             title)
        (match-string 1 title)))))

(defun my/embark-yank-jira-issue (id)
  "Copy the leading Jira issue key from the title of vulpea note ID."
  (interactive "sNote ID: ")
  (let* ((note (or (vulpea-db-get-by-id id)
                   (user-error "Cannot find vulpea note: %s" id)))
         (title (vulpea-note-title note))
         (key (or (my/jira--leading-key title)
                  (user-error "No leading Jira issue key in note title: %s"
                              title))))
    (kill-new key)
    (message "Copied Jira issue: %s" key)))

(with-eval-after-load 'embark
  (set-keymap-parent my/jira-program-embark-map embark-general-map)
  (setf (alist-get 'jira-program embark-keymap-alist)
        'my/jira-program-embark-map)
  ;; First, so Program actions come before generic link actions; cycle
  ;; targets (or act again) to reach the Org link actions.
  (add-hook 'embark-target-finders #'my/jira-embark-program-target))

(with-eval-after-load 'embark-vulpea
  (define-key embark-vulpea-note-map (kbd "u")
              #'my/jira-embark-vulpea-update-program-status)
  (define-key embark-vulpea-note-map (kbd "y")
              '("yank issue" . my/embark-yank-jira-issue)))

(provide 'my-jira)
;;; jira.el ends here
