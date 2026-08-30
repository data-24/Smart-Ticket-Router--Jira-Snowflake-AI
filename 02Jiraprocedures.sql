/* =====================================================================
   SMART TICKET ROUTER  ·  FILE 2 of 3  ·  THE PROCEDURES   (run ONCE)
   ---------------------------------------------------------------------
   This file creates the 4 "programs" (procedures) that do all the work:

     1. ROUTE_TICKETS     - the BRAIN. Reads each ticket with AI and picks
                            priority, skill, department, and the best free
                            person (max 3 each). Pure SQ.
     2. RUN_TICKET_ROUTER - the MANAGER. Talks to Jira: pulls new tickets,
                            calls the brain, writes the assignee + priority
                            back to Jira. Runs Python.
     3. MONITOR_TICKETS   - the STATUS ENGINE. First comment -> In Progress
                            + due date; "Completed" comment or Jira Done ->
                            Completed + duration; due date passed -> alert.
     4. SYNC_JIRA_USERS   - a HELPER that lists everyone in your Jira site.

   Run this whole file once. You need ACCOUNTADMIN.
   ===================================================================== */

USE ROLE ACCOUNTADMIN;
USE SCHEMA ITSM_DB.CORE;
USE WAREHOUSE ITSM_WH;

/* =====================================================================
   PROCEDURE 1 · ROUTE_TICKETS  (the BRAIN - decides everything)
   ===================================================================== */
CREATE OR REPLACE PROCEDURE ROUTE_TICKETS()
RETURNS STRING
LANGUAGE SQL
AS
$$
DECLARE
  n INTEGER DEFAULT 0;                     -- counter of tickets assigned
  v_ticket   STRING;                       -- current ticket key
  v_skill    STRING;                       -- current ticket's skill
  v_priority STRING;                       -- current ticket's priority
  v_dept     STRING;                       -- current ticket's department
  v_uid      INTEGER;                      -- chosen person's USER_ID
  v_name     STRING;                       -- chosen person's name
  v_email    STRING;                       -- chosen person's email
  -- Loop over every unassigned ticket, highest priority first.
  c1 CURSOR FOR
     SELECT TICKET_KEY, REQUIRED_SKILL, PRIORITY, DEPARTMENT
     FROM TICKETS
     WHERE ASSIGNED_USER_ID IS NULL
     ORDER BY CASE PRIORITY WHEN 'High' THEN 1 WHEN 'Medium' THEN 2 WHEN 'Low' THEN 3 ELSE 4 END,
              SYNCED_AT;
