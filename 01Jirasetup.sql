/* =====================================================================
   SMART TICKET ROUTER  ·  FILE 1 of 3  ·  SETUP   (run ONCE)
   ---------------------------------------------------------------------
   This file builds everything the system needs to store data:
     - a database and schema
     - a warehouse (the "engine" that runs our code)
     - 4 tables (team, tickets, audit log, Jira user list)
     - the connection from Snowflake to Jira
   Run this whole file top to bottom. You need the ACCOUNTADMIN role.
   ===================================================================== */

-- Use the admin role (needed to create integrations and secrets).
USE ROLE ACCOUNTADMIN;

-- ---------------------------------------------------------------------
-- STEP 1 · Database, schema and a small warehouse to run our code
-- ---------------------------------------------------------------------
CREATE DATABASE IF NOT EXISTS ITSM_DB;                  -- our project database
CREATE SCHEMA   IF NOT EXISTS ITSM_DB.CORE;             -- a folder inside it
USE SCHEMA ITSM_DB.CORE;                                -- work inside this schema

-- A small, cheap warehouse. It sleeps when idle so it costs almost nothing.
CREATE WAREHOUSE IF NOT EXISTS ITSM_WH
  WAREHOUSE_SIZE = 'SMALL'      -- small size
  AUTO_SUSPEND   = 60           -- sleep after 60 seconds of no use
  AUTO_RESUME    = TRUE         -- wake up automatically when needed
  INITIALLY_SUSPENDED = TRUE;   -- start asleep
USE WAREHOUSE ITSM_WH;          -- use it for the rest of this file

-- ---------------------------------------------------------------------
-- STEP 2 · The TEAM  (who can receive tickets, and what they can do)
--   MAX_CAPACITY = 3 means each person can hold at most 3 open tickets.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE SUPPORT_USERS (
    USER_ID          NUMBER PRIMARY KEY,             -- unique id for each person
    FULL_NAME        VARCHAR,                        -- their name
    EMAIL            VARCHAR,                         -- their email
    JIRA_ACCOUNT_ID  VARCHAR,                         -- their Jira id (needed to assign them)
    DESIGNATION      VARCHAR,                         -- job title
    SENIORITY        VARCHAR,                         -- Senior / Mid / Junior
    EXPERIENCE_YEARS NUMBER(3,1),                     -- years of experience
    SKILLS           VARCHAR,                         -- comma-separated skills
    AVAILABILITY     VARCHAR DEFAULT 'Available',     -- Available / Busy / On Leave
    OPEN_TICKETS     NUMBER  DEFAULT 0,               -- how many open tickets they hold now
    MAX_CAPACITY     NUMBER  DEFAULT 3,               -- max tickets per person = 3
    TIMEZONE         VARCHAR DEFAULT 'Asia/Kolkata',  -- their timezone
    UPDATED_AT       TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()  -- last change time
);

-- Load the team. (For the two people without a Jira id yet, leave it NULL
-- and fill it later using SYNC_JIRA_USERS in file 2 -> JIRA_USERS table.)
INSERT INTO SUPPORT_USERS
  (USER_ID, FULL_NAME, EMAIL, JIRA_ACCOUNT_ID, DESIGNATION, SENIORITY, EXPERIENCE_YEARS, SKILLS)
VALUES
  (101,'Anand Jha','info@awasolutions.in','712020:1161be5a-74f9-4d84-99ec-b79cbd60e819',
       'Lead Data Engineer','Senior',12.0,'Snowflake, SQL, Python, PowerBI, Tableau, Matillion, DBT, Fivetran, Alteryx'),
  (102,'Priyanka Pandey','pndy36@gmail.com','712020:659622f4-a35b-42f2-8e49-316640300ddf',
       'Data Engineer','Mid',5.0,'Database, SQL, Snowflake'),
  (103,'Ayoush Paul','ayoushpaul0002@gmail.com','712020:94cd366e-2234-437f-93e3-260f4b5916b4',
       'Snowflake Developer','Junior',2.0,'Python, SQL, Snowflake, DBT, AWS, PowerBI'),
  (104,'Anany Hanu Vaishnav','anany@example.com', NULL,   -- <-- fill Jira id later
       'Associate Data Engineer','Junior',1.5,'Snowflake, SQL, Cortex AI, PowerBI'),
  (105,'Anas Aijaz','anas@example.com', NULL,             -- <-- fill Jira id later
       'Data Engineer','Junior',2.0,'SQL, Python, Snowflake, DBT, PySpark');

