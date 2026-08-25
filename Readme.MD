# Smart Ticket Router — Jira + Snowflake + AI

Automatically pulls tickets from Jira, uses **Snowflake Cortex AI** to decide the
priority, skill and department, assigns each ticket to the **best free person**
(max 3 each), tracks the whole lifecycle (In Progress → Completed / overdue), and
writes everything back to Jira — with **no manual steps**.

## Run order (do this once, top to bottom)

1. **`1_setup.sql`** — creates the database, warehouse, tables and the Jira
   connection. *(Paste your Jira API token in STEP 6 first.)*
2. **`2_procedures.sql`** — creates the 4 procedures and runs a quick test.
3. **`3_automation.md`** — build 3 Jira flows so it runs automatically.

## The 4 tables (what each one is)

| Table | What it holds |
|---|---|
| `SUPPORT_USERS` | Your team: skills, seniority, capacity (max 3), Jira id. |
| `TICKETS` | One row per Jira ticket: priority, skill, department, assignee, status, start/due/end dates, duration. |
| `AUDIT_LOG` | A history of every action the system took. |
| `JIRA_USERS` | A phone book of everyone in your Jira site (to copy account ids). |

## The 4 procedures (what each one does)

| Procedure | Role | Language |
|---|---|---|
| `ROUTE_TICKETS` | **Brain** — AI picks priority + skill + department, then assigns the best free person (max 3). | SQL |
| `RUN_TICKET_ROUTER` | **Manager** — pulls tickets from Jira, calls the brain, writes assignee + priority back to Jira. | Python |
| `MONITOR_TICKETS` | **Status engine** — first comment → In Progress + due date; "Completed" → Completed + duration; overdue → email. | Python |
| `SYNC_JIRA_USERS` | **Helper** — refreshes the `JIRA_USERS` list. | Python |

## The status lifecycle of a ticket

```
New → Assigned → (first comment) → In Progress → Completed
                                         │
                                   (due date passes)
                                         ▼
                                   Due Date Passed → reporter + assignee emailed
```

## Due-date rule (starts at the first comment)

| Priority | Due |
|---|---|
| High | first comment + 2 days |
| Medium | first comment + 3 days |
| Low | first comment + 5 days |

## Departments (AI decides)

- **DA** — SQL, Power BI, Tableau, Excel
- **DE** — SQL, Python, DBT, Snowflake, Fivetran, AWS, Azure, Spark, Databricks, Matillion, Alteryx
- **AI** — ML, DL, model optimisation, fine-tuning, RAG

## Adding a new teammate later

```sql
CALL ITSM_DB.CORE.SYNC_JIRA_USERS();                 -- refresh the phone book
SELECT ACCOUNT_ID, DISPLAY_NAME FROM JIRA_USERS;     -- copy their account id
INSERT INTO ITSM_DB.CORE.SUPPORT_USERS
  (USER_ID, FULL_NAME, EMAIL, JIRA_ACCOUNT_ID, DESIGNATION, SENIORITY, EXPERIENCE_YEARS, SKILLS)
VALUES (106, 'New Person', 'new@email.com', '712020:...', 'Data Engineer', 'Mid', 4.0, 'Snowflake, SQL');
```
