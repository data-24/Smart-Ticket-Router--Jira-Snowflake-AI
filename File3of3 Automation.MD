# File 3 of 3 — Automation (make it run by itself, no manual CALLs)

You have 3 procedures. This file connects them to **Jira events** so they run
automatically. You build **three Jira flows**. That's it.

```
Ticket created  --> Flow 1 --> RUN_TICKET_ROUTER   (route + assign)
New comment     --> Flow 2 --> MONITOR_TICKETS     (In Progress / Completed)
Every day       --> Flow 3 --> MONITOR_TICKETS     (overdue -> email)
```

---

## Before you start — 2 things you need

**A) Your Snowflake SQL API URL.** In Snowflake run:
```sql
SELECT CURRENT_ACCOUNT(), CURRENT_REGION();
```
Or copy the Account URL from Snowsight (your name -> Account -> account details).
Your URL is that address + `/api/v2/statements`, e.g.:
```
https://NIULBZC-ZW56516.snowflakecomputing.com/api/v2/statements
```

**B) A PAT (Programmatic Access Token) + a network policy.**
- Network policy (once): Snowsight -> your name -> Settings -> Authentication has
  it, or run:
  ```sql
  CREATE NETWORK POLICY IF NOT EXISTS allow_all_policy ALLOWED_IP_LIST = ('0.0.0.0/0');
  ALTER USER <your_username> SET NETWORK_POLICY = allow_all_policy;
  ```
- PAT: Snowsight -> your name -> Settings -> Authentication ->
  Programmatic access tokens -> Generate. Copy it once and keep it safe.

---

## The 3 headers (same for every flow)

| Key | Value |
|---|---|
| Authorization | Bearer YOUR_PAT_TOKEN |
| X-Snowflake-Authorization-Token-Type | PROGRAMMATIC_ACCESS_TOKEN |
| Content-Type | application/json |

(Tick "Hidden" on the Authorization row so the token stays masked.)

---

## Flow 1 — route new tickets

- Jira project -> **Project settings -> Automation -> Create flow**
- **Trigger:** Work item created
- **Action:** Send web request
  - URL: your SQL API URL
  - Method: POST
  - Body: Custom data:
    ```json
    {
      "statement": "CALL ITSM_DB.CORE.RUN_TICKET_ROUTER()",
      "timeout": 60, "database": "ITSM_DB", "schema": "CORE",
      "warehouse": "ITSM_WH", "role": "ACCOUNTADMIN"
    }
    ```
- Name it "Route new tickets" -> Turn on.

## Flow 2 — react to comments (In Progress / Completed)

- Create flow
- **Trigger:** Work item commented
- **Action:** Send web request — same URL + headers, body:
  ```json
  {
    "statement": "CALL ITSM_DB.CORE.MONITOR_TICKETS()",
    "timeout": 60, "database": "ITSM_DB", "schema": "CORE",
    "warehouse": "ITSM_WH", "role": "ACCOUNTADMIN"
  }
  ```
- Name it "Run monitor on comment" -> Turn on.

## Flow 3 — check overdue tickets (the email)

- Create flow
- **Trigger:** Scheduled  (set it to run daily, or every few hours)
- Leave the JQL box empty.
- **Action:** Send web request — same URL + headers, same body as Flow 2
  (`CALL ITSM_DB.CORE.MONITOR_TICKETS()`).
- Name it "Check overdue tickets" -> Turn on.

---

## Notes

- **"Validate" often shows `408 Socket is closed`** — that's just the warehouse
  waking up (Jira's test is impatient). It's not broken. Warm the warehouse with
  `SELECT 1;` and retry, or just Save + Turn on and test with a real ticket/comment.
- **Overdue emails to yourself:** if you are the reporter AND the token owner,
  Jira hides the notification ("your own change"). Turn ON "Notify me about my own
  changes" in Jira personal settings, or run the automation under a separate
  service account (the production way).
- After these 3 flows are on, you never run a CALL by hand again.