-- ---------------------------------------------------------------------
-- STEP 3 · The TICKETS table  (one row per Jira ticket)
--   The columns fall into 4 groups: from Jira, decided by the AI,
--   the status/dates lifecycle, and small "already-done" flags.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE TICKETS (
    -- --- pulled from Jira ---
    TICKET_KEY       VARCHAR PRIMARY KEY,   -- e.g. KAN-1 (unique)
    SUMMARY          VARCHAR,               -- ticket title
    DESCRIPTION      VARCHAR,               -- ticket description
    ISSUE_TYPE       VARCHAR,               -- Task / Bug / etc.
    STATUS           VARCHAR,               -- Jira board status (To Do / Done ...)
    REPORTER         VARCHAR,               -- who raised the ticket

    -- --- decided by our AI brain ---
    PRIORITY         VARCHAR,               -- High / Medium / Low
    REQUIRED_SKILL   VARCHAR,               -- e.g. AWS, DBT, Snowflake
    DEPARTMENT       VARCHAR,               -- DA / DE / AI

    -- --- assignment ---
    ASSIGNED_NAME    VARCHAR,               -- who it was given to
    ASSIGNED_EMAIL   VARCHAR,               -- their email
    ASSIGNED_USER_ID NUMBER,                -- their USER_ID from SUPPORT_USERS

    -- --- status + dates lifecycle ---
    WORKFLOW_STATE   VARCHAR DEFAULT 'New', -- New/Assigned/In Progress/Completed/Due Date Passed/Mark for Review
    FIRST_COMMENT_AT DATE,                  -- date of the first comment
    START_DATE       DATE,                  -- work start = first comment date
    DUE_DATE         DATE,                  -- deadline (start + 2/3/5 by priority)
    END_DATE         DATE,                  -- date it was completed
    DURATION_DAYS    NUMBER,                -- END_DATE - START_DATE

    -- --- flags so we never do the same action twice (safe to re-run) ---
    ASSIGNED_IN_JIRA BOOLEAN DEFAULT FALSE, -- assignee already written to Jira?
    PRIORITY_PUSHED  BOOLEAN DEFAULT FALSE, -- priority already written to Jira?
    IN_PROGRESS_SET  BOOLEAN DEFAULT FALSE, -- already moved to In Progress?
    DUE_PUSHED       BOOLEAN DEFAULT FALSE, -- due date already written to Jira?
    OVERDUE_ALERTED  BOOLEAN DEFAULT FALSE, -- overdue email already sent?
    DEPT_PUSHED      BOOLEAN DEFAULT FALSE, -- department label already added in Jira?

    -- --- timestamps ---
    ASSIGNED_AT      TIMESTAMP_NTZ,                         -- when it was assigned
    SYNCED_AT        TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()  -- when we last pulled it
);

-- ---------------------------------------------------------------------
-- STEP 4 · The AUDIT LOG  (a history of every action the system took)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE AUDIT_LOG (
    LOG_ID         STRING        DEFAULT UUID_STRING(),        -- unique row id
    RUN_AT         TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),  -- when it happened
    TICKET_KEY     VARCHAR,        -- which ticket
    ASSIGNED_NAME  VARCHAR,        -- who it involved
    ASSIGNED_EMAIL VARCHAR,        -- their email
    REQUIRED_SKILL VARCHAR,        -- the skill
    DEPARTMENT     VARCHAR,        -- the department
    ACTION         VARCHAR,        -- ROUTED / IN_PROGRESS / COMPLETED / DUE_DATE_PASSED ...
    DETAIL         VARCHAR         -- a human-readable note
);

-- ---------------------------------------------------------------------
-- STEP 5 · JIRA_USERS  (a phone book of everyone in your Jira site)
--   Filled by SYNC_JIRA_USERS (file 2). Use it to copy a new teammate's
--   Jira account id into SUPPORT_USERS.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE JIRA_USERS (
    ACCOUNT_ID   VARCHAR,     -- the person's Jira id
    DISPLAY_NAME VARCHAR,     -- their name
    EMAIL        VARCHAR,     -- their email
    ACTIVE       BOOLEAN,     -- is the account active?
    SYNCED_AT    TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()  -- last refresh
);

-- ---------------------------------------------------------------------
-- STEP 6 · Connect Snowflake to Jira  (3 objects work together)
--   >>> PASTE your Jira API token in the SECRET below. <<<
--   Get a token at: https://id.atlassian.com/manage-profile/security/api-tokens
-- ---------------------------------------------------------------------

-- 6a) Network rule = "the ONE web address Snowflake is allowed to call".
CREATE OR REPLACE NETWORK RULE JIRA_RULE
  MODE = EGRESS                       -- outbound (Snowflake -> internet)
  TYPE = HOST_PORT
  VALUE_LIST = ('awa-tickets.atlassian.net');   -- your Jira site

-- 6b) Secret = "the login (email + API token), stored safely".
CREATE OR REPLACE SECRET JIRA_SECRET
  TYPE     = PASSWORD
  USERNAME = 'pndy36@gmail.com'                 -- your Jira email
  PASSWORD = 'PASTE_YOUR_JIRA_API_TOKEN_HERE';  -- <-- paste your token here

-- 6c) Integration = "the switch that lets our code use the rule + secret".
CREATE OR REPLACE EXTERNAL ACCESS INTEGRATION JIRA_INTEGRATION
  ALLOWED_NETWORK_RULES          = (JIRA_RULE)
  ALLOWED_AUTHENTICATION_SECRETS = (JIRA_SECRET)
  ENABLED = TRUE;

-- ---------------------------------------------------------------------
-- Quick check: the team is loaded and everyone is capped at 3.
-- ---------------------------------------------------------------------
SELECT FULL_NAME, SENIORITY, SKILLS, MAX_CAPACITY, AVAILABILITY
FROM SUPPORT_USERS ORDER BY USER_ID;

/*  Setup done. Now open FILE 2 (2_procedures.sql) and run it.  */

-----------------------------------------------------------------------------------------------------------
UPDATE ITSM_DB.CORE.TICKETS
SET DUE_DATE = DATEADD('day', -2, CURRENT_DATE()),
    OVERDUE_ALERTED = FALSE,
    WORKFLOW_STATE = 'In Progress'
WHERE TICKET_KEY = 'KAN-10';          -- put the real ticket key here

CALL ITSM_DB.CORE.MONITOR_TICKETS();