BEGIN
  -- STEP A: count each person's live load (open = not Done/Resolved/Closed).
  UPDATE SUPPORT_USERS u
  SET OPEN_TICKETS = COALESCE((
        SELECT COUNT(*) FROM TICKETS t
        WHERE t.ASSIGNED_USER_ID = u.USER_ID
          AND COALESCE(t.WORKFLOW_STATE,'') <> 'Completed'
          AND UPPER(COALESCE(t.STATUS,'')) NOT IN ('DONE','RESOLVED','CLOSED')), 0);

  -- STEP B: anyone at 3 becomes Busy; below 3 is Available (On Leave untouched).
  UPDATE SUPPORT_USERS
  SET AVAILABILITY = CASE WHEN OPEN_TICKETS >= MAX_CAPACITY THEN 'Busy' ELSE 'Available' END,
      UPDATED_AT = CURRENT_TIMESTAMP()
  WHERE AVAILABILITY <> 'On Leave';

  -- STEP C: AI reads the ticket text and picks the PRIORITY.
  UPDATE TICKETS
  SET PRIORITY = SNOWFLAKE.CORTEX.CLASSIFY_TEXT(
        COALESCE(SUMMARY,'') || '. ' || COALESCE(DESCRIPTION,''),   -- the text
        ARRAY_CONSTRUCT('High','Medium','Low')                     -- the buckets
      ):label::string                                              -- take the chosen word
  WHERE ASSIGNED_USER_ID IS NULL;

  -- STEP D: AI picks the SKILL needed.
  UPDATE TICKETS
  SET REQUIRED_SKILL = SNOWFLAKE.CORTEX.CLASSIFY_TEXT(
        COALESCE(SUMMARY,'') || '. ' || COALESCE(DESCRIPTION,''),
        ARRAY_CONSTRUCT('Snowflake','SQL','Python','DBT','Fivetran',
                        'Matillion','Tableau','PowerBI','AWS','Alteryx',
                        'Azure','Spark','Databricks','Excel')
      ):label::string
  WHERE ASSIGNED_USER_ID IS NULL;

  -- STEP E: AI picks the DEPARTMENT (using your team definitions).
  UPDATE TICKETS
  SET DEPARTMENT = SNOWFLAKE.CORTEX.CLASSIFY_TEXT(
        COALESCE(SUMMARY,'') || '. ' || COALESCE(DESCRIPTION,''),
        [ {'label':'DA','description':'Data Analyst work: SQL, Power BI, Tableau, Excel, reporting, dashboards, analysis.'},
          {'label':'DE','description':'Data Engineer work: SQL, Python, DBT, Snowflake, Fivetran, AWS, Azure, Spark, Databricks, Matillion, Alteryx, pipelines, ETL.'},
          {'label':'AI','description':'AI/ML work: machine learning, deep learning, model optimisation, fine tuning, RAG, LLMs.'} ]
      ):label::string
  WHERE ASSIGNED_USER_ID IS NULL;

  -- STEP F: assign ONE ticket at a time to the best free person (max 3).
  FOR rec IN c1 DO
     v_ticket   := rec.TICKET_KEY;         -- read this ticket's values
     v_skill    := rec.REQUIRED_SKILL;
     v_priority := rec.PRIORITY;
     v_dept     := rec.DEPARTMENT;

     -- Find the best FREE person: has the skill, is Available, under 3 tickets.
     -- Prefer Senior for High, Senior/Mid for Medium, then lightest load.
     v_uid := (SELECT USER_ID FROM SUPPORT_USERS
               WHERE SKILLS ILIKE '%' || :v_skill || '%'
                 AND AVAILABILITY = 'Available'
                 AND OPEN_TICKETS < MAX_CAPACITY
               ORDER BY CASE WHEN :v_priority='High'   AND SENIORITY='Senior'            THEN 0
                             WHEN :v_priority='Medium' AND SENIORITY IN ('Senior','Mid') THEN 1
                             ELSE 2 END,
                        OPEN_TICKETS ASC, EXPERIENCE_YEARS DESC
               LIMIT 1);

     IF (v_uid IS NOT NULL) THEN
        -- read the chosen person's name/email into variables first
        v_name  := (SELECT FULL_NAME FROM SUPPORT_USERS WHERE USER_ID = :v_uid);
        v_email := (SELECT EMAIL      FROM SUPPORT_USERS WHERE USER_ID = :v_uid);

        -- write the assignment onto the ticket
        UPDATE TICKETS
        SET ASSIGNED_USER_ID = :v_uid,
            ASSIGNED_NAME  = :v_name,
            ASSIGNED_EMAIL = :v_email,
            WORKFLOW_STATE = 'Assigned',
            ASSIGNED_AT    = CURRENT_TIMESTAMP()
        WHERE TICKET_KEY = :v_ticket;

        -- add 1 to their load; flip to Busy if they just hit 3
        UPDATE SUPPORT_USERS
        SET OPEN_TICKETS = OPEN_TICKETS + 1,
            AVAILABILITY = CASE WHEN OPEN_TICKETS + 1 >= MAX_CAPACITY THEN 'Busy' ELSE AVAILABILITY END,
            UPDATED_AT   = CURRENT_TIMESTAMP()
        WHERE USER_ID = :v_uid;

        -- record it in the audit log
        INSERT INTO AUDIT_LOG (TICKET_KEY,ASSIGNED_NAME,ASSIGNED_EMAIL,REQUIRED_SKILL,DEPARTMENT,ACTION,DETAIL)
        VALUES (:v_ticket, :v_name, :v_email, :v_skill, :v_dept, 'ROUTED', 'Assigned by skill + priority');

        n := n + 1;
        
     ELSE
        -- nobody free in that team -> park it for a human to review
        UPDATE TICKETS SET WORKFLOW_STATE = 'Mark for Review' WHERE TICKET_KEY = :v_ticket;
        INSERT INTO AUDIT_LOG (TICKET_KEY,REQUIRED_SKILL,DEPARTMENT,ACTION,DETAIL)
        VALUES (:v_ticket, :v_skill, :v_dept, 'MARK_FOR_REVIEW',
                'No free ' || COALESCE(:v_dept,'?') || ' member (all at max 3)');
     END IF;
     v_uid := NULL;                         -- reset before the next ticket
  END FOR;

  RETURN 'Routed ' || n || ' ticket(s). Others (if any) set to Mark for Review.';
END;
$$;

/* =====================================================================
   PROCEDURE 2 · RUN_TICKET_ROUTER  (the MANAGER - talks to Jira)
   ===================================================================== */
CREATE OR REPLACE PROCEDURE RUN_TICKET_ROUTER()
RETURNS STRING
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python','requests')      -- libraries we use
HANDLER = 'run'                                           -- the function to run
EXTERNAL_ACCESS_INTEGRATIONS = (JIRA_INTEGRATION)         -- lets it reach Jira
SECRETS = ('cred' = JIRA_SECRET)                          -- gives it the login
AS
$$
import _snowflake, requests, base64          # tools: secret access, web calls, encoding
SITE, PROJECT = "awa-tickets.atlassian.net", "KAN"   # your Jira site + project

def text(node):                              # turn Jira rich-text into plain text
    if not node: return ""
    if isinstance(node, str): return node
    out = node.get("text","") if isinstance(node, dict) and node.get("type")=="text" else ""
    kids = node.get("content",[]) if isinstance(node, dict) else (node if isinstance(node, list) else [])
    for k in kids or []: out += text(k)
    return out

def log(s, key, name, email, skill, action, detail):   # write one audit row
    s.sql("INSERT INTO AUDIT_LOG (TICKET_KEY,ASSIGNED_NAME,ASSIGNED_EMAIL,REQUIRED_SKILL,ACTION,DETAIL) "
          "VALUES (?,?,?,?,?,?)",
          params=[key, name, email, skill, action, (detail or "")[:500]]).collect()

def run(session):
    # build the Jira login header from the secret (email:token, base64 encoded)
    c = _snowflake.get_username_password('cred')
    h = {"Authorization": "Basic " + base64.b64encode(f"{c.username}:{c.password}".encode()).decode(),
         "Accept": "application/json", "Content-Type": "application/json"}

    # 1) ask Jira for all UNASSIGNED tickets in the project
    issues, page = [], None
    while True:
        p = {"jql": f"project = {PROJECT} AND assignee IS EMPTY ORDER BY created ASC",
             "fields": "summary,description,issuetype,status,reporter", "maxResults": 100}
        if page: p["nextPageToken"] = page
        r = requests.get(f"https://{SITE}/rest/api/3/search/jql", headers=h, params=p, timeout=60)
        if r.status_code != 200:
            return f"Jira pull failed {r.status_code}: {r.text[:200]}"
        d = r.json(); issues += d.get("issues", [])
        page = d.get("nextPageToken")
        if not page or d.get("isLast", True): break

    # 2) load/refresh each ticket into the TICKETS table
    for it in issues:
        f = it.get("fields", {})
        vals = [it["key"], (f.get("summary") or "")[:490], text(f.get("description"))[:4900],
                (f.get("issuetype") or {}).get("name"), (f.get("status") or {}).get("name"),
                (f.get("reporter") or {}).get("displayName")]
        session.sql("""MERGE INTO TICKETS t USING (SELECT ? K) s ON t.TICKET_KEY = s.K
            WHEN MATCHED THEN UPDATE SET SUMMARY=?,DESCRIPTION=?,ISSUE_TYPE=?,STATUS=?,REPORTER=?,SYNCED_AT=CURRENT_TIMESTAMP()
            WHEN NOT MATCHED THEN INSERT (TICKET_KEY,SUMMARY,DESCRIPTION,ISSUE_TYPE,STATUS,REPORTER) VALUES (?,?,?,?,?,?)""",
            params=[vals[0]] + vals[1:] + vals).collect()

    # 3) run the BRAIN (priority + skill + department + assignment)
    routed = session.sql("CALL ROUTE_TICKETS()").collect()[0][0]

    # 4) write the assignee + priority BACK into Jira
    rows = session.sql("""SELECT t.TICKET_KEY, u.JIRA_ACCOUNT_ID, t.ASSIGNED_NAME, t.ASSIGNED_EMAIL,
                                 t.REQUIRED_SKILL, t.PRIORITY, t.ASSIGNED_IN_JIRA, t.PRIORITY_PUSHED
                          FROM TICKETS t JOIN SUPPORT_USERS u ON t.ASSIGNED_USER_ID = u.USER_ID
                          WHERE t.ASSIGNED_USER_ID IS NOT NULL""").collect()
    assigned = 0
    for key, acct, name, email, skill, prio, in_jira, prio_done in rows:
        # set the assignee (only if we have their Jira id and haven't done it yet)
        if acct and not in_jira:
            pr = requests.put(f"https://{SITE}/rest/api/3/issue/{key}/assignee",
                              headers=h, json={"accountId": acct}, timeout=60)
            if pr.status_code in (200,204):
                session.sql("UPDATE TICKETS SET ASSIGNED_IN_JIRA=TRUE WHERE TICKET_KEY=?", params=[key]).collect()
                log(session, key, name, email, skill, "ASSIGNED", f"Assigned {name} in Jira"); assigned += 1
            else:
                log(session, key, name, email, skill, "ASSIGN_FAILED", f"{pr.status_code}: {pr.text[:150]}")
        # set the priority (only once)
        if prio and not prio_done:
            pr = requests.put(f"https://{SITE}/rest/api/3/issue/{key}",
                              headers=h, json={"fields": {"priority": {"name": prio}}}, timeout=60)
            if pr.status_code in (200,204):
                session.sql("UPDATE TICKETS SET PRIORITY_PUSHED=TRUE WHERE TICKET_KEY=?", params=[key]).collect()
                log(session, key, name, email, skill, "PRIORITY_SET", f"Priority set to {prio}")

    return f"{routed} Assigned in Jira: {assigned}. (Jira emails the assignee.)"
$$;

/* =====================================================================
   PROCEDURE 3 · MONITOR_TICKETS  (the STATUS ENGINE)
   ===================================================================== */
CREATE OR REPLACE PROCEDURE MONITOR_TICKETS()
RETURNS STRING
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python','requests')
HANDLER = 'run'
EXTERNAL_ACCESS_INTEGRATIONS = (JIRA_INTEGRATION)
SECRETS = ('cred' = JIRA_SECRET)
AS
$$
import _snowflake, requests, base64, datetime
SITE, PROJECT = "awa-tickets.atlassian.net", "KAN"

# OPTIONAL: also @mention a scrum master on overdue tickets. Paste a Jira id or leave it.
SCRUM_MASTER_ID = "PASTE_SCRUM_MASTER_ACCOUNT_ID"

DUE_DAYS = {"High": 2, "Medium": 3, "Low": 5}                 # deadline by priority
DONE = ("DONE","RESOLVED","CLOSED","COMPLETE","COMPLETED")     # Jira "finished" statuses

def hdr():                                    # build the Jira login header
    c = _snowflake.get_username_password('cred')
    return {"Authorization": "Basic " + base64.b64encode(f"{c.username}:{c.password}".encode()).decode(),
            "Accept": "application/json", "Content-Type": "application/json"}

def log(s, key, name, email, skill, dept, action, detail):    # write one audit row
    s.sql("INSERT INTO AUDIT_LOG (TICKET_KEY,ASSIGNED_NAME,ASSIGNED_EMAIL,REQUIRED_SKILL,DEPARTMENT,ACTION,DETAIL) "
          "VALUES (?,?,?,?,?,?,?)",
          params=[key, name, email, skill, dept, action, (detail or "")[:500]]).collect()

def find_field_id(h, name):                   # find a Jira field id by name (for Start date)
    r = requests.get(f"https://{SITE}/rest/api/3/field", headers=h, timeout=60)
    if r.status_code != 200: return None
    for fld in r.json():
        if (fld.get("name") or "").lower() == name.lower():
            return fld.get("id")
    return None

def transition_to(h, key, target_name):       # move Jira card to a status by NAME (e.g. In Progress)
    r = requests.get(f"https://{SITE}/rest/api/3/issue/{key}/transitions", headers=h, timeout=60)
    if r.status_code != 200: return False
    for t in r.json().get("transitions", []):
        if ((t.get("to") or {}).get("name","")).lower() == target_name.lower():
            pr = requests.post(f"https://{SITE}/rest/api/3/issue/{key}/transitions",
                               headers=h, json={"transition": {"id": t["id"]}}, timeout=60)
            return pr.status_code in (200,204)
    return False
+-
def transition_to_done(h, key):               # move Jira card to whatever the DONE column is
    r = requests.get(f"https://{SITE}/rest/api/3/issue/{key}/transitions", headers=h, timeout=60)
    if r.status_code != 200: return False
    for t in r.json().get("transitions", []):
        if (((t.get("to") or {}).get("statusCategory") or {}).get("key") or "") == "done":
            pr = requests.post(f"https://{SITE}/rest/api/3/issue/{key}/transitions",
                               headers=h, json={"transition": {"id": t["id"]}}, timeout=60)
            return pr.status_code in (200,204)
    return False

def adf_text(node):                           # pull plain text out of a Jira comment
    if not node: return ""
    if isinstance(node, str): return node
    out = node.get("text","") if isinstance(node, dict) and node.get("type")=="text" else ""
    kids = node.get("content",[]) if isinstance(node, dict) else (node if isinstance(node, list) else [])
    for k in kids or []: out += adf_text(k)
    return out

def says_completed(text):                     # does a comment clearly say "done"?
    t = (text or "").strip().lower()
    if not t: return False
    first = t.split()[0] if t.split() else ""
    if first in ("completed","done","resolved","finished","fixed","closed"): return True
    return any(p in t for p in ("completed","resolved","finished","task done","work done","marked done","mark as done"))

def mention_comment(before, ids, after):      # build a Jira comment that @mentions people
    content = [{"type":"text","text":before}]
    for i in ids:
        content.append({"type":"mention","attrs":{"id":i}})
        content.append({"type":"text","text":" "})
    content.append({"type":"text","text":after})
    return {"body": {"type":"doc","version":1,"content":[{"type":"paragraph","content":content}]}}

def run(session):
    h = hdr()
    START_FIELD = find_field_id(h, "Start date")   # Jira Start-date field id (or None)
    n_prog = n_done = n_over = 0

    # ---------- PASS A: comments, completion, labels (assigned, not completed) ----------
    rows = session.sql("""
        SELECT TICKET_KEY, PRIORITY, ASSIGNED_NAME, ASSIGNED_EMAIL, REQUIRED_SKILL,
               DEPARTMENT, WORKFLOW_STATE, IN_PROGRESS_SET, DEPT_PUSHED
        FROM TICKETS
        WHERE ASSIGNED_USER_ID IS NOT NULL
          AND COALESCE(WORKFLOW_STATE,'') <> 'Completed'
    """).collect()

    for key, prio, name, email, skill, dept, state, inprog, dept_pushed in rows:
        # read this ticket from Jira: its comments, status, and completion date
        r = requests.get(f"https://{SITE}/rest/api/3/issue/{key}?fields=comment,status,resolutiondate",
                         headers=h, timeout=60)
        if r.status_code != 200: continue
        f = r.json().get("fields", {})
        status_name = ((f.get("status") or {}).get("name") or "").upper()
        comments = sorted((f.get("comment") or {}).get("comments", []), key=lambda c: c.get("created",""))
        resolved = (f.get("resolutiondate") or "")[:10] or None

        # self-heal: make sure the department label (dept-DE etc.) is on the ticket
        if dept and not dept_pushed:
            requests.put(f"https://{SITE}/rest/api/3/issue/{key}", headers=h,
                         json={"update": {"labels": [{"add": "dept-" + dept}]}}, timeout=60)
            session.sql("UPDATE TICKETS SET DEPT_PUSHED=TRUE WHERE TICKET_KEY=?", params=[key]).collect()

        # did any comment say "completed"?
        done_comment = next(((c.get("created","")[:10], adf_text(c.get("body")))
                             for c in comments if says_completed(adf_text(c.get("body")))), None)

        # COMPLETE if Jira is Done OR a comment says completed
        if status_name in DONE or done_comment:
            end_date = resolved or (done_comment[0] if done_comment else None)
            if status_name not in DONE:                 # if not Done yet, move Jira to Done
                transition_to_done(h, key)
            session.sql("""UPDATE TICKETS
                           SET WORKFLOW_STATE='Completed',
                               END_DATE = COALESCE(TRY_TO_DATE(?), CURRENT_DATE()),
                               DURATION_DAYS = DATEDIFF('day', START_DATE, COALESCE(TRY_TO_DATE(?), CURRENT_DATE()))
                           WHERE TICKET_KEY=?""",
                        params=[end_date, end_date, key]).collect()
            requests.put(f"https://{SITE}/rest/api/3/issue/{key}", headers=h,
                         json={"update": {"labels": [{"add": "completed"}]}}, timeout=60)
            src = "comment" if (done_comment and status_name not in DONE) else "Jira status"
            log(session, key, name, email, skill, dept, "COMPLETED", f"Completed via {src}; end {end_date or 'today'}")
            n_done += 1
            continue

        # FIRST comment -> In Progress + start the due-date clock + move Jira card
        if comments and not inprog:
            first_created = comments[0].get("created","")[:10]        # date of first comment
            try:
                base = datetime.date.fromisoformat(first_created)
            except Exception:
                continue
            due = (base + datetime.timedelta(days=DUE_DAYS.get(prio, 3))).isoformat()   # start + 2/3/5
            session.sql("""UPDATE TICKETS
                           SET WORKFLOW_STATE='In Progress', IN_PROGRESS_SET=TRUE,
                               FIRST_COMMENT_AT=?, START_DATE=?, DUE_DATE=?, DUE_PUSHED=TRUE
                           WHERE TICKET_KEY=?""",
                        params=[first_created, first_created, due, key]).collect()
            # push due date (+ start date if the field exists) and the in-progress label
            fields = {"duedate": due}
            if START_FIELD: fields[START_FIELD] = first_created
            requests.put(f"https://{SITE}/rest/api/3/issue/{key}", headers=h,
                         json={"fields": fields, "update": {"labels": [{"add": "in-progress"}]}}, timeout=60)
            transition_to(h, key, "In Progress")         # move the board column
            log(session, key, name, email, skill, dept, "IN_PROGRESS", f"First comment {first_created}; due {due} ({prio})")
            n_prog += 1

    # ---------- PASS B: overdue -> notify reporter + assignee ----------
    over = session.sql("""
        SELECT t.TICKET_KEY, t.ASSIGNED_NAME, t.ASSIGNED_EMAIL, t.REQUIRED_SKILL, t.DEPARTMENT,
               t.DUE_DATE, t.PRIORITY, t.START_DATE, u.JIRA_ACCOUNT_ID
        FROM TICKETS t
        LEFT JOIN SUPPORT_USERS u ON t.ASSIGNED_USER_ID = u.USER_ID
        WHERE t.WORKFLOW_STATE = 'In Progress'
          AND t.DUE_DATE < CURRENT_DATE()
          AND COALESCE(t.OVERDUE_ALERTED, FALSE) = FALSE
    """).collect()

    extra = SCRUM_MASTER_ID if (SCRUM_MASTER_ID and not SCRUM_MASTER_ID.startswith("PASTE")) else None
    for key, name, email, skill, dept, due, prio, start, assignee_jira in over:
        # who reported the ticket (the Jira account owner) -> we notify them
        reporter_id = None
        rr = requests.get(f"https://{SITE}/rest/api/3/issue/{key}?fields=reporter", headers=h, timeout=60)
        if rr.status_code == 200:
            reporter_id = ((rr.json().get("fields", {}) or {}).get("reporter") or {}).get("accountId")
        ids = [i for i in (reporter_id, assignee_jira, extra) if i]   # people to @mention

        # mark it overdue in the ticket table
        session.sql("UPDATE TICKETS SET WORKFLOW_STATE='Due Date Passed', OVERDUE_ALERTED=TRUE WHERE TICKET_KEY=?",
                    params=[key]).collect()
        requests.put(f"https://{SITE}/rest/api/3/issue/{key}", headers=h,
                     json={"update": {"labels": [{"add": "due-date-passed"}]}}, timeout=60)
        # post the detailed comment (this is what sends the email)
        before = (f"DUE DATE PASSED - {key} is not complete. "
                  f"Assigned to: {name}. Priority: {prio}. Start date: {start}. Due date: {due}. Department: {dept}. ")
        body = mention_comment(before, ids, "please review, reassign, or extend the due date.")
        requests.post(f"https://{SITE}/rest/api/3/issue/{key}/comment", headers=h, json=body, timeout=60)
        # record the same details in the audit log
        detail = f"OVERDUE {key} | assigned:{name} | priority:{prio} | start:{start} | due:{due} | dept:{dept} | not completed"
        log(session, key, name, email, skill, dept, "DUE_DATE_PASSED", detail)
        n_over += 1

    return f"In Progress: {n_prog} | Completed: {n_done} | Overdue: {n_over}"
$$;

/* =====================================================================
   PROCEDURE 4 · SYNC_JIRA_USERS  (helper: list everyone in your Jira site)
   ===================================================================== */
CREATE OR REPLACE PROCEDURE SYNC_JIRA_USERS()
RETURNS STRING
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python','requests')
HANDLER = 'run'
EXTERNAL_ACCESS_INTEGRATIONS = (JIRA_INTEGRATION)
SECRETS = ('cred' = JIRA_SECRET)
AS
$$
import _snowflake, requests, base64
SITE, PROJECT = "awa-tickets.atlassian.net", "KAN"
def run(session):
    c = _snowflake.get_username_password('cred')
    h = {"Authorization": "Basic " + base64.b64encode(f"{c.username}:{c.password}".encode()).decode(),
         "Accept": "application/json"}
    # ask Jira for everyone who can be assigned in the project
    r = requests.get(f"https://{SITE}/rest/api/3/user/assignable/search",
                     headers=h, params={"project": PROJECT, "maxResults": 100}, timeout=60)
    if r.status_code != 200:
        return f"Jira error {r.status_code}: {r.text[:150]}"
    users = r.json()
    session.sql("TRUNCATE TABLE JIRA_USERS").collect()          # clear the old list
    for u in users:                                            # insert each user
        session.sql("INSERT INTO JIRA_USERS (ACCOUNT_ID,DISPLAY_NAME,EMAIL,ACTIVE) VALUES (?,?,?,?)",
                    params=[u.get("accountId"), u.get("displayName"), u.get("emailAddress"), bool(u.get("active"))]).collect()
    return f"Loaded {len(users)} Jira user(s) into JIRA_USERS."
$$;

/* =====================================================================
   RUN IT ONCE to test, then see the results
   ===================================================================== */
CALL SYNC_JIRA_USERS();        -- refresh the Jira people list
CALL RUN_TICKET_ROUTER();      -- pull tickets + route + assign in Jira
CALL MONITOR_TICKETS();        -- status/due/overdue based on comments

-- who got what
SELECT TICKET_KEY, PRIORITY, DEPARTMENT, ASSIGNED_NAME, WORKFLOW_STATE,
       START_DATE, DUE_DATE, END_DATE, DURATION_DAYS
FROM TICKETS ORDER BY TICKET_KEY;

-- the team's live load
SELECT FULL_NAME, OPEN_TICKETS, MAX_CAPACITY, AVAILABILITY FROM SUPPORT_USERS ORDER BY USER_ID;

-- the full history
SELECT RUN_AT, TICKET_KEY, DEPARTMENT, ACTION, DETAIL FROM AUDIT_LOG ORDER BY RUN_AT DESC;

/*  Procedures done. Now open FILE 3 (3_automation.md) to make it run
    automatically with Jira webhooks - no manual CALLs.  */


    